defmodule MingaAntigravity.Protocol do
  @moduledoc """
  JSON-RPC 2.0 and Agent Client Protocol (ACP) message encoder/decoder for `agy acp --stdio`.
  """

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
        {:tool_start, Map.get(update, "toolCallId", ""),
         Map.get(update, "name") || Map.get(update, "title", "tool"),
         Map.get(update, "args") || Map.get(update, "rawInput") || %{}}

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

  @doc "Extracts text content from ACP tool output (`rawOutput` or `content` blocks)."
  @spec extract_tool_output(map()) :: String.t()
  def extract_tool_output(update) when is_map(update) do
    content_text =
      update
      |> Map.get("content", [])
      |> Enum.map_join("\n", fn
        %{"type" => "content", "content" => %{"type" => "text", "text" => text}} -> text
        %{"type" => "text", "text" => text} -> text
        _other -> ""
      end)
      |> String.trim()

    if content_text != "" do
      content_text
    else
      case Map.get(update, "rawOutput") do
        %{"output" => output} when is_binary(output) -> output
        output when is_binary(output) -> output
        nil -> ""
        other -> inspect(other)
      end
    end
  end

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
