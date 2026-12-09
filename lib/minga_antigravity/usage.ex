defmodule MingaAntigravity.Usage do
  @moduledoc """
  On-demand quota reader backed by `agy usage --json`.

  Quota checks only run when explicitly requested by the user (for example via `:antigravity_usage`), never on a background timer.
  """

  @type bucket :: %{
          id: String.t(),
          name: String.t(),
          window: String.t(),
          remaining_percent: non_neg_integer(),
          reset_time: String.t() | nil
        }

  @type group :: %{
          name: String.t(),
          buckets: [bucket()]
        }

  @doc "Runs `agy usage --json` once on demand and returns parsed quota groups."
  @spec fetch(keyword()) :: {:ok, [group()]} | {:error, String.t()}
  def fetch(opts \\ []) do
    binary = resolve_binary(opts)

    case System.find_executable(binary) do
      nil ->
        {:error, "Antigravity CLI (#{binary}) was not found on PATH."}

      exe ->
        case System.cmd(exe, ["usage", "--json"], stderr_to_stdout: true) do
          {output, 0} ->
            parse(output)

          {output, code} ->
            {:error, classify_cli_error(output, code)}
        end
    end
  end

  @doc "Parses raw `agy usage --json` stdout into quota groups."
  @spec parse(binary()) :: {:ok, [group()]} | {:error, String.t()}
  def parse(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, %{"status" => "SUCCESS"} = decoded} ->
        case get_in(decoded, ["command", "data", "groups"]) do
          groups when is_list(groups) ->
            {:ok, Enum.map(groups, &parse_group/1)}

          _other ->
            {:error, "Unexpected agy usage output: missing quota groups."}
        end

      {:ok, %{"error" => message}} when is_binary(message) ->
        {:error, classify_message(message)}

      {:ok, %{"response" => message}} when is_binary(message) and message != "" ->
        {:error, classify_message(message)}

      {:ok, %{"status" => status}} when is_binary(status) ->
        {:error, "agy usage returned status #{status}."}

      {:ok, _other} ->
        {:error, "Unexpected agy usage JSON payload."}

      {:error, _reason} ->
        {:error, "Could not parse agy usage JSON output."}
    end
  end

  @doc "Formats parsed quota groups into a single-line summary for editor notices."
  @spec format_summary([group()]) :: String.t()
  def format_summary([]), do: "Antigravity quota: no quota groups reported."

  def format_summary(groups) when is_list(groups) do
    summary =
      Enum.map_join(groups, " | ", fn group ->
        buckets =
          Enum.map_join(group.buckets, ", ", fn bucket ->
            "#{bucket.window}: #{bucket.remaining_percent}%"
          end)

        "#{group.name} (#{buckets})"
      end)

    "Antigravity quota: #{summary}"
  end

  @doc "Editor command callback for `:antigravity_usage`."
  @spec check_command(term()) :: term()
  def check_command(editor_state) do
    message =
      case fetch() do
        {:ok, groups} -> format_summary(groups)
        {:error, reason} -> "Antigravity quota unavailable: #{reason}"
      end

    if Code.ensure_loaded?(Minga.Extension.Supervisor) do
      MingaEditor.Extension.EditorAPI.notice(editor_state, message)
    else
      editor_state
    end
  end

  @spec resolve_binary(keyword()) :: String.t()
  defp resolve_binary(opts) do
    case Keyword.get(opts, :binary) do
      binary when is_binary(binary) ->
        binary

      nil ->
        if Code.ensure_loaded?(Minga.Extension.Supervisor) do
          Minga.Config.get_extension_option(:minga_antigravity, :binary) || "agy"
        else
          "agy"
        end
    end
  end

  @spec parse_group(map()) :: group()
  defp parse_group(group) do
    buckets =
      group
      |> Map.get("buckets", [])
      |> Enum.map(&parse_bucket/1)

    %{
      name: Map.get(group, "name", "Quota"),
      buckets: buckets
    }
  end

  @spec parse_bucket(map()) :: bucket()
  defp parse_bucket(bucket) do
    fraction = Map.get(bucket, "remaining_fraction", 0)

    percent =
      cond do
        is_number(fraction) ->
          fraction |> Kernel.*(100) |> round() |> max(0) |> min(100)

        true ->
          0
      end

    %{
      id: Map.get(bucket, "id", ""),
      name: Map.get(bucket, "name", ""),
      window: Map.get(bucket, "window", "window"),
      remaining_percent: percent,
      reset_time: Map.get(bucket, "reset_time")
    }
  end

  @spec classify_cli_error(String.t(), integer()) :: String.t()
  defp classify_cli_error(output, code) do
    trimmed = String.trim(output)

    case JSON.decode(trimmed) do
      {:ok, %{"error" => msg}} when is_binary(msg) ->
        classify_message(msg)

      {:ok, %{"response" => msg}} when is_binary(msg) and msg != "" ->
        classify_message(msg)

      _other ->
        if trimmed == "",
          do: "agy usage exited with status #{code}.",
          else: classify_message(trimmed)
    end
  end

  @spec classify_message(String.t()) :: String.t()
  defp classify_message(message) do
    lower = String.downcase(message)

    if String.contains?(lower, ["not logged in", "not signed in", "authentication", "sign in"]) do
      "Antigravity CLI is not signed in. Run: agy"
    else
      message
    end
  end
end
