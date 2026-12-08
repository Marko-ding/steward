# SPDX-License-Identifier: Apache-2.0

defmodule Steward.ObanTest do
  use Steward.DataCase
  import Steward.Oban, only: [build_job_changeset: 4]
  alias Steward.MockWorker
  alias Steward.TestOban

  setup do
    stub_defaults(MockWorker)
    :ok
  end

  describe "is_steward_job/1" do
    require Steward.Oban

    defp steward_job?(job) when Steward.Oban.is_steward_job(job), do: true
    defp steward_job?(_job), do: false

    test "matches jobs carrying Steward's meta" do
      meta = %{"steward_controller" => "Elixir.Ctrl", "steward_resource_id" => 1}
      assert steward_job?(%Oban.Job{meta: meta})
      assert Steward.Oban.is_steward_job(%Oban.Job{meta: meta})
    end

    test "rejects plain jobs and other terms" do
      refute steward_job?(%Oban.Job{meta: %{}})
      refute steward_job?(%Oban.Job{meta: %{"steward_controller" => "Elixir.Ctrl"}})
      refute steward_job?(%Oban.Job{meta: nil})
      refute steward_job?(%{meta: %{"steward_controller" => "C", "steward_resource_id" => 1}})
      refute steward_job?(nil)
    end
  end

  describe "build_job_changeset/4" do
    defp changeset(resource, key, revision \\ "r"),
      do:
        build_job_changeset(resource, MockWorker, %{},
          steward_key: key,
          steward_revision: revision
        )

    # Exercises Oban's own uniqueness check, which `Oban.insert/2` runs (unlike `insert_all/2`
    # with the Basic engine).
    test "tells jobs apart by key" do
      resource = insert_resource()

      {:ok, a} = Oban.insert(TestOban, changeset(resource, "a"))
      {:ok, b} = Oban.insert(TestOban, changeset(resource, "b"))

      refute a.conflict?
      refute b.conflict?
    end

    test "tells jobs apart by revision" do
      resource = insert_resource()

      {:ok, r1} = Oban.insert(TestOban, changeset(resource, "k", "r1"))
      {:ok, r2} = Oban.insert(TestOban, changeset(resource, "k", "r2"))

      refute r1.conflict?
      refute r2.conflict?
    end

    test "detects duplicates" do
      resource = insert_resource()

      {:ok, _} = Oban.insert(TestOban, changeset(resource, "k"))
      {:ok, dup} = Oban.insert(TestOban, changeset(resource, "k"))

      assert dup.conflict?
    end

    # The safety net for `Oban.insert_all/2`, which doesn't check uniqueness itself.
    test "is covered by the unique index" do
      resource = insert_resource()

      [_] = Oban.insert_all(TestOban, [changeset(resource, "k", "r1")])
      assert [] = Oban.insert_all(TestOban, [changeset(resource, "k", "r1")])
      assert [_] = Oban.insert_all(TestOban, [changeset(resource, "k", "r2")])
    end
  end

  describe "all_resource_jobs/2" do
    test "returns no jobs for no resources" do
      assert Steward.Oban.all_resource_jobs(TestOban, []) == []
    end
  end

  describe "delete_resource_jobs/2" do
    test "deletes no jobs for no resources" do
      insert_job(insert_resource())

      assert Steward.Oban.delete_resource_jobs(TestOban, []) == {:ok, 0}
    end
  end

  describe "delete_pending_jobs/2" do
    test "only deletes pending jobs" do
      resource = insert_resource()

      deleted =
        for state <- ~w[available scheduled retryable],
            do: insert_job(resource, %{state: state, meta: %{"steward_key" => state}})

      kept =
        for state <- ~w[executing completed discarded cancelled],
            do: insert_job(resource, %{state: state, meta: %{"steward_key" => state}})

      assert {:ok, 3} =
               Steward.Oban.delete_pending_jobs(TestOban, Enum.map(deleted ++ kept, & &1.id))

      assert Enum.map(resource_jobs(resource), & &1.id) == Enum.map(kept, & &1.id)
    end
  end
end
