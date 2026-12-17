# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Plugin do
  @moduledoc """
  Supervisor for Steward's active components.

  > **NOTE:** Do not use this directly, use `Steward`.

  ## Usage

  After defining your application's plugin module with `use Steward`, you can add it to the list
  of plugins in your Oban configuration:

      config :my_app, Oban,
        repo: MyApp.Repo,
        plugins: [MyApp.Steward]

  ### Options

  You may pass options to the plugin as usual.

      config :my_app, Oban,
        repo: MyApp.Repo,
        plugins: [{MyApp.Steward, reconcile_batch_size: 100}]

    * `:reconcile_poll_interval` - how often to check for due resources, in milliseconds.
      Defaults to `30_000`. While reconciliation runs fail as a whole (e.g. the database is
      unavailable), the interval doubles after each failed run, up to 10 minutes, and is
      reset after the next successful run.
    * `:reconcile_batch_size` - resources reconciled per batch. Defaults to `50`.
    * `:reconcile_time_budget` - how long a single reconciliation run may keep claiming new
      batches, in milliseconds, or `:infinity` for no limit. The budget is checked between
      batches, so a run may exceed it by up to one batch. Resources still due afterwards are
      reconciled by the next run. Defaults to 10 minutes.
    * `:reconciliation_error_backoff` - how long after a failed reconciliation (i.e.
      `c:Steward.Worker.spec/2` raised) a resource is reconciled again, in milliseconds.
      The error is stored in the resource's `:reconciliation_error` field. Errors affecting a
      whole batch of resources, e.g. raised by `c:Steward.Controller.load/1`, back off the
      whole batch, without storing the error. Defaults to 1 hour.
    * `:executing_recheck_interval` - how long after a reconciliation a resource with an
      executing job is reconciled again, in milliseconds, unless scheduled earlier. A job
      schedules its resource when its run finishes, but a reconciliation may see it still
      executing, e.g. when the job was killed or Oban was slow to record its state. The
      recheck makes sure the resource is reconciled once the job left `executing`. Defaults
      to 1 minute.
    * `:prune_poll_interval` - how often to prune, in milliseconds. Defaults to `30_000`.
    * `:prune_batch_size` - resources pruned (or deleted, see `:delete_max_age`) per batch.
      Defaults to `500`.
    * `:prune_max_age` - how long after cancellation a resource's jobs are deleted, in
      milliseconds, or `:infinity` to disable pruning. Defaults to 30 days.
    * `:delete_max_age` - how long after pruning a resource itself is deleted, in
      milliseconds, or `:infinity` to keep pruned resources. Has no effect while pruning is
      disabled. Defaults to `:infinity`.
    * `:lifeline_poll_interval` - how often to rescue resources stuck in reconciliation, in
      milliseconds. Defaults to `30_000`.
    * `:lifeline_reconciliation_timeout` - how long a resource may stay in reconciliation, in
      milliseconds, before it's considered stuck (e.g. after a node crashed mid-reconciliation)
      and scheduled again, or `:infinity` to disable rescuing stuck resources. Defaults to
      1 day.
  """

  @moduledoc since: "0.1.0"

  import Oban.Validation, only: [validate_schema: 2]
  alias Steward.Plugin.Lifeline
  alias Steward.Plugin.Pruner
  alias Steward.Plugin.Reconciler

  @pruner_opts [
    :conf,
    :steward,
    :prune_batch_size,
    :prune_poll_interval,
    :prune_max_age,
    :delete_max_age
  ]
  @reconciler_opts [
    :conf,
    :steward,
    :reconcile_batch_size,
    :reconcile_poll_interval,
    :reconcile_time_budget,
    :reconciliation_error_backoff,
    :executing_recheck_interval
  ]

  @lifeline_opts [:conf, :steward, :lifeline_poll_interval, :lifeline_reconciliation_timeout]

  @doc false
  @spec init(keyword) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    children = [
      {Pruner, Keyword.take(opts, @pruner_opts)},
      {Reconciler, Keyword.take(opts, @reconciler_opts)},
      {Lifeline, Keyword.take(opts, @lifeline_opts)}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc false
  @spec validate_opts(keyword) :: :ok | {:error, term}
  def validate_opts(opts) do
    validate_schema(opts,
      conf: :any,
      name: :any,
      steward: :any,
      reconcile_batch_size: :pos_integer,
      reconcile_poll_interval: :pos_integer,
      reconcile_time_budget: :timeout,
      reconciliation_error_backoff: :non_neg_integer,
      executing_recheck_interval: :pos_integer,
      prune_batch_size: :pos_integer,
      prune_poll_interval: :pos_integer,
      prune_max_age: :timeout,
      delete_max_age: :timeout,
      lifeline_poll_interval: :pos_integer,
      lifeline_reconciliation_timeout: :timeout
    )
  end
end
