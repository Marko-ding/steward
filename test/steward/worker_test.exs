# SPDX-License-Identifier: Apache-2.0

defmodule Steward.WorkerTest.UnmanagedWorker do
  use Steward.Worker

  @impl Steward.Worker
  def spec(spec, _object, _jobs), do: spec

  @impl Steward.Worker
  def perform(_job, object), do: {:ok, {:managed, object}}

  @impl Steward.Worker
  def perform_unmanaged(job), do: {:ok, {:plain, job.args}}
end

defmodule Steward.WorkerTest.ManagedOnlyWorker do
  use Steward.Worker

  @impl Steward.Worker
  def spec(spec, _object, _jobs), do: spec

  @impl Steward.Worker
  def perform(_job, _object), do: :ok
end

defmodule Steward.WorkerTest do
  use Steward.DataCase
  alias Steward.MockController
  alias Steward.MockProcessingController
  alias Steward.MockWorker

  setup do
    stub_defaults(MockController)
    %{resource: insert_idle_resource()}
  end

  # A job of `resource` in its first of two attempts, unless `attrs` say otherwise.
  defp job(resource, attrs \\ %{}) do
    struct!(
      %Oban.Job{
        id: System.unique_integer([:positive]),
        worker: Oban.Worker.to_string(MockWorker),
        args: %{},
        attempt: 1,
        max_attempts: 2,
        meta: %{"steward_controller" => resource.controller, "steward_resource_id" => resource.id}
      },
      attrs
    )
  end

  defp last_attempt(resource), do: job(resource, %{attempt: 2})

  describe "perform/1" do
    test "calls perform/2 with the job and the loaded object", %{resource: resource} do
      job = job(resource)
      resource_id = resource.id
      expect(MockController, :load, fn [%{id: ^resource_id}] -> [{:ok, :loaded}] end)
      expect(MockWorker, :perform, fn ^job, :loaded -> :ok end)

      assert Steward.Worker.perform(job) == :ok
    end

    test "loads the object with load_for_processing/1 instead of load/1" do
      stub_defaults(MockProcessingController)
      resource = insert_idle_resource(%{controller: "Steward.MockProcessingController"})
      job = job(resource)
      resource_id = resource.id

      expect(MockProcessingController, :load_for_processing, fn %{id: ^resource_id} ->
        {:ok, :loaded_for_processing}
      end)

      expect(MockWorker, :perform, fn ^job, :loaded_for_processing -> :ok end)

      assert Steward.Worker.perform(job) == :ok
    end

    for result <- [:ok, {:ok, :value}, :discard, {:discard, :reason}, {:cancel, :reason}] do
      test "returns #{inspect(result)} and schedules the resource", %{resource: resource} do
        expect(MockWorker, :perform, fn _, _ -> unquote(Macro.escape(result)) end)

        assert Steward.Worker.perform(job(resource)) == unquote(Macro.escape(result))
        assert scheduled?(resource)
      end
    end

    for result <- [{:error, :reason}, {:snooze, 60}] do
      test "returns #{inspect(result)} without scheduling the resource when retryable", %{
        resource: resource
      } do
        expect(MockWorker, :perform, fn _, _ -> unquote(Macro.escape(result)) end)

        assert Steward.Worker.perform(job(resource)) == unquote(Macro.escape(result))
        refute scheduled?(resource)
      end
    end

    for result <- [nil, :error, {:noreply, :value}, {:snooze, -1}] do
      test "returns unexpected #{inspect(result)} and schedules the resource", %{
        resource: resource
      } do
        expect(MockWorker, :perform, fn _, _ -> unquote(Macro.escape(result)) end)

        assert Steward.Worker.perform(job(resource)) == unquote(Macro.escape(result))
        assert scheduled?(resource)
      end
    end

    test "doesn't schedule the resource on a snooze in the last attempt", %{resource: resource} do
      expect(MockWorker, :perform, fn _, _ -> {:snooze, 60} end)

      assert Steward.Worker.perform(last_attempt(resource)) == {:snooze, 60}
      refute scheduled?(resource)
    end

    test "schedules the resource on an error in the last attempt", %{resource: resource} do
      expect(MockWorker, :perform, fn _, _ -> {:error, :reason} end)

      assert Steward.Worker.perform(last_attempt(resource)) == {:error, :reason}
      assert scheduled?(resource)
    end

    test "re-raises without scheduling the resource when retryable", %{resource: resource} do
      expect(MockWorker, :perform, fn _, _ -> raise "boom" end)

      assert_raise RuntimeError, "boom", fn -> Steward.Worker.perform(job(resource)) end
      refute scheduled?(resource)
    end

    test "re-raises and schedules the resource in the last attempt", %{resource: resource} do
      expect(MockWorker, :perform, fn _, _ -> raise "boom" end)

      assert_raise RuntimeError, "boom", fn ->
        Steward.Worker.perform(last_attempt(resource))
      end

      assert scheduled?(resource)
    end

    test "schedules the resource a second after the run", %{resource: resource} do
      expect(MockWorker, :perform, fn _, _ -> :ok end)
      before = from_now(1)

      :ok = Steward.Worker.perform(job(resource))

      resource = reload(resource)
      assert resource.reconciliation_state == :scheduled
      assert_between(resource.reconciliation_due_at, before, from_now(1))
    end

    test "keeps an earlier due time of the resource", %{resource: resource} do
      expect(MockWorker, :perform, fn _, _ -> :ok end)
      Steward.Controller.schedule_resource!(MockController, resource)
      due_at = reload(resource).reconciliation_due_at

      :ok = Steward.Worker.perform(job(resource))

      assert reload(resource).reconciliation_due_at == due_at
    end

    test "cancels the job of a cancelled resource" do
      resource = insert_resource(%{cancelled_at: from_now(-10)})

      assert Steward.Worker.perform(job(resource)) == {:cancel, :resource_cancelled}
    end

    test "cancels the job and the resource when load/1 loads it as :cancel", %{resource: resource} do
      expect(MockController, :load, fn [_] -> [:cancel] end)

      assert Steward.Worker.perform(job(resource)) == {:cancel, :resource_cancelled}

      resource = reload(resource)
      assert resource.cancelled_at
      assert resource.reconciliation_state == :scheduled
    end

    test "cancels the job of a missing resource" do
      resource = %Steward.Resource{controller: "Steward.MockController", id: Ecto.UUID.generate()}

      assert Steward.Worker.perform(job(resource)) == {:cancel, :resource_not_found}
    end
  end

  describe "unmanaged jobs" do
    alias Steward.WorkerTest.ManagedOnlyWorker
    alias Steward.WorkerTest.UnmanagedWorker

    test "Steward jobs still go to perform/2", %{resource: resource} do
      job = job(resource, %{worker: Oban.Worker.to_string(UnmanagedWorker)})
      expect(MockController, :load, fn [_] -> [{:ok, :loaded}] end)

      assert UnmanagedWorker.perform(job) == {:ok, {:managed, :loaded}}
      assert scheduled?(resource)
    end

    test "plain jobs go to perform_unmanaged/1", %{resource: resource} do
      job = %Oban.Job{worker: Oban.Worker.to_string(UnmanagedWorker), args: %{"a" => 1}}

      assert UnmanagedWorker.perform(job) == {:ok, {:plain, %{"a" => 1}}}
      refute scheduled?(resource)
    end

    test "plain jobs raise without perform_unmanaged/1" do
      job = %Oban.Job{worker: Oban.Worker.to_string(ManagedOnlyWorker), args: %{}}

      assert_raise Steward.UnmanagedJobError, ~r/ManagedOnlyWorker/, fn ->
        ManagedOnlyWorker.perform(job)
      end
    end
  end
end
