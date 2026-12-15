# SPDX-License-Identifier: Apache-2.0

defmodule Steward.SpecTest do
  use ExUnit.Case, async: true
  alias Steward.Spec

  describe "schedule/4" do
    test "adds the job to the spec" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{"a" => 1}, priority: 1)

      assert spec.jobs == [
               {SomeWorker, %{"a" => 1},
                [
                  priority: 1,
                  steward_key: Steward.Utils.hash(nil),
                  steward_revision: Steward.Utils.hash(nil)
                ]}
             ]
    end

    for opt <- [:unique, :replace] do
      test "raises for the #{inspect(opt)} option" do
        assert_raise ArgumentError, ~r/Not allowed to specify :unique or :replace/, fn ->
          Spec.schedule(Spec.new(), SomeWorker, %{}, [{unquote(opt), []}])
        end
      end
    end

    test "raises for the :schedule_in option" do
      assert_raise ArgumentError, ~r/:schedule_in is not allowed/, fn ->
        Spec.schedule(Spec.new(), SomeWorker, %{}, schedule_in: 60)
      end
    end

    test "raises for unsupported options" do
      assert_raise ArgumentError, ~r/Unsupported options \[:meta\] for SomeWorker/, fn ->
        Spec.schedule(Spec.new(), SomeWorker, %{}, meta: %{"a" => 1})
      end
    end

    test "raises for duplicate jobs of a worker" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{})

      assert_raise ArgumentError, ~r/Job is not unique in the spec/, fn ->
        Spec.schedule(spec, SomeWorker, %{})
      end
    end

    test "allows multiple jobs of a worker with distinct keys" do
      spec =
        Spec.new()
        |> Spec.schedule(SomeWorker, %{}, steward_key: "a")
        |> Spec.schedule(SomeWorker, %{}, steward_key: "b")

      assert length(spec.jobs) == 2
    end

    test "hashes the key" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{}, steward_key: %{id: 1})

      assert [{SomeWorker, %{}, opts}] = spec.jobs
      assert opts[:steward_key] == Steward.Utils.hash(%{id: 1})
      assert opts[:steward_key] =~ ~r/^[0-9a-f]{8}$/
    end

    test "hashes falsy keys" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{}, steward_key: false)

      assert [{SomeWorker, %{}, opts}] = spec.jobs
      assert opts[:steward_key] == Steward.Utils.hash(false)
    end

    test "hashes the revision" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{}, steward_revision: {:v, 2})

      assert [{SomeWorker, %{}, opts}] = spec.jobs
      assert opts[:steward_revision] == Steward.Utils.hash({:v, 2})
    end

    test "doesn't tell jobs of a worker apart by revision" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{}, steward_revision: 1)

      assert_raise ArgumentError, ~r/Job is not unique in the spec/, fn ->
        Spec.schedule(spec, SomeWorker, %{}, steward_revision: 2)
      end
    end

    test "raises for duplicate keys of a worker" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{}, steward_key: %{id: 1})

      assert_raise ArgumentError, ~r/Job is not unique in the spec/, fn ->
        Spec.schedule(spec, SomeWorker, %{}, steward_key: %{id: 1})
      end
    end
  end

  describe "find_job/3" do
    test "finds the job of a worker without a key" do
      spec =
        Spec.new()
        |> Spec.schedule(SomeWorker, %{"a" => 1})
        |> Spec.schedule(OtherWorker, %{"b" => 2})

      assert {SomeWorker, %{"a" => 1}, _} = Spec.find_job(spec, SomeWorker)
    end

    test "finds the job of a worker by its key" do
      spec =
        Spec.new()
        |> Spec.schedule(SomeWorker, %{"a" => 1}, steward_key: %{id: 1})
        |> Spec.schedule(SomeWorker, %{"a" => 2}, steward_key: %{id: 2})

      assert {SomeWorker, %{"a" => 2}, _} = Spec.find_job(spec, SomeWorker, %{id: 2})
    end

    test "returns nil when there is no such job" do
      spec = Spec.schedule(Spec.new(), SomeWorker, %{}, steward_key: "a")

      assert Spec.find_job(spec, SomeWorker) == nil
      assert Spec.find_job(spec, SomeWorker, "b") == nil
      assert Spec.find_job(spec, OtherWorker, "a") == nil
    end
  end
end
