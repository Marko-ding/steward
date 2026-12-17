# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Reconciliation do
  @moduledoc false

  import Ecto.Query
  import Oban.Validation, only: [validate_schema!: 2]

  import Steward.Oban,
    only: [all_resource_jobs: 2, delete_pending_jobs: 2, resource_pk_from_job!: 1]

  import Steward.Utils, only: [controller_from_string!: 1, safe_batch_apply: 3]

  alias Steward.Controller.Query
  alias Steward.Reconciliation.Batching
  alias Steward.Reconciliation.Plan
  alias Steward.Resource
  alias Steward.Spec
  alias Steward.Telemetry

  @default_reconciliation_error_backoff :timer.hours(1)
  @default_executing_recheck_interval :timer.minutes(1)
  @default_reconcile_time_budget :timer.minutes(10)

  # Returns the number of reconciled resources, including failed ones.
  @spec reconcile_all_due(module) :: {:ok, non_neg_integer} | :error
  @spec reconcile_all_due(module, module) :: {:ok, non_neg_integer} | :error
  @spec reconcile_all_due(module, module, keyword) :: {:ok, non_neg_integer} | :error
  def reconcile_all_due(oban \\ Oban, steward, opts \\ []) do
    validate_schema!(opts,
      reconcile_batch_size: :pos_integer,
      reconcile_time_budget: :timeout,
      reconciliation_error_backoff: :non_neg_integer,
      executing_recheck_interval: :pos_integer,
      raise_errors: :boolean,
      with_scheduled: :boolean
    )

    opts =
      Keyword.merge(
        [
          reconcile_batch_size: 50,
          reconcile_time_budget: @default_reconcile_time_budget,
          reconciliation_error_backoff: @default_reconciliation_error_backoff,
          executing_recheck_interval: @default_executing_recheck_interval,
          raise_errors: false,
          with_scheduled: false
        ],
        opts
      )

    try do
      meta = %{oban: oban, steward: steward}

      Telemetry.span([:reconciliation], meta, fn ->
        deadline = deadline(Keyword.fetch!(opts, :reconcile_time_budget))
        scope = scope(opts)
        measurements = reconcile_due_in_batches_until_done(oban, steward, scope, deadline, opts)

        {{:ok, measurements.resource_count}, measurements, meta}
      end)
    catch
      kind, reason ->
        if Keyword.fetch!(opts, :raise_errors) do
          :erlang.raise(kind, reason, __STACKTRACE__)
        else
          :error
        end
    end
  end

  # With `with_scheduled: true`, all resources scheduled when the call starts are reconciled,
  # whatever their due time, see `Steward.Testing.reconcile/3`.
  defp scope(opts) do
    if Keyword.fetch!(opts, :with_scheduled) do
      since = DateTime.utc_now()
      &Query.where_scheduled_before(&1, since)
    else
      &Query.where_due/1
    end
  end

  # Reconciles batches until no resource is due or the time budget is spent. The budget is
  # checked between batches, so a run may exceed it by up to one batch. Resources left due
  # are reconciled by the next run.
  defp reconcile_due_in_batches_until_done(
         oban,
         steward,
         scope,
         deadline,
         opts,
         acc \\ %{batch_count: 0, resource_count: 0}
       ) do
    case reconcile_batch(oban, steward, scope, opts) do
      0 ->
        acc

      count ->
        acc = %{
          batch_count: acc.batch_count + 1,
          resource_count: acc.resource_count + count
        }

        if past_deadline?(deadline) do
          acc
        else
          reconcile_due_in_batches_until_done(oban, steward, scope, deadline, opts, acc)
        end
    end
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(budget), do: System.monotonic_time(:millisecond) + budget

  defp past_deadline?(:infinity), do: false
  defp past_deadline?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  # Reconciles a single resource in the calling process, for debugging. The resource is claimed
  # and released like in `reconcile_all_due/3`, but it's reconciled even when it's idle. Errors
  # are raised (after backing off the resource).
  @spec reconcile_one(module, Resource.t() | Resource.id()) :: {:ok, non_neg_integer}
  @spec reconcile_one(Oban.name(), module, Resource.t() | Resource.id()) ::
          {:ok, non_neg_integer}
  @spec reconcile_one(Oban.name(), module, Resource.t() | Resource.id(), keyword) ::
          {:ok, non_neg_integer}
  def reconcile_one(oban \\ Oban, controller, resource_or_id, opts \\ []) do
    validate_schema!(opts,
      reconciliation_error_backoff: :non_neg_integer,
      executing_recheck_interval: :pos_integer
    )

    opts =
      Keyword.merge(
        [
          reconcile_batch_size: 1,
          reconciliation_error_backoff: @default_reconciliation_error_backoff,
          executing_recheck_interval: @default_executing_recheck_interval,
          raise_errors: true
        ],
        opts
      )

    scope = &Query.where_resource(&1, controller, resource_or_id)

    {:ok, reconcile_batch(oban, controller.__steward__(), scope, opts)}
  end

  defp reconcile_batch(oban, steward, scope, opts) do
    case Batching.claim_batch(steward, scope, opts) do
      {0, []} ->
        0

      {count, batch} ->
        try do
          {actions, executing} = build_plan(oban, steward, batch, opts)
          execute_plan(oban, actions)
          executing
        rescue
          # Errors of single resources are handled in `spec_resource/6`. Anything raised here
          # affects the whole batch (e.g. an unknown controller, a raising `load/1`, or a
          # database error), so
          # the whole batch is rescheduled after the backoff, and the reconciliation run ends.
          e ->
            Batching.backoff_batch(steward, batch, opts)
            reraise e, __STACKTRACE__
        else
          executing -> Batching.release_batch(steward, batch, executing, opts)
        end

        count
    end
  end

  # Returns the actions to apply, and the resources with an executing job, see
  # `Batching.release_batch/4`.
  defp build_plan(oban, steward, batch, opts) do
    existing_jobs = all_resource_jobs(oban, batch)
    existing_jobs_by_resource = Enum.group_by(existing_jobs, &resource_pk_from_job!/1)

    executing =
      for job <- existing_jobs, job.state == "executing", into: MapSet.new() do
        resource_pk_from_job!(job)
      end

    {desired_jobs, existing_jobs, newly_cancelled_resources} =
      Enum.reduce(
        Enum.group_by(batch, & &1.controller),
        {[], [], []},
        &plan_controller(steward, &1, &2, existing_jobs_by_resource, opts)
      )

    if newly_cancelled_resources != [] do
      Batching.cancel_batch(steward, newly_cancelled_resources)
    end

    {Plan.plan(desired_jobs, existing_jobs), executing}
  end

  defp plan_controller(
         steward,
         {controller_name, resources},
         acc,
         existing_jobs_by_resource,
         opts
       ) do
    controller = controller_from_string!(controller_name)
    resources_with_objects = load(controller, resources)

    Enum.reduce(resources_with_objects, acc, fn {resource, loaded}, acc ->
      resource_jobs = Map.get(existing_jobs_by_resource, {resource.controller, resource.id}, [])

      plan_resource(steward, controller, resource, loaded, resource_jobs, acc, opts)
    end)
  end

  defp plan_resource(_, _, _, :previously_cancelled, resource_jobs, acc, _opts) do
    {desired, existing, cancelled} = acc
    {desired, existing ++ resource_jobs, cancelled}
  end

  defp plan_resource(_, _, resource, :cancel, resource_jobs, acc, _opts) do
    {desired, existing, cancelled} = acc
    {desired, existing ++ resource_jobs, [resource | cancelled]}
  end

  defp plan_resource(steward, controller, resource, {:ok, object}, resource_jobs, acc, opts) do
    {desired, existing, cancelled} = acc

    case spec_resource(steward, controller, resource, object, opts) do
      {:ok, desired_jobs} -> {desired ++ desired_jobs, existing ++ resource_jobs, cancelled}
      :error -> {desired, existing, cancelled}
    end
  end

  defp load(controller, resources) do
    {cancelled, active} = Enum.split_with(resources, &Resource.cancelled?/1)

    controller
    |> safe_batch_apply(:load, active)
    |> then(&Enum.zip(active, &1))
    |> Kernel.++(Enum.map(cancelled, &{&1, :previously_cancelled}))
  end

  defp spec_resource(steward, controller, resource, object, opts) do
    meta = %{steward: steward, controller: controller, resource: resource}

    Telemetry.span([:reconciliation, :resource], meta, fn ->
      {{:ok, do_spec_resource(controller, resource, object)}, meta}
    end)
  rescue
    e ->
      backoff = Keyword.fetch!(opts, :reconciliation_error_backoff)
      reschedule_resource_after_error(controller, resource, e, __STACKTRACE__, backoff)

      if Keyword.fetch!(opts, :raise_errors) do
        reraise(e, __STACKTRACE__)
      else
        :error
      end
  end

  defp do_spec_resource(controller, resource, object) do
    controller
    |> build_spec(object)
    |> Map.fetch!(:jobs)
    |> Enum.map(&Plan.desired(resource, &1))
  end

  # Folds the controller's workers' `spec/2` over a new spec. Also used by
  # `Steward.Controller.spec/3`, which may override the workers with the `:workers` option.
  @spec build_spec(module, term, keyword) :: Spec.t()
  def build_spec(controller, object, opts \\ []) do
    opts
    |> Keyword.get_lazy(:workers, &controller.workers/0)
    |> Enum.reduce(Spec.new(), & &1.spec(&2, object))
  end

  defp execute_plan(oban, actions) do
    insert_jobs(oban, for({:insert, changeset} <- actions, do: changeset))
    delete_jobs(oban, for({:delete, job} <- actions, do: job.id))
    for {:update, job, desired} <- actions, do: update_job!(oban, job, desired)

    :ok
  end

  # NOTE: Using Oban's "Basic" engine, the `insert_all/2` call below does *not* check
  #       unique attributes of the jobs, allowing for a raced (manual) insert from elsewhere.
  #       However, we deem this unlikely enough that the batched INSERT is still worth it.
  defp insert_jobs(_oban, []), do: :ok
  defp insert_jobs(oban, changesets), do: Oban.insert_all(oban, changesets)

  defp delete_jobs(_oban, []), do: :ok

  defp delete_jobs(oban, job_ids), do: delete_pending_jobs(oban, job_ids)

  # Locks the job and recomputes the changes, as the job may have changed since it was read.
  defp update_job!(oban, %Oban.Job{} = job, desired) do
    conf = Oban.config(oban)

    {:ok, result} =
      Oban.Repo.transaction(conf, fn ->
        locked_job =
          Oban.Job
          |> where([j], j.id == ^job.id)
          |> lock("FOR UPDATE")
          |> then(&Oban.Repo.one(conf, &1))

        # The job may have been deleted, moved on (e.g. started executing) or changed outside
        # of Steward since it was read.
        with %Oban.Job{} <- locked_job,
             {:ok, changes} <- Plan.update(desired, locked_job) do
          Oban.update_job(oban, locked_job, changes)
        end
      end)

    # `nil` (job gone) and `:skip` (nothing to change) are fine.
    case result do
      {:error, reason} -> raise "failed to update job #{job.id}: #{inspect(reason)}"
      _ -> :ok
    end
  end

  # Schedules the resource `backoff` milliseconds from now, storing the error.
  defp reschedule_resource_after_error(controller, resource, exception, stacktrace, backoff) do
    now = DateTime.utc_now()

    controller
    |> Query.resource(resource)
    |> Query.schedule(now, DateTime.add(now, backoff, :millisecond))
    |> Query.record_reconciliation_error(exception, stacktrace)
    |> Query.touch(now)
    |> repo(controller).update_all([])
  end

  defp repo(controller), do: controller.__steward__().__steward_config__().repo
end
