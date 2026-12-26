defmodule Lacuna.Hunts.Store do
  @moduledoc "Persistent store and mutation API for standing hunts."

  use GenServer
  require Logger

  alias Lacuna.Config
  alias Lacuna.Hunts.Hunt

  ## Public API

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def list, do: GenServer.call(__MODULE__, :list)
  def active, do: GenServer.call(__MODULE__, :active)
  def get(id), do: GenServer.call(__MODULE__, {:get, id})
  def active?, do: active() != []

  def create_default do
    GenServer.call(__MODULE__, :create_default)
  end

  def toggle_day(id, day), do: update(id, fn h -> %{h | weekdays: toggle(h.weekdays, day)} end)

  def toggle_time(id, time),
    do: update(id, fn h -> %{h | times: toggle_time_value(h.times, time)} end)

  def set_mode(id, mode), do: update(id, fn h -> %{h | mode: mode, blocked_reason: nil} end)

  def set_after_match(id, after_match),
    do: update(id, fn h -> %{h | after_match: after_match} end)

  def rename(id, name), do: update(id, fn h -> %{h | name: name} end)
  def delete(id), do: GenServer.call(__MODULE__, {:delete, id})
  def activate(id, revision), do: GenServer.call(__MODULE__, {:activate, id, revision})
  def deactivate(id), do: update(id, fn h -> %{h | active?: false} end)
  def block(id, reason), do: update(id, fn h -> %{h | blocked_reason: to_string(reason)} end)
  def clear_block(id), do: update(id, fn h -> %{h | blocked_reason: nil} end)
  def clear_active_booking_blocks, do: GenServer.call(__MODULE__, :clear_active_booking_blocks)

  def matches(slot) do
    active()
    |> Enum.filter(&Hunt.matches?(&1, slot))
  end

  # This early check saves unnecessary reads. Only claim/2 authorizes an effect.
  def current?(%Hunt{} = hunt, slot), do: eligible?(get(hunt.id), hunt, slot)

  def claim(%Hunt{} = hunt, slot), do: GenServer.call(__MODULE__, {:claim, hunt, slot})

  def finish(%Hunt{claim: token} = claimed, outcome) when is_reference(token),
    do: GenServer.call(__MODULE__, {:finish, claimed, outcome})

  # [] means every day, not the empty set. A single unrestricted hunt
  # therefore wins over any narrower weekday filters in the same snapshot.
  def selected_weekdays(hunts \\ list()) do
    active = Enum.filter(hunts, &Hunt.active?/1)

    if Enum.any?(active, &(&1.weekdays == [])) do
      []
    else
      active |> Enum.flat_map(& &1.weekdays) |> Enum.uniq()
    end
  end

  def time_options do
    Config.load!().hunt.time_options
    |> Enum.map(&parse_time!/1)
  end

  def update(id, fun) when is_function(fun, 1), do: GenServer.call(__MODULE__, {:update, id, fun})

  ## GenServer

  @impl true
  def init(_opts), do: {:ok, load()}

  @impl true
  def handle_call(:list, _from, state), do: {:reply, Map.values(state), state}

  def handle_call(:active, _from, state) do
    {:reply, state |> Map.values() |> Enum.filter(&Hunt.active?/1), state}
  end

  def handle_call({:get, id}, _from, state), do: {:reply, Map.get(state, id), state}

  def handle_call(:create_default, _from, state) do
    prefs = Config.load!()
    active_count = state |> Map.values() |> Enum.count(&Hunt.active?/1)

    if active_count >= prefs.hunt.max_active_hunts do
      {:reply, {:error, :max_active_hunts}, state}
    else
      hunt =
        Hunt.new(%{
          weekdays: [],
          times: Enum.map(prefs.hunt.default_times, &parse_time!/1),
          after_match: String.to_atom(prefs.hunt.default_after_match)
        })

      commit(state, Map.put(state, hunt.id, hunt), {:ok, hunt})
    end
  end

  def handle_call({:activate, id, revision}, _from, state) do
    case Map.get(state, id) do
      %Hunt{active?: false, claim: nil, revision: ^revision} = hunt when is_binary(revision) ->
        reason = if hunt.blocked_reason != "reconcile", do: hunt.blocked_reason
        active = Hunt.touch(%{hunt | active?: true, blocked_reason: reason})
        commit(state, Map.put(state, id, active), {:ok, active}, pause_on_error: hunt)

      _ ->
        {:reply, {:error, :stale_hunt}, state}
    end
  end

  def handle_call({:update, id, fun}, _from, state) do
    case Map.get(state, id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      hunt ->
        updated = edit(hunt, fun.(hunt))
        commit(state, Map.put(state, id, updated), {:ok, updated}, pause_on_error: hunt)
    end
  end

  def handle_call({:delete, id}, _from, state) do
    case Map.get(state, id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      hunt ->
        result = commit(state, Map.delete(state, id), :ok, pause_on_error: hunt)

        if hunt.claim && match?({:reply, :ok, _}, result),
          do: Process.demonitor(hunt.claim, [:flush])

        result
    end
  end

  def handle_call(:clear_active_booking_blocks, _from, state) do
    new_state =
      Map.new(state, fn {id, hunt} ->
        if is_nil(hunt.claim) and hunt.blocked_reason == "active_booking_limit" do
          {id, Hunt.touch(%{hunt | blocked_reason: nil})}
        else
          {id, hunt}
        end
      end)

    commit(state, new_state, :ok)
  end

  # Linearization point: check the latest intent and reserve it in one call.
  # Never do network I/O in the store. A claim is paused on disk until a
  # known outcome releases it, including across unrelated writes and restarts.
  def handle_call({:claim, hunt, slot}, {owner, _}, state) do
    current = Map.get(state, hunt.id)

    if eligible?(current, hunt, slot) do
      claimed = %{current | claim: Process.monitor(owner)}
      result = commit(state, Map.put(state, hunt.id, claimed), {:ok, claimed}, wake: false)
      if match?({:reply, {:error, _}, _}, result), do: Process.demonitor(claimed.claim, [:flush])
      result
    else
      {:reply, {:error, :stale_hunt}, state}
    end
  end

  def handle_call({:finish, %Hunt{claim: token} = claimed, outcome}, _from, state) do
    case Map.get(state, claimed.id) do
      ^claimed ->
        Process.demonitor(token, [:flush])
        paused = recovery_state(claimed)
        success? = outcome == :success
        stop? = outcome == :uncertain or (success? and claimed.after_match == :stop_on_first)
        released = if stop?, do: Hunt.touch(paused), else: %{claimed | claim: nil}
        released = if success?, do: %{released | blocked_reason: nil}, else: released

        # A failed rearm must leave the already durable pause in memory too.
        commit(state, Map.put(state, claimed.id, released), :ok, pause_on_error: paused)

      %Hunt{claim: ^token} = edited ->
        Process.demonitor(token, [:flush])
        {:reply, :superseded, recover(state, edited)}

      _ ->
        {:reply, :superseded, state}
    end
  end

  @impl true
  def handle_info({:DOWN, token, :process, _, _}, state) when is_reference(token) do
    case Enum.find(state, fn {_id, hunt} -> hunt.claim == token end) do
      nil ->
        {:noreply, state}

      {_, hunt} ->
        Lacuna.Bookings.invalidate()
        {:noreply, recover(state, hunt)}
    end
  end

  # Every successful write already saved the recovery state. Release only the
  # matching monitor, retaining any edits, and require a fresh Resume.
  defp recover(state, hunt) do
    wake_poller()
    Map.put(state, hunt.id, Hunt.touch(recovery_state(hunt)))
  end

  defp eligible?(%Hunt{claim: nil, revision: rev} = current, %Hunt{revision: rev} = hunt, slot)
       when is_binary(rev) do
    current.mode == hunt.mode and current.after_match == hunt.after_match and
      current.mode in [:alert_only, :auto_book] and
      current.after_match in [:stop_on_first, :continue] and
      Hunt.matches?(current, slot)
  end

  defp eligible?(_, _, _), do: false

  # No-op controls can retry a save without revoking an unchanged claim.
  defp edit(hunt, hunt), do: hunt

  defp edit(hunt, changed) do
    # An edit invalidates authorization before send, but cannot recall a write
    # already in flight. Keep the monitor until finish or DOWN; never rearm here.
    active? = hunt.active? and changed.active? and is_nil(hunt.claim)

    reason =
      if hunt.claim || hunt.blocked_reason == "reconcile",
        do: "reconcile",
        else: changed.blocked_reason

    Hunt.touch(%{changed | active?: active?, claim: hunt.claim, blocked_reason: reason})
  end

  defp recovery_state(%Hunt{claim: nil} = hunt), do: hunt
  defp recovery_state(hunt), do: %{hunt | claim: nil, active?: false, blocked_reason: "reconcile"}

  defp commit(state, next, reply, opts \\ []) do
    case persist(next) do
      :ok ->
        if Keyword.get(opts, :wake, true), do: wake_poller()
        {:reply, reply, next}

      {:error, _} ->
        Logger.warning("Could not save hunts")
        {:reply, {:error, :persistence_failed}, pause_locally(state, opts[:pause_on_error])}
    end
  end

  # A failed edit or deletion must not keep dispatching on the old intent.
  # This is not a successful save: retry before a restart restores old settings.
  defp pause_locally(state, nil), do: state

  defp pause_locally(state, hunt) do
    wake_poller()
    reason = if hunt.claim, do: "reconcile", else: hunt.blocked_reason
    Map.put(state, hunt.id, Hunt.touch(%{hunt | active?: false, blocked_reason: reason}))
  end

  defp load do
    with path when is_binary(path) and path != "" <- path(),
         {:ok, raw} <- File.read(path),
         {:ok, list} when is_list(list) <- Jason.decode(raw) do
      Map.new(list, fn item ->
        hunt = Hunt.from_json(item)
        {hunt.id, hunt}
      end)
    else
      _ -> %{}
    end
  end

  defp persist(state) do
    with path when is_binary(path) and path != "" <- path(),
         :ok <- File.mkdir_p(Path.dirname(path)),
         hunts = Enum.map(Map.values(state), &Hunt.to_json(recovery_state(&1))),
         {:ok, data} <- Jason.encode(hunts),
         tmp = path <> ".tmp",
         :ok <- File.write(tmp, data) do
      case File.rename(tmp, path) do
        :ok ->
          :ok

        {:error, _} = error ->
          File.rm(tmp)
          error
      end
    else
      _ -> {:error, :persistence_failed}
    end
  end

  defp path, do: Application.get_env(:lacuna, :hunt_store_path)

  defp toggle(list, value) do
    if value in list, do: List.delete(list, value), else: list ++ [value]
  end

  defp toggle_time_value(list, %Time{} = value) do
    value = Time.truncate(value, :second)

    if Enum.any?(list, &(Time.compare(&1, value) == :eq)) do
      Enum.reject(list, &(Time.compare(&1, value) == :eq))
    else
      list ++ [value]
    end
  end

  defp parse_time!(value) when is_binary(value) do
    value = if String.length(value) == 5, do: value <> ":00", else: value
    {:ok, time} = Time.from_iso8601(value)
    Time.truncate(time, :second)
  end

  defp wake_poller do
    case Process.whereis(Lacuna.Watcher.Poller) do
      pid when is_pid(pid) -> send(pid, :hunts_changed)
      _ -> :ok
    end
  end
end
