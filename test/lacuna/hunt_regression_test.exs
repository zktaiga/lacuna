defmodule Lacuna.HuntRegressionTest do
  use ExUnit.Case, async: false

  alias Lacuna.Hunts.{Hunt, Store}
  alias Lacuna.Slot
  alias Lacuna.Watcher.{Differ, Poller}

  test "an unrestricted hunt dominates a weekday restriction in either order" do
    all = %Hunt{id: "all"}
    thu = %Hunt{id: "thu", weekdays: ["Thu"]}
    first = ~D[2026-05-07]
    week = Enum.map(0..6, &Date.add(first, &1))

    plans = for hunts <- [[all, thu], [thu, all]], do: Poller.planned_dates(first, 7, hunts)
    assert plans == [week, week]
  end

  test "a paused wildcard does not widen a restricted plan" do
    first = ~D[2026-05-07]
    paused = Hunt.new(%{active?: false, weekdays: []})
    thu = Hunt.new(%{weekdays: ["Thu"]})

    for hunts <- [[paused, thu], [thu, paused]] do
      assert Poller.planned_dates(first, 7, hunts) == [first]
    end
  end

  test "one hunt can yield two distinct candidates, not two copies of one key" do
    hunt = %Hunt{id: "one", mode: :auto_book, after_match: :stop_on_first}

    now =
      for id <- ["a", "b"], into: %{} do
        slot = %Slot{
          facility_id: id,
          facility_name: id,
          date: ~D[2099-01-01],
          start_time: ~T[18:00:00],
          end_time: ~T[19:00:00]
        }

        assert Hunt.matches?(hunt, slot)
        {"#{hunt.id}|#{Slot.key(slot)}", %{hunt: hunt, slot: slot}}
      end

    opened = Differ.diff(%{}, now).opened
    assert Enum.sort(Enum.map(opened, & &1.slot.facility_id)) == ["a", "b"]
    assert Differ.diff(now, now).opened == []
  end

  @tag :tmp_dir
  test "a failed staging write must not acknowledge deletion", %{tmp_dir: dir} do
    refute Process.whereis(Poller)
    refute Process.whereis(Store)
    key = :hunt_store_path
    old = Application.fetch_env(:lacuna, key)

    on_exit(fn ->
      case old do
        {:ok, value} -> Application.put_env(:lacuna, key, value)
        :error -> Application.delete_env(:lacuna, key)
      end
    end)

    path = Path.join(dir, "hunts.json")
    Application.put_env(:lacuna, key, path)
    hunt = Hunt.new(%{id: "synthetic", mode: :auto_book})
    File.write!(path, Jason.encode!([Hunt.to_json(hunt)]))
    File.mkdir!(path <> ".tmp")
    start_supervised!({Store, []})
    assert Store.get(hunt.id).active?
    result = Store.delete(hunt.id)
    refute Store.get(hunt.id).active?
    stop_supervised!(Store)
    start_supervised!({Store, []})
    restored = Store.get(hunt.id)
    assert {:error, :persistence_failed} = result
    assert %Hunt{active?: true, mode: :auto_book, id: "synthetic"} = restored
  end
end
