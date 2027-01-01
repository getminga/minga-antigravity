defmodule MingaAntigravity.SessionMapTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.SessionMap

  @tag :tmp_dir
  test "concurrent saves keep all bindings without restoring a deleted binding", %{tmp_dir: dir} do
    opts = [store_path: Path.join(dir, "sessions.json")]
    assert :ok = SessionMap.put("old-chat", "old-acp", opts)
    barrier = make_ref()

    entries = for i <- 1..12, do: {"minga-#{i}", "acp-#{i}"}

    saves =
      Enum.map(entries, fn {chat_id, acp_id} ->
        at_barrier(barrier, fn -> SessionMap.put(chat_id, acp_id, opts) end)
      end)

    tasks = [at_barrier(barrier, fn -> SessionMap.delete("old-chat", opts) end) | saves]

    for %Task{pid: pid} <- tasks do
      assert_receive {^barrier, ^pid}, 2_000
    end

    Enum.each(tasks, &send(&1.pid, barrier))
    assert Task.await_many(tasks, 10_000) == List.duplicate(:ok, 13)

    for {chat_id, acp_id} <- entries do
      assert SessionMap.get(chat_id, opts) == acp_id
    end

    assert SessionMap.get("old-chat", opts) == nil
  end

  defp at_barrier(barrier, action) do
    parent = self()

    Task.async(fn ->
      send(parent, {barrier, self()})

      receive do
        ^barrier -> action.()
      end
    end)
  end
end
