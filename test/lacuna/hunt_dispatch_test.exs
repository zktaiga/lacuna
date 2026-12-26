defmodule Lacuna.HuntDispatchTest do
  use ExUnit.Case, async: false

  alias Lacuna.Backend.Cache
  alias Lacuna.Hunts.{Hunt, Store}
  alias Lacuna.Slot
  alias Lacuna.Telegram.{Callbacks, HuntsView, Views}
  alias Lacuna.Watcher.Poller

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
          {:ok, paused} = Store.deactivate(id)
          {:ok, _} = Store.activate(id, paused.revision)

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
        {:ok, pending} = Store.deactivate(hunt.id)
        send(self(), Store.activate(hunt.id, pending.revision))
        authorize.()
      end)

    assert {:error, :stale_hunt} = result
    assert_received {:error, :stale_hunt}
    assert %{active?: false, claim: nil} = Store.get(hunt.id)
  end

  test "replayed Resume and no-op edits preserve stop-on-first during a write", %{hunt: hunt} do
    {:ok, _} = Store.deactivate(hunt.id)
    data = resume_button(hunt.id)
    assert {:ack, "Updated"} = callback(data)

    Process.put(:during_book, fn ->
      send(self(), callback(data))
      {:ok, _} = Store.set_after_match(hunt.id, :stop_on_first)
      {:ok, %{}}
    end)

    dispatch(Store.get(hunt.id), "a")
    assert_received {:ack, "Controls refreshed" <> _, true}
    assert_received {:notified, {:ok, _}, false}
    assert %{active?: false, blocked_reason: nil} = Store.get(hunt.id)
  end

  test "changing policy during a write saves the edit without rearming", %{hunt: hunt} do
    Process.put(:during_book, fn ->
      {:ok, _} = Store.set_after_match(hunt.id, :continue)
      {:ok, %{}}
    end)

    dispatch(hunt, "a")
    assert_received {:attempt, "a"}
    assert %{active?: false, after_match: :continue, claim: nil} = Store.get(hunt.id)
    dispatch(Store.get(hunt.id), "b")
    refute_received {:attempt, "b"}
  end

  for {outcome, restart?} <- [success: false, timeout: false, timeout: true] do
    test "edit during #{outcome} (restart: #{restart?}) never arms a fresh event", %{
      hunt: hunt
    } do
      {:ok, hunt} = Store.toggle_time(hunt.id, ~T[18:00:00])

      Process.put(:during_book, fn ->
        {:ok, edited} = Store.toggle_time(hunt.id, ~T[20:00:00])
        send(self(), {:edited, edited.active?})
        if unquote(restart?), do: restart_store()
        if unquote(outcome) == :success, do: {:ok, %{}}, else: {:error, {:transport, :timeout}}
      end)

      dispatch(hunt, "a")
      Process.delete(:during_book)
      assert_received {:attempt, "a"}
      before = Store.get(hunt.id)
      restart_store()
      reloaded = Store.get(hunt.id)
      dispatch(reloaded, "b")
      refute_received {:attempt, "b"}
      assert_received {:edited, false}
      assert_received {:notified, result, false}

      if unquote(outcome) == :success,
        do: assert(match?({:ok, _}, result)),
        else: assert(result == {:error, :hunt_outcome_uncertain})

      for state <- [before, reloaded] do
        assert %{active?: false, claim: nil, times: [~T[18:00:00], ~T[20:00:00]]} = state
      end
    end
  end

  test "an edit during successful alert delivery retains the edit and the stop", %{hunt: hunt} do
    {:ok, hunt} = Store.set_mode(hunt.id, :alert_only)

    dispatch(hunt, "a",
      prepare_alert: fn _, _ ->
        fn ->
          {:ok, _} = Store.rename(hunt.id, "edited")
          {:ok, %{}}
        end
      end
    )

    restart_store()
    dispatch(Store.get(hunt.id), "b")
    refute_received {:alert, _}
    assert %{active?: false, name: "edited"} = Store.get(hunt.id)
  end

  test "a killed claimant leaves the live store paused for reconciliation", %{hunt: hunt} do
    owner = self()
    store = Process.whereis(Store)
    Process.register(owner, Poller)

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:during_book, fn ->
          send(owner, :in_flight)
          Process.exit(self(), :kill)
        end)

        dispatch(hunt, "a")
      end)

    assert_receive :in_flight, 1_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000
    assert_receive :hunts_changed, 1_000
    assert Process.whereis(Store) == store
    assert %{active?: false, claim: nil, blocked_reason: "reconcile"} = Store.get(hunt.id)
    dispatch(Store.get(hunt.id), "b")
    refute_received {:attempt, _}
    restart_store()
    assert %{active?: false, blocked_reason: "reconcile"} = Store.get(hunt.id)
    assert {:ack, "Updated"} = callback(resume_button(hunt.id))
    assert %{active?: true, blocked_reason: nil} = Store.get(hunt.id)
  end

  for outcome <- [:success, :timeout] do
    test "a displayed Resume cannot replay after #{outcome} or reload", %{hunt: hunt} do
      {:ok, _} = Store.deactivate(hunt.id)
      data = resume_button(hunt.id)
      assert {:ack, "Updated"} = callback(data)
      assert_received {:detail, _}
      if unquote(outcome) == :timeout, do: Process.put(:during_book, fn -> {:error, :timeout} end)
      dispatch(Store.get(hunt.id), "a")
      assert_received {:attempt, "a"}
      refute Store.get(hunt.id).active?
      assert {:ack, "Controls refreshed" <> _, true} = callback(data)
      assert_received {:detail, _}
      refute Store.get(hunt.id).active?
      before_restart = resume_button(hunt.id)
      restart_store()
      refute Store.get(hunt.id).active?

      for stale <- [data, before_restart, "hunt:resume:#{hunt.id}"] do
        assert {:ack, "Controls refreshed" <> _, true} = callback(stale)
        refute Store.get(hunt.id).active?
      end

      assert {:ack, "Updated"} = callback(resume_button(hunt.id))
      assert Store.get(hunt.id).active?
    end
  end

  test "a paused-mode edit invalidates the displayed Resume", %{hunt: hunt} do
    {:ok, _} = Store.deactivate(hunt.id)
    {:ok, _} = Store.set_mode(hunt.id, :alert_only)
    data = resume_button(hunt.id)
    {:ok, _} = Store.set_mode(hunt.id, :auto_book)
    assert {:ack, "Controls refreshed" <> _, true} = callback(data)
    refute Store.get(hunt.id).active?
  end

  test "an uncertain write evicts cached booking advice before notification", %{hunt: hunt} do
    start_supervised!(Cache)
    Cache.put(:my_bookings, [], 60)
    Process.put(:during_book, fn -> {:error, {:transport, :timeout}} end)
    dispatch(hunt, "a", notify: fn _, _, _ -> send(self(), {:cache, Cache.get(:my_bookings)}) end)
    assert_received {:cache, :miss}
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

  @thu ~D[2099-01-01]
  @fri ~D[2099-01-02]

  test "a malformed first tick cannot prime a false opening" do
    start_supervised!(Lacuna.Bus)
    Lacuna.Bus.subscribe()
    assert {:error, {"f1", @thu, :invalid_availability}, failed} =
             tick(%Poller{}, %{{"f1", @thu} => :bad})
    assert {:ok, _} = tick(failed, %{{"f1", @thu} => :open})
    refute_received {:lacuna_event, _}
  end

  test "one malformed cell discards the entire tick, not the last good baseline" do
    start_supervised!(Lacuna.Bus)
    Lacuna.Bus.subscribe()
    cells = %{{"f1", @thu} => :open, {"f2", @fri} => :open}
    {:ok, warm} = tick(%Poller{}, cells)
    assert {:error, {"f2", @fri, :invalid_availability}, failed} =
             tick(warm, %{{"f2", @fri} => :bad})
    assert failed.snapshot == warm.snapshot
    assert failed.coverage == warm.coverage
    assert {:ok, _} = tick(failed, cells)
    refute_received {:lacuna_event, _}
  end

  test "warm expansion baselines new cells but a real reopen dispatches", %{hunt: hunt} do
    start_supervised!(Lacuna.Bus)
    Lacuna.Bus.subscribe()
    {:ok, _} = Store.deactivate(hunt.id)
    {:ok, narrow} = Store.create_default()
    {:ok, narrow} = Store.update(narrow.id, &%{&1 | weekdays: ["Thu"], times: []})
    cells = %{{"f1", @thu} => :open, {"f1", @fri} => :open}
    {:ok, warm} = tick(%Poller{}, cells)
    assert {:ack, "Updated"} = callback(resume_button(hunt.id))
    cells = Map.put(cells, {"f2", @thu}, :open)
    {:ok, expanded} = tick(warm, cells)
    assert_received {:lacuna_event, {:hunt_slot_opened, ^narrow, %{facility_id: "f2"}}}
    {:ok, stable} = tick(expanded, cells)
    refute_received {:lacuna_event, _}
    {:ok, closed} = tick(stable, Map.delete(cells, {"f1", @fri}))
    assert_received {:lacuna_event, {:hunt_slot_closed, _, %{date: @fri}}}
    {:ok, _} = tick(closed, cells)
    assert_received {:lacuna_event, {:hunt_slot_opened, resumed, %{date: @fri} = slot}}
    refute_received {:lacuna_event, _}
    assert resumed == Store.get(hunt.id)
    dispatch(resumed, slot)
    assert_received {:attempt, "f1"}
    refute Store.get(hunt.id).active?
  end

  test "rolling the window silently drops and adds dates, but keeps observed empty cells" do
    start_supervised!(Lacuna.Bus)
    Lacuna.Bus.subscribe()
    {:ok, warm} = tick(%Poller{}, %{{"f1", @thu} => :open})
    cells = %{{"f1", @fri} => :open, {"f1", Date.add(@fri, 1)} => :open}
    {:ok, _} = tick(warm, cells, @fri)
    assert_received {:lacuna_event, {:hunt_slot_opened, _, %{date: @fri}}}
    refute_received {:lacuna_event, _}
  end

  defp tick(state, cells, today \\ @thu) do
    fetch = fn id, date ->
      value = Map.get(cells, {id, date}, :closed)

      {:ok,
       %{
         "facility_id" => id,
         "is_facility_fixed_slot_based" => true,
         "fixed_time_slots" => if(value == :closed, do: %{}, else: %{"a" => "18:00 - 19:00"}),
         "booked_slots_on_date" => if(value == :bad, do: %{}, else: [])
       }}
    end

    Poller.run_tick(state, today: today, fetch: fetch)
  end

  defmodule View do
    def edit_detail(pid, id), do: send(pid, {:detail, id})
  end

  defp callback(data), do: Callbacks.dispatch_hunt(data, self(), View)

  defp resume_button(id) do
    rows = HuntsView.detail_markup(Store.get(id)).inline_keyboard
    [data] = for row <- rows, %{text: "Resume", callback_data: data} <- row, do: data
    assert byte_size(data) <= 64
    data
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

    slot = if is_binary(id), do: slot(id), else: id
    Views.handle_hunt(hunt, slot, Keyword.merge(opts, overrides))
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
