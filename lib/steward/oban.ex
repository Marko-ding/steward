# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Oban do
  @moduledoc """
  Helper functions for dealing with Steward managed jobs.
  """

  @moduledoc since: "0.1.0"

  alias Steward.Oban.Query
  alias Steward.Resource

  @pending_states ~w[available scheduled retryable]
  @terminal_states ~w[completed discarded cancelled]

  # _______________________________________________________________________________________
  # Public API

  @doc """
  Returns whether the given term is a job managed by Steward, i.e. a job scheduled through
  a `c:Steward.Worker.spec/3`, as opposed to one inserted by hand.
  """
  @doc since: "0.1.0"
  defguard is_steward_job(job)
           when is_struct(job, Oban.Job) and is_map(job.meta) and
                  is_map_key(job.meta, "steward_controller") and
                  is_map_key(job.meta, "steward_resource_id")

  @doc """
  Fetches all jobs for a given resource.
  """
  @doc since: "0.1.0"
  @spec all_resource_jobs(Resource.t() | [Resource.t()]) :: [Oban.Job.t()]
  @spec all_resource_jobs(Oban.name(), Resource.t() | [Resource.t()]) :: [Oban.Job.t()]
  def all_resource_jobs(oban \\ Oban, resource_or_resources)
  def all_resource_jobs(oban, %Resource{} = resource), do: all_resource_jobs(oban, [resource])
  def all_resource_jobs(_oban, []), do: []
  def all_resource_jobs(oban, resources), do: Oban.all_jobs(oban, Query.resource_jobs(resources))

  @doc """
  Deletes all jobs for a given resource.

  If you wish to halt reconciliation for the resource, see `Steward.Controller.cancel_resource!/2`
  instead, and wait for the next reconciliation to delete pending resource jobs automatically.

  Steward then deletes the remaining jobs of cancelled resources after some time, see the
  `:prune_max_age` option of `Steward.Plugin`.
  """
  @doc since: "0.1.0"
  @spec delete_resource_jobs(Resource.t() | [Resource.t()]) :: {:ok, non_neg_integer()}
  @spec delete_resource_jobs(Oban.name(), Resource.t() | [Resource.t()]) ::
          {:ok, non_neg_integer()}
  def delete_resource_jobs(oban \\ Oban, resource_or_resources)

  def delete_resource_jobs(oban, %Resource{} = resource),
    do: delete_resource_jobs(oban, [resource])

  def delete_resource_jobs(_oban, []), do: {:ok, 0}

  def delete_resource_jobs(oban, resources) do
    Oban.delete_all_jobs(oban, Query.resource_jobs(resources))
  end

  # _______________________________________________________________________________________
  # Reconciliation helpers

  @doc false
  @spec resource_job?(Oban.Job.t(), Resource.t()) :: boolean
  def resource_job?(%Oban.Job{meta: meta}, resource) do
    meta["steward_controller"] == resource.controller and
      meta["steward_resource_id"] == resource.id
  end

  @doc false
  @spec resource_pk_from_job!(Oban.Job.t()) :: {controller :: binary, Resource.id()}
  def resource_pk_from_job!(%Oban.Job{
        meta: %{"steward_controller" => controller, "steward_resource_id" => resource_id}
      }) do
    {controller, resource_id}
  end

  # Jobs store hashes of their key and revision, as both can be arbitrarily large terms (see
  # `Steward.Spec.schedule/4`). Jobs scheduled without one store the hash of `nil`.
  @doc false
  @spec key_from_job!(Oban.Job.t()) :: String.t()
  def key_from_job!(%Oban.Job{meta: %{"steward_key" => key}}), do: key

  @doc false
  @spec revision_from_job!(Oban.Job.t()) :: String.t()
  def revision_from_job!(%Oban.Job{meta: %{"steward_revision" => revision}}), do: revision

  # Returns whether a job is pending, i.e. may still be deleted or updated by the
  # reconciliation.
  @doc false
  @spec pending?(Oban.Job.t()) :: boolean
  def pending?(%Oban.Job{state: state}), do: state in @pending_states

  # Returns whether a job is done, i.e. won't run again.
  @doc false
  @spec terminal?(Oban.Job.t()) :: boolean
  def terminal?(%Oban.Job{state: state}), do: state in @terminal_states

  # Deletes the jobs with the given ids that are still pending, see `pending?/1`. Jobs may
  # have moved on since they were read, e.g. completed, and are then kept.
  @doc false
  @spec delete_pending_jobs(module, [pos_integer]) :: {:ok, non_neg_integer}
  def delete_pending_jobs(oban, job_ids),
    do: Oban.delete_all_jobs(oban, Query.jobs_in_states(job_ids, @pending_states))

  # Returns the snapshot of the fields Steward last applied to the job, or `nil`.
  @doc false
  @spec applied_snapshot(Oban.Job.t()) :: map | nil
  def applied_snapshot(%Oban.Job{meta: meta}), do: meta["steward_applied"]

  # Stores the snapshot of the applied fields in the meta of a job changeset.
  @doc false
  @spec put_applied_snapshot(Ecto.Changeset.t(), map) :: Ecto.Changeset.t()
  def put_applied_snapshot(%Ecto.Changeset{} = changeset, snapshot),
    do: Ecto.Changeset.update_change(changeset, :meta, &Map.put(&1, :steward_applied, snapshot))

  # Returns the changes to a job's meta storing the given snapshot of the applied fields
  # (`:applied`) and revision (`:revision`), or `%{}` if the job already carries them.
  @doc false
  @spec meta_changes(Oban.Job.t(), keyword) :: %{optional(:meta) => map}
  def meta_changes(%Oban.Job{meta: meta}, opts) do
    keys = %{applied: "steward_applied", revision: "steward_revision"}
    new_meta = for {opt, value} <- opts, into: meta, do: {Map.fetch!(keys, opt), value}

    if new_meta == meta, do: %{}, else: %{meta: new_meta}
  end

  # Builds a job changeset for insertion. `opts` must hold the hashed `:steward_key` and
  # `:steward_revision`.
  @doc false
  @spec build_job_changeset(Resource.t(), module, map, keyword) :: Ecto.Changeset.t()
  def build_job_changeset(%Resource{} = resource, worker, args, opts) do
    {key, opts} = Keyword.pop!(opts, :steward_key)
    {revision, opts} = Keyword.pop!(opts, :steward_revision)

    # Key and revision are always strings, the hash of `nil` if not given (see
    # `Steward.Spec.schedule/4`). Oban's uniqueness check matches jobs by containment
    # (`meta @> ...`), so a job without the key would collide with the worker's jobs that have
    # one, and the index added by `Steward.Migrations.add_index_to_oban_jobs/1` treats `NULL`s
    # as distinct.
    meta = %{
      steward_controller: resource.controller,
      steward_resource_id: resource.id,
      steward_key: key,
      steward_revision: revision
    }

    opts =
      opts
      |> Keyword.put(:meta, meta)
      |> Keyword.put(:unique,
        states: :all,
        period: :infinity,
        fields: [:worker, :meta],
        keys: [:steward_controller, :steward_resource_id, :steward_key, :steward_revision]
      )
      |> Keyword.put(:worker, worker)

    worker.new(args, opts)
  end
end
