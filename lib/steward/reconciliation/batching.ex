# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Reconciliation.Batching do
  @moduledoc false

  import Ecto.Query
  import Steward.Utils, only: [controller_from_string!: 1]
  alias Steward.Controller.Query
  alias Steward.Resource

  # Claims up to `:reconcile_batch_size` resources matching `scope` (e.g. those that are due),
  # moving them to `:reconciling`. Resources already reconciling or locked by a concurrent claim
  # are skipped.
  @spec claim_batch(module, (Ecto.Query.t() -> Ecto.Query.t()), keyword) ::
          {non_neg_integer, [Resource.t()]}
  def claim_batch(steward, scope, opts) do
    %{repo: repo, table: table, prefix: prefix} = steward.__steward_config__()

    batch_size = Keyword.fetch!(opts, :reconcile_batch_size)
    now = DateTime.utc_now()

    scheduled_resources =
      {table, Resource}
      |> scope.()
      |> where([r], r.reconciliation_state != :reconciling)
      |> limit(^batch_size)
      |> lock("FOR UPDATE SKIP LOCKED")
      |> select([r], %{controller: r.controller, id: r.id})

    {table, Resource}
    |> join(:inner, [r], s in subquery(scheduled_resources),
      on: r.controller == s.controller and r.id == s.id
    )
    |> select([r], r)
    |> repo.update_all(
      [
        set: [
          reconciliation_due_at: nil,
          reconciliation_state: :reconciling,
          reconciliation_state_set_at: now,
          reconciliation_error: nil,
          updated_at: now
        ]
      ],
      prefix: prefix,
      returning: true
    )
  end

  # Releases claimed resources, scheduling them again or moving them to `:idle`.
  #
  # Resources with a job in `executing` (pks in `executing`) are rechecked after
  # `:executing_recheck_interval`, unless their periodic reconciliation is due earlier. The
  # job's run usually schedules its resource when it finishes, but it does so from within the
  # job, before Oban moved it out of `executing`: a reconciliation in that window sees the
  # job executing and, without the recheck, would leave a pending rerun of its key (see
  # `:steward_revision`) waiting for the next scheduling. The recheck also covers jobs that
  # leave `executing` without finishing their run, e.g. killed or cancelled ones.
  @spec release_batch(module, [Resource.t()], MapSet.t({String.t(), Resource.id()}), keyword) ::
          {non_neg_integer, nil}
  def release_batch(steward, batch, executing, opts) do
    recheck_interval = Keyword.fetch!(opts, :executing_recheck_interval)

    update_opts = [
      types: %{recheck_due_at: :utc_datetime_usec, periodic_due_at: :utc_datetime_usec},
      values: fn resource, now ->
        %{reconcile_interval: interval} =
          controller_from_string!(resource.controller).__steward_controller_config__()

        recheck_due_at =
          if MapSet.member?(executing, {resource.controller, resource.id}) do
            DateTime.add(now, recheck_interval, :millisecond)
          end

        periodic_due_at =
          if interval != :infinity do
            DateTime.add(now, interval, :millisecond)
          end

        %{recheck_due_at: recheck_due_at, periodic_due_at: periodic_due_at}
      end
    ]

    update_batch(steward, batch, update_opts, fn query, now ->
      update(query, [r, v],
        set: [
          # Resources scheduled mid-reconciliation (see `Steward.Controller.schedule_resource!/2`)
          # keep their `reconciliation_due_at`. All others, unless cancelled, are scheduled for
          # the earlier of their executing recheck and their periodic reconciliation, either of
          # which may be missing (`LEAST` ignores NULLs). Resources without a due time become
          # `:idle`.
          reconciliation_due_at:
            fragment(
              "COALESCE(?, CASE WHEN ? IS NULL THEN LEAST(?, ?) END)",
              r.reconciliation_due_at,
              r.cancelled_at,
              v.recheck_due_at,
              v.periodic_due_at
            ),
          reconciliation_state:
            fragment(
              """
              CASE WHEN COALESCE(?, CASE WHEN ? IS NULL THEN LEAST(?, ?) END) IS NULL
              THEN 'idle' ELSE 'scheduled' END
              """,
              r.reconciliation_due_at,
              r.cancelled_at,
              v.recheck_due_at,
              v.periodic_due_at
            ),
          reconciliation_state_set_at: ^now
        ]
      )
    end)
  end

  # Reschedules claimed resources after `:reconciliation_error_backoff` milliseconds plus jitter.
  # The error isn't recorded on the resources, as it can't be attributed to any of them;
  # it's reported through telemetry instead.
  # Unlike `release_batch/4`, this doesn't resolve the resources' controllers, so it also works
  # when a controller no longer exists.
  @spec backoff_batch(module, [Resource.t()], keyword) :: {non_neg_integer, nil}
  def backoff_batch(steward, batch, opts) do
    backoff = Keyword.fetch!(opts, :reconciliation_error_backoff)

    update_opts = [
      types: %{due_at: :utc_datetime_usec},
      values: fn _resource, now ->
        jitter = :rand.uniform(div(backoff, 10) + 1) - 1
        %{due_at: DateTime.add(now, backoff + jitter, :millisecond)}
      end
    ]

    update_batch(steward, batch, update_opts, fn query, now ->
      update(query, [r, v],
        set: [
          reconciliation_due_at: v.due_at,
          reconciliation_state: :scheduled,
          reconciliation_state_set_at: ^now
        ]
      )
    end)
  end

  # Cancels claimed resources in a batch.
  @spec cancel_batch(module, [Resource.t()]) :: {non_neg_integer, nil}
  def cancel_batch(steward, batch) do
    update_batch(steward, batch, &Query.cancel/2)
  end

  defp update_batch(steward, batch, opts \\ [], query_fun) do
    %{repo: repo, table: table, prefix: prefix} = steward.__steward_config__()

    now = DateTime.utc_now()

    extra_values = Keyword.get(opts, :values, fn _, _ -> %{} end)
    extra_types = Keyword.get(opts, :types, %{})

    batch =
      Enum.map(batch, fn resource ->
        Map.merge(
          %{
            controller: resource.controller,
            id: resource.id,
            claimed_at: resource.reconciliation_state_set_at
          },
          extra_values.(resource, now)
        )
      end)

    types =
      Map.merge(
        %{
          controller: :string,
          id: :binary_id,
          claimed_at: :utc_datetime_usec
        },
        extra_types
      )

    {table, Resource}
    |> join(:inner, [r], v in values(batch, types),
      on: r.controller == v.controller and r.id == v.id
    )
    |> where([r], r.reconciliation_state == :reconciling)
    # Skip resources rescued by the lifeline and claimed again since.
    |> where([r, v], r.reconciliation_state_set_at == v.claimed_at)
    |> query_fun.(now)
    |> Query.touch(now)
    |> repo.update_all([], prefix: prefix)
  end
end
