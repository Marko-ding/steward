# SPDX-License-Identifier: Apache-2.0

defmodule Steward.Testing do
  @moduledoc """
  Helpers for testing applications using Steward.

  Oban doesn't run plugins in its `:manual` and `:inline` testing modes, so Steward's
  reconciliation loop is never triggered in your tests. Use `reconcile/3` to run it
  synchronously instead.

  ## Usage

  #{Steward.Utils.extract_from_readme("testing-example")}

  Combined with `Oban.drain_queue/2`, you can run a resource's whole lifecycle: performed jobs
  schedule their resource for reconciliation again, a second after their run. Pass
  `with_scheduled: true` to have the next `reconcile/3` pick it up right away.

      {:ok, _} = Steward.Testing.reconcile(MyApp.Oban, MyApp.Steward)
      Oban.drain_queue(queue: :default, with_scheduled: true)

      # The order's job succeeded and scheduled the order for reconciliation again.
      assert {:ok, 1} = Steward.Testing.reconcile(MyApp.Oban, MyApp.Steward, with_scheduled: true)
  """

  @moduledoc since: "0.1.0"

  import Oban.Validation, only: [validate_schema!: 2]
  alias Steward.Reconciliation

  @doc """
  Reconciles all resources of `steward` that are due, in the calling process.

  Resources are due after creation, after `Steward.Controller.schedule_resource!/2`, after one
  of their jobs ran, and when their `:reconcile_interval` elapsed. Resources scheduled during
  the reconciliation are reconciled in the same call.

  Unlike Steward's plugin, this function doesn't rescue errors: when a controller's
  `c:Steward.Controller.load/1` or a worker's `c:Steward.Worker.spec/2` raises, or the
  reconciliation fails as a whole, the error is raised in the calling process.

  Returns `{:ok, resource_count}`, the number of reconciled resources.

  `oban` defaults to `Oban`, also when only `steward` and `opts` are given, e.g.
  `reconcile(MyApp.Steward, with_scheduled: true)`.

  ## Options

    * `:with_scheduled` - also reconcile resources scheduled for later, e.g. a second after one
      of their jobs ran. Every resource that is scheduled when the call starts is reconciled,
      whatever its due time. Defaults to `false`.
  """
  @doc since: "0.1.0"
  @spec reconcile(module) :: {:ok, non_neg_integer}
  @spec reconcile(Oban.name() | module, module | keyword) :: {:ok, non_neg_integer}
  @spec reconcile(Oban.name(), module, keyword) :: {:ok, non_neg_integer}
  def reconcile(oban \\ Oban, steward, opts \\ [])

  # `reconcile(steward, opts)`: the defaults above bind `steward` to `oban` and the options to
  # `steward`. A keyword list is never a Steward module, so this is unambiguous.
  def reconcile(steward, opts, []) when is_list(opts), do: reconcile(Oban, steward, opts)

  def reconcile(oban, steward, opts) do
    validate_schema!(opts, with_scheduled: :boolean)

    Reconciliation.reconcile_all_due(oban, steward, Keyword.put(opts, :raise_errors, true))
  end
end
