# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Spec do
  @moduledoc """
  The jobs a resource's workers desire, built by their `c:Steward.Worker.spec/2` callbacks.

  Steward reconciles a resource's jobs in Oban's queues against its spec, inserting, updating
  and deleting jobs as needed. Add jobs to the spec with `schedule/4`.
  """

  @moduledoc since: "0.1.0"

  @enforce_keys [:jobs]
  defstruct [:jobs]

  @type worker :: module
  @type args :: Oban.Job.args()
  # Always holds the `:steward_key` and `:steward_revision` options, as hashes, see
  # `schedule/4`.
  @type job :: {worker, args, keyword}

  @type t :: %__MODULE__{jobs: [job]}

  @allowed_opts ~w[steward_key steward_revision scheduled_at queue priority max_attempts tags]a

  @doc """
  Builds an empty spec.
  """
  @doc since: "0.2.0"
  @spec new() :: t
  def new, do: %__MODULE__{jobs: []}

  @doc """
  Schedules a desired job into the resource's execution plan.

  Usually no need to call this directly, call your worker's private `schedule/3` helper instead.

  ## Options

    * `:steward_key` - which job: distinguishes multiple jobs of the same worker for a
      resource. Jobs with different keys are independent and may run at the same time. Any
      term, hashed when scheduled. The hash has 32 bits, so collisions only become plausible
      with many thousands of keys for the same worker and resource. If this value changes
      when your data changes, you probably want `:steward_revision` instead.
    * `:steward_revision` - which run of the job: Steward runs the job again once it
      finished and the revision changed, but never while a previous run is still executing.
      Any term, hashed when scheduled. Defaults to `nil`, so a job runs once. See
      "Job identity and reruns" in `c:Steward.Worker.spec/2`.
    * `:scheduled_at` - when to run the job. Defaults to immediately.
    * `:queue`, `:priority`, `:max_attempts`, `:tags` - as in `Oban.Job.new/2`.

  Changes to these options are applied to existing jobs that are still `scheduled`, and
  omitting an option resets it to its default, e.g. a job no longer given `:scheduled_at` is
  rescheduled to run immediately. Steward keeps changes made to a job outside of Steward
  (e.g. through Oban Web) until the spec's desired value for that option changes.

  Steward controls uniqueness itself, so `:unique` and `:replace` raise an `ArgumentError`. So
  does `:schedule_in`, as it would push the job back on every reconciliation, and any other
  option not listed above.
  """
  @doc since: "0.1.0"
  @spec schedule(t, worker, args) :: t
  @spec schedule(t, worker, args, keyword) :: t
  def schedule(%__MODULE__{} = spec, worker, args, opts \\ []) do
    validate_opts!(worker, opts)

    # Always set, hashing `nil` when not given, so that jobs store a string either way.
    key = Steward.Utils.hash(Keyword.get(opts, :steward_key))
    revision = Steward.Utils.hash(Keyword.get(opts, :steward_revision))
    opts = Keyword.merge(opts, steward_key: key, steward_revision: revision)

    if find_hashed_job(spec, worker, key) do
      raise ArgumentError,
            """
            Job is not unique in the spec.

            HINT: Use the :steward_key option to distinguish jobs from a single worker.
            """
    end

    %{spec | jobs: [{worker, args, opts} | spec.jobs]}
  end

  @doc """
  Finds the job of `worker` with the given `:steward_key` in the spec, or returns `nil`.

  `key` is the unhashed `:steward_key` as given to `schedule/4`, defaulting to `nil` for jobs
  scheduled without one. The returned job's options hold `:steward_key` and
  `:steward_revision` as hashes.
  """
  @doc since: "0.2.0"
  @spec find_job(t, worker) :: job | nil
  @spec find_job(t, worker, term) :: job | nil
  def find_job(%__MODULE__{} = spec, worker, key \\ nil) do
    find_hashed_job(spec, worker, Steward.Utils.hash(key))
  end

  defp find_hashed_job(spec, worker, hashed_key) do
    Enum.find(spec.jobs, fn {job_worker, _, job_opts} ->
      job_worker == worker and Keyword.fetch!(job_opts, :steward_key) == hashed_key
    end)
  end

  defp validate_opts!(worker, opts) do
    if Keyword.has_key?(opts, :unique) or Keyword.has_key?(opts, :replace) do
      raise ArgumentError,
            """
            Not allowed to specify :unique or :replace option on a Steward.Worker.
            """
    end

    if Keyword.has_key?(opts, :schedule_in) do
      raise ArgumentError,
            """
            Relative scheduling with :schedule_in is not allowed.
            """
    end

    case Keyword.keys(opts) -- @allowed_opts do
      [] ->
        :ok

      unsupported ->
        raise ArgumentError,
              """
              Unsupported options #{inspect(unsupported)} for #{inspect(worker)}.

              HINT: Supported options are #{inspect(@allowed_opts)}.
              """
    end
  end
end
