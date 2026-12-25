defmodule Lacuna.HuntDispatchTest do
  use ExUnit.Case, async: false

  alias Lacuna.Hunts.{Hunt, Store}
  alias Lacuna.Slot
  alias Lacuna.Telegram.Views

  @moduletag :tmp_dir

  defmodule Backend do
    def my_bookings(:synthetic) do
      send(self(), :inventory)
      {:ok, %{"my_bookings" => %{}}}
    end

    def facility_availability(:synthetic, id, _date) do
      if hook = Process.get(:during_read), do: hook.()
      Process.get(:availability_result) || available(id)
    end

    defp available(id) do
      {:ok,
       %{
         "facility_id" => id,
         "facility_name" => "Synthetic",
         "is_facility_fixed_slot_based" => true,
         "is_chargeable" => false,
         "fixed_time_slots" => %{"a" => "18:00 - 19:00", "b" => "20:00 - 21:00"}
       }}
    end
  end

  defmodule Booker do
    def book(slot, %{actor: :hunt_auto_book}) do
      send(self(), {:attempt, slot.facility_id})
      if hook = Process.get(:during_book), do: hook.(), else: {:ok, %{}}
    end
  end

  setup %{tmp_dir: dir} do
    refute Process.whereis(Lacuna.Watcher.Poller)
    refute Process.whereis(Store)
    previous = Application.fetch_env(:lacuna, :hunt_store_path)

    on_exit(fn ->
      case previous do
        {:ok, path} -> Application.put_env(:lacuna, :hunt_store_path, path)
        :error -> Application.delete_env(:lacuna, :hunt_store_path)
      end
    end)

    path = Path.join(dir, "hunts.json")
    Application.put_env(:lacuna, :hunt_store_path, path)
    hunt = Hunt.new(%{id: "synthetic", mode: :auto_book})
    File.write!(path, Jason.encode!([Hunt.to_json(hunt)]))
    start_supervised!(Store)
    %{hunt: Store.get(hunt.id), path: path}
  end

  test "stop on first consumes one of two queued courts before notification", %{hunt: hunt} do
    dispatch(hunt, "a")
    dispatch(hunt, "b")
    assert_received {:attempt, "a"}
    refute_received {:attempt, "b"}
    assert_received {:notified, {:ok, _}, false}
    refute Store.get(hunt.id).active?
  end

  test "continue allows both distinct candidates", %{hunt: hunt} do
    {:ok, hunt} = Store.set_after_match(hunt.id, :continue)
    dispatch(hunt, "a")
    dispatch(hunt, "b")
    assert_received {:attempt, "a"}
    assert_received {:attempt, "b"}
    assert Store.get(hunt.id).active?
  end

  for change <- [:pause, :delete, :resume, :days, :times, :mode, :policy, :rename] do
    test "queued candidate is inert after #{change}", %{hunt: hunt} do
      id = hunt.id

      case unquote(change) do
        :pause -> Store.deactivate(id)
        :delete -> Store.delete(id)
        :resume ->
          Store.deactivate(id)
          Store.toggle_active(id)

        :days -> Store.toggle_day(id, "Thu")
        :times -> Store.toggle_time(id, ~T[18:00:00])
        :mode -> Store.set_mode(id, :alert_only)
        :policy -> Store.set_after_match(id, :continue)
        :rename -> Store.rename(id, "edited")
      end

      dispatch(hunt, "a")
      refute_received {:attempt, _}
      refute_received {:notified, _, _}
      refute_received :inventory
    end
  end

  test "the slot must match the current revision", %{hunt: hunt} do
    {:ok, hunt} = Store.toggle_time(hunt.id, ~T[20:00:00])
    dispatch(hunt, "a")
    refute_received {:attempt, _}
    refute_received :inventory
  end

  test "revocation during serialized availability reads prevents the write", %{hunt: hunt} do
    Process.put(:during_read, fn -> Store.deactivate(hunt.id) end)
    dispatch(hunt, "a")
    assert_received :inventory
    refute_received {:attempt, _}
    refute_received {:notified, _, _}
  end

  test "an error after revocation does not offer a stale booking button", %{hunt: hunt} do
    Process.put(:during_read, fn -> Store.deactivate(hunt.id) end)
    Process.put(:availability_result, {:error, :timeout})
    dispatch(hunt, "a")
    assert_received :inventory
    refute_received {:attempt, _}
    refute_received {:notified, _, _}
  end

  test "revoking a claimed hunt before send vetoes the request", %{hunt: hunt} do
    ctx = %{actor: :hunt_auto_book, hunt_id: hunt.id, hunt: hunt}

    result =
      Lacuna.Hunts.Action.book(ctx, slot("a"), fn authorize ->
        assert :ok == authorize.()
        {:ok, _} = Store.deactivate(hunt.id)
        authorize.()
      end)

    assert {:error, :stale_hunt} = result
    refute Store.get(hunt.id).active?
  end

  test "a repeated resume does not cancel stop-on-first during a write", %{hunt: hunt} do
    Process.put(:during_book, fn ->
      {:ok, _} = Store.activate(hunt.id)
      {:ok, %{}}
    end)

    dispatch(hunt, "a")
    refute Store.get(hunt.id).active?
  end

  test "a completion cannot stop an edited hunt", %{hunt: hunt} do
    Process.put(:during_book, fn ->
      {:ok, _} = Store.set_after_match(hunt.id, :continue)
      {:ok, %{}}
    end)

    dispatch(hunt, "a")
    assert_received {:attempt, "a"}
    assert %{active?: true, after_match: :continue} = Store.get(hunt.id)
    dispatch(hunt, "b")
    refute_received {:attempt, "b"}
  end

  test "a definite rejection releases the next candidate", %{hunt: hunt} do
    Process.put(:during_book, fn -> {:error, {:upstream, 409, "unavailable"}} end)
    dispatch(hunt, "a")
    assert Store.get(hunt.id).active?
    Process.delete(:during_book)
    dispatch(hunt, "b")
    assert_received {:attempt, "b"}
    refute Store.get(hunt.id).active?
  end

  test "an unconfirmed write is not retried on another court", %{hunt: hunt} do
    Process.put(:during_book, fn -> {:error, {:booking_not_confirmed, %{}}} end)
    dispatch(hunt, "a")
    dispatch(hunt, "b")
    assert_received {:attempt, "a"}
    refute_received {:attempt, "b"}
    refute Store.get(hunt.id).active?
  end

  test "a raised receipt cannot reopen an auto-booked hunt", %{hunt: hunt} do
    assert_raise RuntimeError, "offline", fn ->
      dispatch(hunt, "a", notify: fn _, _, _ -> raise "offline" end)
    end

    dispatch(hunt, "b")
    refute_received {:attempt, "b"}
    refute Store.get(hunt.id).active?
  end

  test "only a successfully delivered alert consumes stop-on-first", %{hunt: hunt} do
    {:ok, hunt} = Store.set_mode(hunt.id, :alert_only)
    dispatch(hunt, "a", prepare_alert: fn _, _ -> fn -> {:error, :offline} end end)
    assert Store.get(hunt.id).active?
    dispatch(hunt, "b")
    dispatch(hunt, "a")
    assert_received {:alert, "b"}
    refute_received {:alert, "a"}
    refute Store.get(hunt.id).active?
  end

  test "a mode edit during alert preparation prevents delivery", %{hunt: hunt} do
    {:ok, hunt} = Store.set_mode(hunt.id, :alert_only)

    dispatch(hunt, "a",
      prepare_alert: fn _, _ ->
        Store.set_mode(hunt.id, :auto_book)
        fn -> send(self(), :sent) end
      end
    )

    refute_received :sent
    assert Store.get(hunt.id).active?
  end

  test "a claim cannot be duplicated or finalized twice", %{hunt: hunt} do
    assert {:ok, first} = Store.claim(hunt, slot("a"))
    assert {:error, :stale_hunt} = Store.claim(hunt, slot("b"))
    assert :ok = Store.finish(first, :rejected)
    assert {:ok, second} = Store.claim(hunt, slot("b"))
    assert :superseded = Store.finish(first, :success)
    assert Store.get(hunt.id) == second
    assert :ok = Store.finish(second, :success)
    refute Store.get(hunt.id).active?
  end

  test "an interrupted claim stays paused across unrelated writes and restart", %{hunt: hunt} do
    assert {:ok, _} = Store.claim(hunt, slot("a"))
    assert {:ok, _} = Store.create_default()
    restart_store()
    refute Store.get(hunt.id).active?
    dispatch(hunt, "b")
    refute_received {:attempt, _}
  end

  test "a restart invalidates old snapshots even with unchanged values", %{hunt: hunt} do
    restart_store()
    dispatch(hunt, "a")
    refute_received {:attempt, _}
    dispatch(Store.get(hunt.id), "b")
    assert_received {:attempt, "b"}
  end

  test "a deleted hunt is not recreated by completion", %{hunt: hunt} do
    Process.put(:during_book, fn ->
      assert :ok = Store.delete(hunt.id)
      {:ok, %{}}
    end)

    dispatch(hunt, "a")
    assert_received {:attempt, "a"}
    assert Store.get(hunt.id) == nil
    restart_store()
    assert Store.get(hunt.id) == nil
  end

  test "a raised alert releases the claim, not an already confirmed booking", %{hunt: hunt} do
    {:ok, hunt} = Store.set_mode(hunt.id, :alert_only)

    assert_raise RuntimeError, "offline", fn ->
      dispatch(hunt, "a", prepare_alert: fn _, _ -> fn -> raise "offline" end end)
    end

    assert Store.get(hunt.id).active?
    dispatch(hunt, "b")
    assert_received {:alert, "b"}
    refute Store.get(hunt.id).active?
  end

  test "an ambiguous transport failure suspends even a continuing hunt", %{hunt: hunt} do
    {:ok, hunt} = Store.set_after_match(hunt.id, :continue)
    Process.put(:during_book, fn -> {:error, {:transport, :timeout}} end)
    dispatch(hunt, "a")
    assert_received {:notified, {:error, :hunt_outcome_uncertain}, false}
    dispatch(hunt, "b")
    refute_received {:attempt, "b"}
    restart_store()
    refute Store.get(hunt.id).active?
  end

  test "a server error is not proof of rejection", %{hunt: hunt} do
    Process.put(:during_book, fn -> {:error, {:upstream, 500, "unknown"}} end)
    dispatch(hunt, "a")
    assert_received {:notified, {:error, :hunt_outcome_uncertain}, false}
    refute Store.get(hunt.id).active?
  end

  test "an exception during a write leaves the hunt paused", %{hunt: hunt} do
    Process.put(:during_book, fn -> raise "lost response" end)
    dispatch(hunt, "a")
    assert_received {:notified, {:error, :hunt_outcome_uncertain}, false}
    refute Store.get(hunt.id).active?
  end

  test "an unwritable store prevents the automatic action", %{hunt: hunt, path: path} do
    File.mkdir!(path <> ".tmp")
    dispatch(hunt, "a")
    refute_received {:attempt, _}
    assert_received {:notified, {:error, :persistence_failed}, true}
    assert Store.get(hunt.id) == hunt
  end

  test "failed rearm retains the durable pause without losing the receipt", %{hunt: hunt, path: path} do
    {:ok, hunt} = Store.set_after_match(hunt.id, :continue)

    Process.put(:during_book, fn ->
      File.mkdir!(path <> ".tmp")
      {:ok, %{}}
    end)

    dispatch(hunt, "a")
    assert_received {:notified, {:ok, %{hunt_paused: true}}, false}
    dispatch(hunt, "b")
    refute_received {:attempt, "b"}
    restart_store()
    refute Store.get(hunt.id).active?
  end

  test "failed edits pause locally and do not acknowledge success", %{
    hunt: hunt,
    path: path
  } do
    File.mkdir!(path <> ".tmp")

    for result <- [
          Store.deactivate(hunt.id),
          Store.set_mode(hunt.id, :alert_only),
          Store.create_default(),
          Store.clear_active_booking_blocks(),
          Store.delete(hunt.id)
        ] do
      assert {:error, :persistence_failed} = result
    end

    assert [%Hunt{active?: false, mode: :auto_book}] = Store.list()
    restart_store()
    assert [%Hunt{active?: true, mode: :auto_book}] = Store.list()
  end

  for change <- [:deactivate, :delete, :set_mode] do
    test "failed #{change} prevents action even after storage recovers", %{hunt: hunt, path: path} do
      File.mkdir!(path <> ".tmp")

      result =
        case unquote(change) do
          :deactivate -> Store.deactivate(hunt.id)
          :delete -> Store.delete(hunt.id)
          :set_mode -> Store.set_mode(hunt.id, :alert_only)
        end

      assert {:error, :persistence_failed} = result
      File.rmdir!(path <> ".tmp")
      refute Store.get(hunt.id).active?
      dispatch(hunt, "a")
      dispatch(Store.get(hunt.id), "b")
      refute_received :inventory
      refute_received {:attempt, _}
      assert {:ok, %{active?: false}} = Store.deactivate(hunt.id)
      restart_store()
      refute Store.get(hunt.id).active?
    end
  end

  test "mkdir and rename failures pause locally without claiming success", %{hunt: hunt, path: path} do
    destination = path <> ".dir"
    File.mkdir!(destination)

    for invalid <- [Path.join(path, "hunts.json"), destination, nil] do
      Application.put_env(:lacuna, :hunt_store_path, invalid)
      assert {:error, :persistence_failed} = Store.deactivate(hunt.id)
      refute Store.get(hunt.id).active?
    end

    refute File.exists?(destination <> ".tmp")
    Application.put_env(:lacuna, :hunt_store_path, path)
    assert {:ok, _} = Store.deactivate(hunt.id)
    restart_store()
    refute Store.get(hunt.id).active?
  end

  defp restart_store do
    stop_supervised!(Store)
    start_supervised!(Store)
  end

  defp dispatch(hunt, id, overrides \\ []) do
    opts = [
      booking_opts: [api: Backend, session: :synthetic, booker: Booker],
      notify: fn h, _, result ->
        send(self(), {:notified, result, Store.get(h.id) && Store.get(h.id).active?})
        {:ok, %{}}
      end,
      prepare_alert: fn _, slot ->
        fn ->
          send(self(), {:alert, slot.facility_id})
          {:ok, %{}}
        end
      end
    ]

    Views.handle_hunt(hunt, slot(id), Keyword.merge(opts, overrides))
  end

  defp slot(id) do
    %Slot{
      facility_id: id,
      facility_name: "Synthetic",
      date: ~D[2099-01-01],
      start_time: if(id == "a", do: ~T[18:00:00], else: ~T[20:00:00]),
      end_time: if(id == "a", do: ~T[19:00:00], else: ~T[21:00:00])
    }
  end
end
