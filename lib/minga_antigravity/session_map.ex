defmodule MingaAntigravity.SessionMap do
  @moduledoc """
  Persists a bounded mapping from Minga session IDs to Antigravity ACP session IDs.

  When Minga restarts or restores a session, `MingaAntigravity.Provider` consults this map to resume the prior ACP conversation instead of starting a blank session.
  """

  @max_entries 200
  @filename "session_map.json"

  @doc "Looks up the recorded ACP session ID for `minga_session_id`, or returns `nil`."
  @spec get(String.t(), keyword()) :: String.t() | nil
  def get(minga_session_id, opts \\ []) when is_binary(minga_session_id) do
    entries = load_entries(opts)

    case Enum.find(entries, &(Map.get(&1, "minga_id") == minga_session_id)) do
      %{"acp_id" => acp_id} when is_binary(acp_id) -> acp_id
      _other -> nil
    end
  end

  @doc "Records `acp_session_id` for `minga_session_id`, keeping the 200 most recent entries."
  @spec put(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def put(minga_session_id, acp_session_id, opts \\ [])
      when is_binary(minga_session_id) and is_binary(acp_session_id) do
    now = System.os_time(:millisecond)

    entry = %{"minga_id" => minga_session_id, "acp_id" => acp_session_id, "ts" => now}

    update_entries(opts, fn entries ->
      rest = Enum.reject(entries, &(Map.get(&1, "minga_id") == minga_session_id))
      Enum.take([entry | rest], @max_entries)
    end)
  end

  @doc "Deletes any recorded ACP session ID for `minga_session_id`."
  @spec delete(String.t(), keyword()) :: :ok | {:error, term()}
  def delete(minga_session_id, opts \\ []) when is_binary(minga_session_id) do
    update_entries(
      opts,
      &Enum.reject(&1, fn entry -> Map.get(entry, "minga_id") == minga_session_id end)
    )
  end

  @spec update_entries(keyword(), ([map()] -> [map()])) :: :ok | {:error, term()}
  defp update_entries(opts, update) do
    store = if path = opts[:store_path], do: Path.expand(path), else: :extension_storage
    lock = {{__MODULE__, store}, self()}

    # Atomic replacement protects readers, but writers must also share the read and update.
    case :global.trans(lock, fn -> save_entries(update.(load_entries(opts)), opts) end, [node()]) do
      :aborted -> {:error, :session_map_lock_unavailable}
      result -> result
    end
  end

  @spec load_entries(keyword()) :: [map()]
  defp load_entries(opts) do
    case read_raw(opts) do
      {:ok, content} ->
        case JSON.decode(content) do
          {:ok, %{"entries" => entries}} when is_list(entries) -> entries
          _other -> []
        end

      _error ->
        []
    end
  end

  @spec save_entries([map()], keyword()) :: :ok | {:error, term()}
  defp save_entries(entries, opts) do
    encoded = JSON.encode!(%{"entries" => entries})
    write_raw(encoded, opts)
  end

  @spec read_raw(keyword()) :: {:ok, binary()} | {:error, term()}
  defp read_raw(opts) do
    case Keyword.get(opts, :store_path) do
      path when is_binary(path) ->
        File.read(path)

      nil ->
        if Code.ensure_loaded?(Minga.Extension.Supervisor) do
          Minga.Extension.Storage.read(:minga_antigravity, @filename)
        else
          {:error, :enoent}
        end
    end
  end

  @spec write_raw(iodata(), keyword()) :: :ok | {:error, term()}
  defp write_raw(encoded, opts) do
    case Keyword.get(opts, :store_path) do
      path when is_binary(path) ->
        dir = Path.dirname(path)
        File.mkdir_p!(dir)
        tmp = "#{path}.tmp.#{System.unique_integer([:positive])}"

        with :ok <- File.write(tmp, encoded),
             :ok <- File.rename(tmp, path) do
          :ok
        else
          error ->
            _ = File.rm(tmp)
            error
        end

      nil ->
        if Code.ensure_loaded?(Minga.Extension.Supervisor) do
          Minga.Extension.Storage.write(:minga_antigravity, @filename, encoded)
        else
          :ok
        end
    end
  end
end
