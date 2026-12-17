# SPDX-License-Identifier: Apache-2.0

defmodule Steward.TestingTest do
  use Steward.DataCase
  alias Steward.MockController
  alias Steward.MockWorker
  alias Steward.Spec
  alias Steward.TestOban
  alias Steward.TestSteward

  setup do
    stub_defaults(MockController)

    MockWorker
    |> stub_defaults()
    |> stub(:spec, fn spec, _ -> Spec.schedule(spec, MockWorker, %{}) end)

    :ok
  end

  defp reconcile, do: Steward.Testing.reconcile(TestOban, TestSteward)

  describe "reconcile/2" do
    test "reconciles due resources" do
      resource = insert_resource()

      assert {:ok, 1} = reconcile()

      assert reload(resource).reconciliation_state == :idle
      assert [_job] = resource_jobs(resource)
    end

    test "leaves resources scheduled for later alone" do
      resource = insert_resource(%{reconciliation_due_at: from_now(10)})

      assert {:ok, 0} = reconcile()

      assert reload(resource).reconciliation_state == :scheduled
    end

    test "reconciles resources scheduled for later with with_scheduled: true" do
      resource =
        insert_resource(%{
          reconciliation_due_at: from_now(10),
          reconciliation_state_set_at: from_now(-1)
        })

      assert {:ok, 1} = Steward.Testing.reconcile(TestOban, TestSteward, with_scheduled: true)

      assert reload(resource).reconciliation_state == :idle
      assert [_job] = resource_jobs(resource)
    end

    test "reconciles resources once with with_scheduled: true, even if rescheduled" do
      stub(MockController, :__steward_controller_config__, fn ->
        %{reconcile_interval: :timer.seconds(10)}
      end)

      resource =
        insert_resource(%{
          reconciliation_due_at: from_now(10),
          reconciliation_state_set_at: from_now(-1)
        })

      assert {:ok, 1} = Steward.Testing.reconcile(TestOban, TestSteward, with_scheduled: true)

      # Scheduled for its next periodic reconciliation, which the call left alone.
      assert reload(resource).reconciliation_state == :scheduled
    end

    test "accepts options without the Oban name, defaulting it to Oban" do
      insert_resource(%{
        reconciliation_due_at: from_now(10),
        reconciliation_state_set_at: from_now(-1)
      })

      # The test suite's `Steward.TestOban` isn't named `Oban`, so the reconciliation's Oban
      # calls would fail: the call reached the reconciliation with the right arguments.
      assert_raise RuntimeError, ~r/No Oban instance named `Oban`/, fn ->
        Steward.Testing.reconcile(TestSteward, with_scheduled: true)
      end
    end

    test "raises for unknown options" do
      assert_raise ArgumentError, fn ->
        Steward.Testing.reconcile(TestOban, TestSteward, unknown: true)
      end
    end

    test "raises errors of single resources" do
      insert_resource()
      stub(MockWorker, :spec, fn _, _ -> raise "spec failed" end)

      assert_raise RuntimeError, "spec failed", &reconcile/0
    end

    test "raises errors of the whole batch" do
      insert_resource(%{controller: "Steward.UnknownController"})

      assert_raise ArgumentError,
                   ~r/controller Steward.UnknownController does not exist/,
                   &reconcile/0
    end
  end
end
