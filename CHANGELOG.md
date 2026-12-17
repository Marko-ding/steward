## [Unreleased]

### Added

- `Steward.Spec.find_job/3` finds a job of a worker in the spec by its `:steward_key`.
- `:with_scheduled` option of `Steward.Testing.reconcile/3` also reconciles resources
  scheduled for later: every resource scheduled when the call starts.
- `Steward.Spec.new/0` is public, e.g. to call a worker's `c:Steward.Worker.spec/2` directly.
- `Steward.Controller.spec/3` builds a resource's spec as its reconciliation would, without
  changing anything, also for cancelled resources. Its `:workers` option overrides the
  controller's workers.
- `:steward_revision` option of `Steward.Spec.schedule/4` runs a job again once it finished
  and its revision changed, but never while it's still executing.
- `Steward.Controller.upsert_resource/3` creates a resource or schedules the existing one with
  the same id.
- `Steward.Controller.schedule_resources/2` schedules many resources by id in a single query.
- `Steward.Controller.create_resource/3` and `Steward.Controller.upsert_resource/3` accept
  `schedule: false` to create an idle resource, or leave an existing one unscheduled.
- Optional `c:Steward.Worker.perform_unmanaged/1` callback processes plain Oban jobs inserted
  by hand. Without it, such jobs raise `Steward.UnmanagedJobError`.
- `c:Oban.Worker.perform/1` of a `Steward.Worker` is overridable.
- `:reconcile_time_budget` plugin option limits how long a reconciliation run keeps claiming
  new batches. Defaults to 10 minutes; due resources left over are reconciled by the next run.
- `:delete_max_age` plugin option deletes resources some time after they were pruned.
  Disabled by default.
- `Steward.Oban.is_steward_job/1` guard tells Steward-managed jobs apart from plain jobs.
- Optional `c:Steward.Controller.load_for_processing/1` callback loads a single resource for
  `c:Steward.Worker.perform/2` and `Steward.Controller.process_resource/4`, e.g. with less
  data than the reconciliation needs. Without it, `c:Steward.Controller.load/1` is used.
- `:executing_recheck_interval` plugin option: a resource reconciled while one of its jobs
  executes is reconciled again after this interval, so that runs held back behind the job
  follow even if the reconciliation scheduled by the job raced its completion, or the job
  was killed. Defaults to 1 minute.

### Changed

- `c:Steward.Worker.spec/2` no longer receives the resource's existing jobs as third argument, so that a spec only depends on the loaded object. Drop the third
  argument from your workers' `spec` implementations. To run a job again, use
  `:steward_revision`.

- The docs recommend returning `:cancel` from `c:Steward.Controller.load/1` only when a
  resource's domain entity is gone, and `Steward.Controller.cancel_resource!/2` for lifecycle
  changes, so that `Steward.Controller.spec/3` can build the spec of a cancelled resource.

- `Steward.Worker` schedules the resource's reconciliation a second after a job's run
  instead of right away, so that it usually sees the job in its terminal state. In tests, pass
  `with_scheduled: true` to `Steward.Testing.reconcile/3` to reconcile such resources right away.

- `:steward_unique_key` option of `Steward.Spec.schedule/4` is renamed to `:steward_key`.
- The index added by `Steward.Migrations.add_index_to_oban_jobs/1` covers the new job meta.
  Recreate it with `Steward.Migrations.remove_index_from_oban_jobs/1` followed by
  `Steward.Migrations.add_index_to_oban_jobs/1`.
- `Steward.Controller.process_resource/4`, and so `Steward.Worker` after a job, no longer
  updates a resource that is already due, e.g. because the job scheduled it itself.
- `c:Steward.Controller.load/1` returns `{:ok, object}` with arbitrary domain data instead
  of a resource with its `:object` field filled.
- `c:Steward.Controller.load/1` loads a list of resources and returns a list of results in
  the same order. The reconciliation calls it once per batch and controller.
- `Steward.Plugin` polls every 30 seconds by default: `:reconcile_poll_interval` was `5_000`,
  `:lifeline_poll_interval` and `:prune_poll_interval` were `60_000`.
- Reconciliation loads all resources of a batch before calling `c:Steward.Worker.spec/2`.
  Errors raised by `c:Steward.Controller.load/1` fail the whole batch instead of the single
  resource, and are no longer stored on the resource. The
  `[:steward, :reconciliation, :resource]` telemetry span no longer covers loading.
- `Steward.Plugin` reconciles batches of 50 resources by default: `:reconcile_batch_size` was
  `10`.

### Fixed

- `Steward.Worker` no longer schedules the resource when a job snoozes in its last attempt,
  since the job isn't finished yet.
- `Steward.Worker` treats unexpected results of `c:Steward.Worker.perform/2`, like `nil`, a
  bare `:error` or a snooze with an invalid period, as the end of the job and schedules the
  resource, matching Oban, which counts them as a success. Before, they were handled like
  errors and only scheduled the resource in the last attempt.

## [0.1.0] - 2026-11-17

Initial alpha release.
