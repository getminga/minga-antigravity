defmodule MingaAntigravity.Protocol do
  @moduledoc """
  JSON-RPC 2.0 and Agent Client Protocol (ACP) message encoder/decoder for `agy acp --stdio`.
  """

  @max_diff_bytes 65_536
  @max_diff_lines 40
  @max_myers_lines 2_000

  @type rpc_id :: pos_integer() | String.t()

  @type decoded_message ::
          {:response, rpc_id(), map()}
          | {:error_response, rpc_id(), map()}
          | {:notification, String.t(), map()}
          | {:request, rpc_id(), String.t(), map()}
          | {:ignore, String.t()}

  @type update_event ::
          {:text_delta, String.t()}
          | {:thinking_delta, String.t()}
          | {:tool_start, String.t(), String.t(), map()}
          | {:tool_update, String.t(), String.t(), String.t()}
          | {:tool_end, String.t(), String.t(), :complete | :failed, String.t(), boolean()}
          | {:context_usage, non_neg_integer(), pos_integer() | nil}
          | {:available_commands, [map()]}
          | {:session_info, map()}
          | :ignored

  @doc "Encodes a JSON-RPC 2.0 request as an NDJSON line."
  @spec encode_request(rpc_id(), String.t(), map()) :: iodata()
  def encode_request(id, method, params) when is_binary(method) and is_map(params) do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => method,
      "params" => params
    }

    [JSON.encode!(payload), "\n"]
  end

  @doc "Encodes a JSON-RPC 2.0 notification as an NDJSON line."
  @spec encode_notification(String.t(), map()) :: iodata()
  def encode_notification(method, params) when is_binary(method) and is_map(params) do
    payload = %{
      "jsonrpc" => "2.0",
      "method" => method,
      "params" => params
    }

    [JSON.encode!(payload), "\n"]
  end

  @doc "Encodes a JSON-RPC 2.0 response for a server-initiated request (such as `session/request_permission`)."
  @spec encode_response(rpc_id(), map()) :: iodata()
  def encode_response(id, result) when is_map(result) do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => result
    }

    [JSON.encode!(payload), "\n"]
  end

  @doc "Builds the ACP `initialize` params."
  @spec initialize_params() :: map()
  def initialize_params do
    %{
      "protocolVersion" => 1,
      "clientCapabilities" => %{},
      "clientInfo" => %{"name" => "minga", "version" => "0.1.0"}
    }
  end

  @doc "Builds an ACP HTTP MCP server entry with bearer token authentication."
  @spec http_mcp_server(String.t(), String.t(), String.t()) :: map()
  def http_mcp_server(name, url, token)
      when is_binary(name) and is_binary(url) and is_binary(token) do
    %{
      "name" => name,
      "type" => "http",
      "url" => url,
      "headers" => [%{"name" => "Authorization", "value" => "Bearer #{token}"}]
    }
  end

  @doc "Builds the ACP `session/new` params."
  @spec session_new_params(String.t(), [map()]) :: map()
  def session_new_params(cwd, mcp_servers \\ []) when is_binary(cwd) and is_list(mcp_servers) do
    %{"cwd" => cwd, "mcpServers" => mcp_servers}
  end

  @doc "Builds the ACP `session/resume` params."
  @spec session_resume_params(String.t(), String.t(), [map()]) :: map()
  def session_resume_params(session_id, cwd, mcp_servers \\ [])
      when is_binary(session_id) and is_binary(cwd) and is_list(mcp_servers) do
    %{"sessionId" => session_id, "cwd" => cwd, "mcpServers" => mcp_servers}
  end

  @doc "Builds the ACP `session/load` params."
  @spec session_load_params(String.t(), String.t(), [map()]) :: map()
  def session_load_params(session_id, cwd, mcp_servers \\ [])
      when is_binary(session_id) and is_binary(cwd) and is_list(mcp_servers) do
    %{"sessionId" => session_id, "cwd" => cwd, "mcpServers" => mcp_servers}
  end

  @doc "Builds the ACP `session/fork` params."
  @spec session_fork_params(String.t(), String.t(), [map()]) :: map()
  def session_fork_params(session_id, cwd, mcp_servers \\ [])
      when is_binary(session_id) and is_binary(cwd) and is_list(mcp_servers) do
    %{"sessionId" => session_id, "cwd" => cwd, "mcpServers" => mcp_servers}
  end

  @doc "Builds an ACP text content block."
  @spec text_block(String.t()) :: map()
  def text_block(text) when is_binary(text) do
    %{"type" => "text", "text" => text}
  end

  @doc "Builds an ACP base64 image content block."
  @spec image_block(String.t(), binary()) :: map()
  def image_block(mime_type, raw_bytes) when is_binary(mime_type) and is_binary(raw_bytes) do
    %{
      "type" => "image",
      "mimeType" => mime_type,
      "data" => Base.encode64(raw_bytes)
    }
  end

  @doc "Builds the ACP `session/prompt` params from content blocks."
  @spec session_prompt_blocks_params(String.t(), [map()]) :: map()
  def session_prompt_blocks_params(session_id, blocks)
      when is_binary(session_id) and is_list(blocks) do
    %{
      "sessionId" => session_id,
      "prompt" => blocks
    }
  end

  @doc "Builds the ACP `session/prompt` params for a text prompt."
  @spec session_prompt_params(String.t(), String.t()) :: map()
  def session_prompt_params(session_id, text) when is_binary(session_id) and is_binary(text) do
    session_prompt_blocks_params(session_id, [text_block(text)])
  end

  @doc "Builds the ACP `session/cancel` params."
  @spec session_cancel_params(String.t()) :: map()
  def session_cancel_params(session_id) when is_binary(session_id) do
    %{"sessionId" => session_id}
  end

  @doc "Builds the ACP `session/set_config_option` params."
  @spec set_config_option_params(String.t(), String.t(), String.t()) :: map()
  def set_config_option_params(session_id, config_id, value)
      when is_binary(session_id) and is_binary(config_id) and is_binary(value) do
    %{"sessionId" => session_id, "configId" => config_id, "value" => value}
  end

  @doc "Builds a `session/request_permission` response selecting an `optionId`."
  @spec permission_outcome(String.t()) :: map()
  def permission_outcome(option_id) when is_binary(option_id) do
    %{"outcome" => %{"outcome" => "selected", "optionId" => option_id}}
  end

  @doc "Picks the matching `optionId` from `session/request_permission` options for a Minga approval decision."
  @spec pick_permission_option([map()], atom()) :: String.t() | nil
  def pick_permission_option(options, decision) when is_list(options) do
    preferred_kinds =
      case decision do
        :approve -> ["allow_once", "allow_always"]
        :approve_session -> ["allow_always", "allow_once"]
        :approve_turn -> ["allow_always", "allow_once"]
        :reject -> ["reject_once", "reject_always"]
      end

    Enum.find_value(preferred_kinds, fn kind ->
      case Enum.find(options, &(Map.get(&1, "kind") == kind)) do
        %{"optionId" => id} -> id
        _other -> nil
      end
    end) || fallback_option_id(options, decision)
  end

  @doc "Decodes one JSON line from `agy acp --stdio` stdout."
  @spec decode_line(String.t()) :: decoded_message()
  def decode_line(line) when is_binary(line) do
    trimmed = String.trim(line)

    if trimmed == "" do
      {:ignore, line}
    else
      case JSON.decode(trimmed) do
        {:ok, %{"id" => id, "result" => result}} when is_map(result) ->
          {:response, id, result}

        {:ok, %{"id" => id, "error" => error}} when is_map(error) ->
          {:error_response, id, error}

        {:ok, %{"id" => id, "method" => method} = msg} when is_binary(method) ->
          {:request, id, method, Map.get(msg, "params", %{})}

        {:ok, %{"method" => method} = msg} when is_binary(method) ->
          {:notification, method, Map.get(msg, "params", %{})}

        _other ->
          {:ignore, line}
      end
    end
  end

  @doc "Translates an ACP `session/update` payload into a normalized update event."
  @spec decode_session_update(map()) :: update_event()
  def decode_session_update(%{"update" => update}) when is_map(update) do
    case Map.get(update, "sessionUpdate") do
      "agent_message_chunk" ->
        decode_text_chunk(update, :text_delta)

      "agent_thought_chunk" ->
        decode_text_chunk(update, :thinking_delta)

      "tool_call" ->
        name = Map.get(update, "name") || Map.get(update, "title", "tool")
        raw_args = Map.get(update, "args") || Map.get(update, "rawInput") || %{}

        {:tool_start, Map.get(update, "toolCallId", ""), name,
         normalize_tool_args(name, raw_args)}

      "tool_call_update" ->
        decode_tool_call_update(update)

      "usage_update" ->
        {:context_usage, Map.get(update, "used", 0), Map.get(update, "size")}

      "available_commands_update" ->
        {:available_commands, Map.get(update, "availableCommands", [])}

      "session_info_update" ->
        {:session_info, update}

      _other ->
        :ignored
    end
  end

  def decode_session_update(_params), do: :ignored

  @doc "Normalizes provider-specific tool arguments into Minga's canonical argument shapes."
  @spec normalize_tool_args(String.t(), term()) :: map()
  def normalize_tool_args("edit_file", args) when is_map(args) do
    args
    |> maybe_put_canonical_path()
    |> maybe_put_canonical_edits()
  end

  def normalize_tool_args(_name, args) when is_map(args), do: args
  def normalize_tool_args(_name, _args), do: %{}

  @doc "Extracts text content from ACP tool output (`rawOutput` or `content` blocks)."
  @spec extract_tool_output(map()) :: String.t()
  def extract_tool_output(update) when is_map(update) do
    content_text =
      update
      |> Map.get("content", [])
      |> extract_content_blocks()

    if content_text != "" do
      content_text
    else
      format_raw_output(Map.get(update, "rawOutput"))
    end
  end

  @spec maybe_put_canonical_path(map()) :: map()
  defp maybe_put_canonical_path(%{"path" => path} = args) when is_binary(path), do: args

  defp maybe_put_canonical_path(args) do
    case Map.get(args, "Path") || Map.get(args, "TargetFile") do
      path when is_binary(path) -> Map.put(args, "path", path)
      _other -> args
    end
  end

  @spec maybe_put_canonical_edits(map()) :: map()
  defp maybe_put_canonical_edits(args) do
    case Map.get(args, "edits") || Map.get(args, "Edits") do
      edits when is_list(edits) ->
        Map.put(args, "edits", normalize_edit_entries(edits))

      _other ->
        case normalize_edit_entry(args) do
          {:ok, entry} -> Map.put(args, "edits", [entry])
          :error -> args
        end
    end
  end

  @spec normalize_edit_entries([term()]) :: [map()]
  defp normalize_edit_entries(edits) do
    Enum.flat_map(edits, fn
      entry when is_map(entry) ->
        case normalize_edit_entry(entry) do
          {:ok, normalized} -> [normalized]
          :error -> []
        end

      _other ->
        []
    end)
  end

  @spec normalize_edit_entry(map()) :: {:ok, map()} | :error
  defp normalize_edit_entry(map) do
    cond do
      Map.has_key?(map, "old_text") or Map.has_key?(map, "new_text") ->
        {:ok,
         %{
           "old_text" => text_or_empty(map, "old_text"),
           "new_text" => text_or_empty(map, "new_text")
         }}

      Map.has_key?(map, "Target") or Map.has_key?(map, "Replacement") ->
        {:ok,
         %{
           "old_text" => text_or_empty(map, "Target"),
           "new_text" => text_or_empty(map, "Replacement")
         }}

      Map.has_key?(map, "old_string") or Map.has_key?(map, "new_string") ->
        {:ok,
         %{
           "old_text" => text_or_empty(map, "old_string"),
           "new_text" => text_or_empty(map, "new_string")
         }}

      true ->
        :error
    end
  end

  @spec text_or_empty(map(), String.t()) :: String.t()
  defp text_or_empty(map, key) do
    case Map.get(map, key) do
      text when is_binary(text) -> text
      nil -> ""
      other -> inspect(other)
    end
  end

  @spec extract_content_blocks(term()) :: String.t()
  defp extract_content_blocks(blocks) when is_list(blocks) do
    blocks
    |> Enum.map(&extract_content_block/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
    |> String.trim()
  end

  defp extract_content_blocks(_other), do: ""

  @spec extract_content_block(term()) :: String.t()
  defp extract_content_block(%{
         "type" => "content",
         "content" => %{"type" => "text", "text" => text}
       })
       when is_binary(text),
       do: text

  defp extract_content_block(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp extract_content_block(%{"type" => "diff"} = block), do: format_diff_block(block)
  defp extract_content_block(_other), do: ""

  @spec format_diff_block(map()) :: String.t()
  defp format_diff_block(block) do
    old_text =
      case Map.get(block, "oldText") do
        text when is_binary(text) -> text
        _other -> ""
      end

    new_text =
      case Map.get(block, "newText") do
        text when is_binary(text) -> text
        _other -> ""
      end

    path =
      case Map.get(block, "path") do
        p when is_binary(p) and p != "" -> p
        _other -> nil
      end

    case bounded_diff_lines(old_text, new_text) do
      [] -> ""
      lines -> format_diff_with_header(path, lines)
    end
  end

  @spec format_diff_with_header(String.t() | nil, [String.t()]) :: String.t()
  defp format_diff_with_header(nil, lines), do: Enum.join(lines, "\n")
  defp format_diff_with_header(path, lines), do: Enum.join(["file: #{path}" | lines], "\n")

  @spec bounded_diff_lines(String.t(), String.t()) :: [String.t()]
  defp bounded_diff_lines(same, same), do: []

  defp bounded_diff_lines(old_text, new_text)
       when byte_size(old_text) + byte_size(new_text) > @max_diff_bytes do
    ["Diff is too large to preview."]
  end

  defp bounded_diff_lines("", new_text) do
    new_text
    |> split_diff_lines()
    |> Enum.map(&("+" <> &1))
    |> cap_diff_lines()
  end

  defp bounded_diff_lines(old_text, "") do
    old_text
    |> split_diff_lines()
    |> Enum.map(&("-" <> &1))
    |> cap_diff_lines()
  end

  defp bounded_diff_lines(old_text, new_text) do
    old_lines = split_diff_lines(old_text)
    new_lines = split_diff_lines(new_text)

    if length(old_lines) + length(new_lines) > @max_myers_lines do
      ["Diff is too large to preview."]
    else
      List.myers_difference(old_lines, new_lines)
      |> Enum.flat_map(fn
        {:eq, _lines} -> []
        {:del, lines} -> Enum.map(lines, &("-" <> &1))
        {:ins, lines} -> Enum.map(lines, &("+" <> &1))
      end)
      |> cap_diff_lines()
    end
  end

  @spec cap_diff_lines([String.t()]) :: [String.t()]
  defp cap_diff_lines(lines) do
    case Enum.split(lines, @max_diff_lines) do
      {shown, []} -> shown
      {shown, rest} -> shown ++ ["… #{length(rest)} more changed lines are not shown"]
    end
  end

  @spec split_diff_lines(String.t()) :: [String.t()]
  defp split_diff_lines(""), do: []

  defp split_diff_lines(text) do
    text
    |> String.replace_suffix("\r\n", "")
    |> String.replace_suffix("\n", "")
    |> String.split(~r/\r?\n/)
  end

  @spec format_raw_output(term()) :: String.t()
  defp format_raw_output(%{"output" => output}) when is_binary(output), do: output
  defp format_raw_output(output) when is_binary(output), do: output
  defp format_raw_output(nil), do: ""
  defp format_raw_output(map) when is_map(map) and map_size(map) == 0, do: ""
  defp format_raw_output([]), do: ""
  defp format_raw_output(other), do: inspect(other)

  @spec decode_text_chunk(map(), :text_delta | :thinking_delta) :: update_event()
  defp decode_text_chunk(%{"content" => %{"type" => "text", "text" => text}}, tag)
       when is_binary(text) and text != "" do
    {tag, text}
  end

  defp decode_text_chunk(_update, _tag), do: :ignored

  @spec decode_tool_call_update(map()) :: update_event()
  defp decode_tool_call_update(update) do
    id = Map.get(update, "toolCallId", "")
    name = Map.get(update, "name") || Map.get(update, "title", "tool")
    status = Map.get(update, "status")
    output = extract_tool_output(update)

    case status do
      "completed" -> {:tool_end, id, name, :complete, output, false}
      "failed" -> {:tool_end, id, name, :failed, output, true}
      _other -> {:tool_update, id, name, output}
    end
  end

  @spec fallback_option_id([map()], atom()) :: String.t() | nil
  defp fallback_option_id([], _decision), do: nil

  defp fallback_option_id(options, :reject) do
    options |> List.last() |> Map.get("optionId")
  end

  defp fallback_option_id([first | _rest], _decision), do: Map.get(first, "optionId")
end
