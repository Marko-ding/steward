# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Worker do
  @moduledoc """
  A wrapper around `Oban.Worker` integrating it with Steward's reconciliation engine.

  ## Using this module

  #{Steward.Utils.extract_from_readme("worker-example")}
  """

  @moduledoc since: "0.1.0"

  import Oban.Period, only: [is_valid_period: 1]
  import Steward.Oban, only: [is_steward_job: 1, resource_pk_from_job!: 1]
  import Steward.Utils, only: [controller_from_string!: 1]
  alias Steward.Controller
  alias Steward.UnmanagedJobError

  # The resource is reconciled this long after a run, rather than right away: the run schedules
  # it from within the job, before Oban moved the job out of `executing`, and a reconciliation
  # seeing it still executing would have to recheck it later (see `:executing_recheck_interval`
  # of `Steward.Plugin`). Short, as it delays every job a run's outcome leads to.
  @post_run_reconcile_delay :timer.seconds(1)

  @doc """
  Called as part of the resource reconciliation to calculate the desired execution plan.

  Receives the object loaded by `c:Steward.Controller.load/1`.

  Callback implementation must be pure and deterministic. Repeated runs of the reconciliation
  should result in the same job schedule, hence the implementation must schedule the same set
  of jobs in every run as long as application state hasn't changed.

  The reconciliation engine consolidates the desired execution plan with jobs in Oban's queues.

  ## Scheduling jobs

  When your worker's preconditions are fulfilled, you can enqueue a job for immediate execution.

      schedule(spec, %{some: :args})

  The `:scheduled_at` option schedules a job into the future. To avoid "pushing"
  the job further into the future in repeated reconciliation runs, Oban's `:schedule_in`
  convenience option is not allowed.

      schedule(spec, %{some: :args}, scheduled_at: tomorrow)

  ## Job identity and reruns

  In order to reconcile the desired jobs in the spec with the actual jobs in Oban's queues,
  Steward identifies each job it manages by its worker, its resource and a key. Two options
  of `schedule/3` control this:

    * `:steward_key` says *which job*. Jobs with different keys are independent: they exist
      side by side, may run at the same time, and each has its own history. Without a key, a
      worker schedules a single job per resource.
    * `:steward_revision` says *which run* of that job. Jobs with the same key follow each
      other: once a job finished (it completed, was discarded or cancelled), Steward inserts a
      new one if the revision changed. Never while a previous run is still executing, so runs
      of a key don't overlap. Without a revision, a job runs once.

  To choose between them, ask: are these different jobs, or a new run of the same job?
  Different jobs get different keys and may run at the same time. A new run gets the same
  key and a new revision, and waits for the previous run to finish.

  | Use case                                      | Key                 | Revision                       |
  | --------------------------------------------- | ------------------- | ------------------------------ |
  | Notify buyer and seller when the order ships  | `:buyer`, `:seller` |                                |
  | Sync the order to the ERP whenever it changes |                     | `{order.items, order.address}` |
  | Sync each line item when that item changes    | `item.id`           | `{item.quantity, item.price}`  |

      schedule(spec, %{item_id: item.id},
        steward_key: item.id,
        steward_revision: {item.quantity, item.price}
      )

  Both accept any term and are hashed. A revision is best built from the data the job acts
  on, and must not return to an earlier value: a key runs once per revision. Avoid values your
  `c:Steward.Worker.perform/2` changes itself, like a timestamp it bumps: each run
  would then ask for the next one, forever.

  While a job is pending (`scheduled`, `available` or `retryable`), reconciliation updates
  it to match the spec: its args, options and revision. It loads the resource's object when
  it runs, so it acts on the new data as well. Only `:scheduled_at` is left alone once the
  job is due (`available` or `retryable`), as changing it wouldn't delay the job.

  A revision changing while a job executes leads to one more run of the job: once the
  executing job finished, a new job is inserted for its key. As `Steward.Worker` schedules a
  reconciliation when a job finishes, that run follows promptly. Should a reconciliation
  still see the job executing, it reconciles the resource again later, see the
  `:executing_recheck_interval` option of `Steward.Plugin`.

  Steward controls uniqueness itself, so passing `:unique` or `:replace` to `schedule/3`
  raises an `ArgumentError`.

  #{Steward.Utils.extract_from_readme("pruner-warning")}

  > #### Batched inserts {: .info}
  >
  > Also note that Steward uses `Oban.insert_all` to insert jobs in a batch, which when
  > combined with Oban's `Basic` engine does not verify uniqueness constraints. However,
  > as Steward's reconciler checks uniqueness within a spec, the only risk of non-unique
  > jobs is manual inserts of duplicates while a resource is being reconciled.

  ## Changes outside of Steward

  Pending jobs may be changed outside of Steward, e.g. rescheduled through Oban Web.
  Steward keeps such changes per field until the desired value for that field changes,
  i.e. until the spec asks for something new.
  """
  @doc since: "0.1.0"
  @callback spec(Steward.Spec.t(), Steward.Controller.object()) :: Steward.Spec.t()

  @doc """
  Callback replacing `c:Oban.Worker.perform/1` in your workers.

  `Steward.Worker` implements the default `c:Oban.Worker.perform/1`. It loads the resource's
  object with its controller's `c:Steward.Controller.load_for_processing/1`, or
  `c:Steward.Controller.load/1` if not implemented, and passes the loaded object as the second
  argument to `c:Steward.Worker.perform/2`. Afterwards, it schedules the resource for
  reconciliation if the job is about to enter a terminal state, i.e. it succeeded, was
  discarded or cancelled, or failed its last attempt. The reconciliation is due a second
  later, so that it usually sees the job in its terminal state. In tests, see the
  `:with_scheduled` option of `Steward.Testing.reconcile/3`.

  ## Terminal states outside of `perform/2`

  Reconciliation is only scheduled when `perform/2` returns or raises. Jobs entering a
  terminal state by other means don't trigger it, e.g. jobs

    * cancelled with `Oban.cancel_job/2` or through Oban Web,
    * killed after exceeding their `c:Oban.Worker.timeout/1` in their last attempt,
    * or discarded by Oban's lifeline after their node crashed during their last attempt.

  Their resource isn't reconciled until it's scheduled otherwise. Use the `:reconcile_interval`
  option of `Steward.Controller` as a safety net, or call
  `Steward.Controller.schedule_resource!/2` when you cancel jobs yourself.

  An exception are resources reconciled while the job was executing: they are reconciled
  again until none of their jobs executes, see the `:executing_recheck_interval` option of
  `Steward.Plugin`. A run held back behind the job (see `:steward_revision`) thus follows
  however the job ends.
  """
  @doc since: "0.1.0"
  @callback perform(Oban.Job.t(), Steward.Controller.object()) :: Oban.Worker.result()

  @doc """
  Optional callback for using a `Steward.Worker` to enqueue ordinary Oban jobs.

  Jobs that were not enqueued by Steward's reconciliation, e.g. inserted by hand with
  `MyWorker.new(args) |> Oban.insert()`, are passed here instead of `c:perform/2`. They
  have no resource, and finishing them does not schedule a reconciliation.

      @impl Steward.Worker
      def perform_unmanaged(%Oban.Job{args: args}), do: do_plain_thing(args)

  Without this callback, `perform/1` raises `Steward.UnmanagedJobError` for such jobs.
  """
  @doc since: "0.2.0"
  @callback perform_unmanaged(Oban.Job.t()) :: Oban.Worker.result()

  @optional_callbacks perform_unmanaged: 1

  defmacro __using__(opts) do
    validate_no_unique!(opts)

    quote do
      use Oban.Worker, unquote(opts)
      alias Steward.Spec

      @behaviour Steward.Worker

      @impl Oban.Worker
      def perform(job), do: Steward.Worker.perform(job)

      defp schedule(spec, args \\ %{}, opts \\ []),
        do: Spec.schedule(spec, __MODULE__, args, opts)

      defoverridable perform: 1
    end
  end

  defp validate_no_unique!(opts) do
    if Keyword.has_key?(opts, :unique) or Keyword.has_key?(opts, :replace) do
      raise ArgumentError,
            """
            Not allowed to specify :unique or :replace option on a Steward.Worker.
            """
    end
  end

  @doc false
  @spec perform(Oban.Job.t()) :: Oban.Worker.result()
  def perform(job) when is_steward_job(job) do
    {controller, resource_id} = resource_pk_from_job!(job)
    controller = controller_from_string!(controller)

    case Controller.get_resource(controller, resource_id) do
      {:ok, resource} ->
        result =
          Controller.process_resource(controller, resource, &process_job(job, &1),
            schedule_on_error: not_retryable?(job),
            schedule_delay: @post_run_reconcile_delay
          )

        if result == :cancelled do
          {:cancel, :resource_cancelled}
        else
          result
        end

      {:error, :not_found} ->
        {:cancel, :resource_not_found}
    end
  end

  def perform(job) do
    {:ok, worker} = Oban.Worker.from_string(job.worker)

    if function_exported?(worker, :perform_unmanaged, 1) do
      worker.perform_unmanaged(job)
    else
      raise UnmanagedJobError, """
      #{job.worker}.perform/1 called with an unmanaged job!

      If you need your worker to process ordinary Oban jobs, please implement \
      Steward.Worker.perform_unmanaged/1.
      """
    end
  end

  defp process_job(job, resource) do
    {:ok, worker} = Oban.Worker.from_string(job.worker)

    # Results other than errors and snoozes end the job. This includes unexpected results,
    # like snoozes with an invalid period, which Oban treats as a success.
    case worker.perform(job, resource) do
      {:snooze, period} = result when is_valid_period(period) -> {false, result}
      {:error, _} = result -> {not_retryable?(job), result}
      result -> {true, result}
    end
  end

  defp not_retryable?(job), do: job.attempt >= job.max_attempts
end
