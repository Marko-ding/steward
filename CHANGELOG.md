## [Unreleased]

### Added

- `Steward.Spec.find_job/3` finds a job of a worker in the spec by its `:steward_key`.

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

### Changed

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

- Reconciliation loads all resources of a batch before calling `c:Steward.Worker.spec/3`.
  Errors raised by `c:Steward.Controller.load/1` fail the whole batch instead of the single
  resource, and are no longer stored on the resource. The
  `[:steward, :reconciliation, :resource]` telemetry span no longer covers loading.

- `Steward.Plugin` reconciles batches of 50 resources by default: `:reconcile_batch_size` was
  `10`.

## [0.1.0] - 2026-11-17

Initial alpha release.
