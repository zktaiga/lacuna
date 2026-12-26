defmodule Lacuna.Telegram.CallbacksTest do
  use ExUnit.Case, async: false

  alias Lacuna.Hunts.Store
  alias Lacuna.Telegram.Callbacks

  @moduletag :tmp_dir

  defmodule View do
    def edit_after(pid, id), do: send(pid, {:after, id})
    def edit_mode(pid, id), do: send(pid, {:mode, id})
    def edit_detail(pid, id), do: send(pid, {:detail, id})
    def edit_list(pid), do: send(pid, :list)
  end

  setup %{tmp_dir: dir} do
    previous = Application.fetch_env(:lacuna, :hunt_store_path)
    path = Path.join(dir, "hunts.json")
    Application.put_env(:lacuna, :hunt_store_path, path)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:lacuna, :hunt_store_path, value)
        :error -> Application.delete_env(:lacuna, :hunt_store_path)
      end
    end)

    start_supervised!(Store)
    {:ok, hunt} = Store.create_default()
    %{hunt: hunt, path: path}
  end

  test "after-match set callbacks are routed before generic after picker", %{hunt: hunt} do
    assert {:ack, "Updated"} = handle("hunt:after:set:#{hunt.id}:continue")
    assert_received {:after, _}

    assert Store.get(hunt.id).after_match == :continue
  end

  test "mode set callbacks are routed before generic mode picker", %{hunt: hunt} do
    assert {:ack, "Updated"} = handle("hunt:mode:set:#{hunt.id}:auto_book")
    assert_received {:mode, _}

    assert Store.get(hunt.id).mode == :auto_book
  end

  test "/free navigation callback data is stateless" do
    assert Lacuna.Telegram.Free.callback_data("root") == "f:root"
    assert Lacuna.Telegram.Free.callback_data("d:2026-06-04") == "f:d:2026-06-04"
    assert Lacuna.Telegram.Free.callback_data("t:2026-06-04:15-00") == "f:t:2026-06-04:15-00"
  end

  test "retrying a failed pause saves the pause, never resumes", %{hunt: hunt, path: path} do
    File.mkdir!(path <> ".tmp")
    pause = "hunt:pause:#{hunt.id}"
    assert {:ack, "Could not save" <> _, true} = handle(pause)
    refute_received {:detail, _}
    refute Store.get(hunt.id).active?

    File.rmdir!(path <> ".tmp")
    assert {:ack, "Updated"} = handle(pause)
    assert_received {:detail, _}
    stop_supervised!(Store)
    start_supervised!(Store)
    refute Store.get(hunt.id).active?
    assert {:ack, "Controls refreshed" <> _, true} = handle("hunt:toggle:#{hunt.id}")
    refute Store.get(hunt.id).active?
    assert {:ack, "Controls refreshed" <> _, true} = handle("hunt:resume:#{hunt.id}")
    refute Store.get(hunt.id).active?
  end

  test "deletion is only acknowledged after persistence", %{hunt: hunt, path: path} do
    File.mkdir!(path <> ".tmp")
    delete = "hunt:delete:#{hunt.id}"
    assert {:ack, "Could not save" <> _, true} = handle(delete)
    refute_received :list
    File.rmdir!(path <> ".tmp")
    assert {:ack, "Deleted"} = handle(delete)
    assert_received :list
    assert {:ack, "Hunt not found", true} = handle(delete)
  end

  defp handle(data), do: Callbacks.dispatch_hunt(data, self(), View)
end
