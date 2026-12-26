defmodule Lacuna.Hunts.Action do
  @moduledoc "One-shot dispatch of a matching hunt, outside the store process."

  alias Lacuna.Hunts.{Hunt, Store}

  # The default booker claims after its final inventory read. It also checks
  # ownership after any session-lease wait, just before sending the request.
  def book(
        %{actor: :hunt_auto_book, hunt_id: id, hunt: %Hunt{id: id, mode: :auto_book} = hunt},
        slot,
        send_request
      ) do
    with {:ok, claimed} <- Store.claim(hunt, slot) do
      before_send = fn ->
        if Store.get(id) == claimed, do: :ok, else: {:error, :stale_hunt}
      end

      result = attempt(send_request, before_send)
      outcome = outcome(result)
      if outcome == :uncertain, do: Lacuna.Bookings.invalidate()
      saved = Store.finish(claimed, outcome)

      case {outcome, saved} do
        {:uncertain, _} -> {:error, :hunt_outcome_uncertain}
        {:success, {:error, _}} -> {:ok, Map.put(elem(result, 1), :hunt_paused, true)}
        {:rejected, {:error, _}} -> {:error, :persistence_failed}
        _ -> result
      end
    end
  end

  def book(%{actor: :hunt_auto_book}, _, _), do: {:error, :stale_hunt}
  def book(_manual, _slot, send_request), do: send_request.(fn -> :ok end)

  defp attempt(send_request, before_send) do
    send_request.(before_send)
  catch
    _, _ -> {:error, :hunt_outcome_uncertain}
  end

  # A transport failure, malformed reply or unconfirmed write is not a
  # rejection. Leave the hunt paused for reconciliation, even on :continue.
  defp outcome({:ok, receipt}) when is_map(receipt), do: :success
  defp outcome({:error, {:upstream, code, _}}) when code in [409, "409"], do: :rejected
  defp outcome({:error, :stale_hunt}), do: :rejected
  defp outcome(_), do: :uncertain

  def alert(%Hunt{mode: :alert_only} = hunt, slot, deliver) do
    with {:ok, claimed} <- Store.claim(hunt, slot) do
      result =
        try do
          deliver.()
        catch
          kind, reason ->
            Store.finish(claimed, :rejected)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      # Stop on the first delivered alert, not the first attempted send.
      outcome = if match?({:ok, _}, result), do: :success, else: :rejected
      Store.finish(claimed, outcome)
    end
  end
end
