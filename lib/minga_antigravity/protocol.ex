defmodule MingaAntigravity.Protocol do
  @moduledoc """
  JSON-RPC 2.0 and Agent Client Protocol (ACP) message encoder/decoder for `agy acp --stdio`.
  """

  @max_diff_bytes 65_536
  @max_diff_lines 40
  @max_myers_lines 2_000
  @max_diff_blocks 64
  @max_diff_path_bytes 256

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
    blocks = Map.get(update, "content", [])
    text_content = extract_text_blocks(blocks)
    diff_content = extract_diff_blocks(blocks)
    raw_text = format_raw_output(Map.get(update, "rawOutput"))

    primary_text = if text_content != "", do: text_content, else: raw_text
    combine_tool_output(primary_text, diff_content)
  end

  @spec combine_tool_output(String.t(), String.t()) :: String.t()
  defp combine_tool_output("", diff_content), do: diff_content
  defp combine_tool_output(primary_text, ""), do: primary_text
  defp combine_tool_output(same, same), do: same
  defp combine_tool_output(primary_text, diff_content), do: primary_text <> "\n\n" <> diff_content

  @spec maybe_put_canonical_path(map()) :: map()
  defp maybe_put_canonical_path(%{"path" => path} = args) when is_binary(path) and path != "",
    do: args

  defp maybe_put_canonical_path(args) do
    case Map.get(args, "Path") || Map.get(args, "TargetFile") do
      path when is_binary(path) and path != "" -> Map.put(args, "path", path)
      _other -> args
    end
  end

  @spec maybe_put_canonical_edits(map()) :: map()
  defp maybe_put_canonical_edits(%{"edits" => edits} = args) when is_list(edits) do
    Map.put(args, "edits", normalize_existing_edits(edits))
  end

  defp maybe_put_canonical_edits(%{"Edits" => edits} = args) when is_list(edits) do
    case normalize_edit_entries(edits) do
      [] -> args
      normalized -> Map.put(args, "edits", normalized)
    end
  end

  defp maybe_put_canonical_edits(args) do
    case normalize_single_edit(args) do
      {:ok, entry} -> Map.put(args, "edits", [entry])
      :error -> args
    end
  end

  @spec normalize_existing_edits([term()]) :: [term()]
  defp normalize_existing_edits(edits) do
    Enum.map(edits, fn
      entry when is_map(entry) ->
        case normalize_edit_entry(entry) do
          {:ok, normalized} -> normalized
          :error -> entry
        end

      other ->
        other
    end)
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
  defp normalize_edit_entry(%{"old_text" => old_text, "new_text" => new_text} = entry)
       when is_binary(old_text) and is_binary(new_text) do
    {:ok, entry}
  end

  defp normalize_edit_entry(%{"Target" => old_text, "Replacement" => new_text} = entry)
       when is_binary(old_text) and is_binary(new_text) do
    {:ok, entry |> Map.put("old_text", old_text) |> Map.put("new_text", new_text)}
  end

  defp normalize_edit_entry(%{"old_string" => old_text, "new_string" => new_text} = entry)
       when is_binary(old_text) and is_binary(new_text) do
    {:ok, entry |> Map.put("old_text", old_text) |> Map.put("new_text", new_text)}
  end

  defp normalize_edit_entry(_entry), do: :error

  @spec normalize_single_edit(map()) :: {:ok, map()} | :error
  defp normalize_single_edit(%{"old_text" => old_text, "new_text" => new_text})
       when is_binary(old_text) and is_binary(new_text) do
    {:ok, %{"old_text" => old_text, "new_text" => new_text}}
  end

  defp normalize_single_edit(%{"Target" => old_text, "Replacement" => new_text})
       when is_binary(old_text) and is_binary(new_text) do
    {:ok, %{"old_text" => old_text, "new_text" => new_text}}
  end

  defp normalize_single_edit(%{"old_string" => old_text, "new_string" => new_text})
       when is_binary(old_text) and is_binary(new_text) do
    {:ok, %{"old_text" => old_text, "new_text" => new_text}}
  end

  defp normalize_single_edit(_args), do: :error

  @spec extract_text_blocks(term()) :: String.t()
  defp extract_text_blocks(blocks) when is_list(blocks) do
    blocks
    |> Enum.map(&extract_text_block/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
    |> String.trim()
  end

  defp extract_text_blocks(_other), do: ""

  @spec extract_text_block(term()) :: String.t()
  defp extract_text_block(%{
         "type" => "content",
         "content" => %{"type" => "text", "text" => text}
       })
       when is_binary(text),
       do: text

  defp extract_text_block(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp extract_text_block(_other), do: ""

  @typep diff_budget :: %{
           remaining_blocks: non_neg_integer(),
           remaining_bytes: non_neg_integer(),
           remaining_myers_lines: non_neg_integer(),
           remaining_output_lines: non_neg_integer()
         }

  @spec extract_diff_blocks(term()) :: String.t()
  defp extract_diff_blocks(blocks) when is_list(blocks) do
    initial_budget = %{
      remaining_blocks: @max_diff_blocks,
      remaining_bytes: @max_diff_bytes,
      remaining_myers_lines: @max_myers_lines,
      remaining_output_lines: @max_diff_lines
    }

    blocks
    |> Enum.reduce_while({initial_budget, []}, fn
      %{"type" => "diff"} = block, {budget, acc} ->
        reduce_diff_block(block, budget, acc)

      _other, state ->
        {:cont, state}
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp extract_diff_blocks(_other), do: ""

  @spec reduce_diff_block(map(), diff_budget(), [String.t()]) ::
          {:cont, {diff_budget(), [String.t()]}} | {:halt, {diff_budget(), [String.t()]}}
  defp reduce_diff_block(_block, %{remaining_blocks: 0} = budget, acc) do
    {:halt, {budget, [over_budget_note(nil, acc) | acc]}}
  end

  defp reduce_diff_block(block, budget, acc) do
    next_budget = %{budget | remaining_blocks: budget.remaining_blocks - 1}

    case parse_diff_block(block) do
      :ignore ->
        {:cont, {next_budget, acc}}

      {:ok, path, old_text, new_text} ->
        format_diff_within_budget(path, old_text, new_text, next_budget, acc)
    end
  end

  @spec parse_diff_block(map()) :: {:ok, String.t() | nil, String.t(), String.t()} | :ignore
  defp parse_diff_block(%{"newText" => new_text} = block) when is_binary(new_text) do
    old_text =
      case Map.get(block, "oldText") do
        nil -> {:ok, ""}
        text when is_binary(text) -> {:ok, text}
        _invalid -> :ignore
      end

    with {:ok, old} <- old_text,
         true <- old != new_text do
      path =
        case Map.get(block, "path") do
          p when is_binary(p) and p != "" -> bound_diff_path(p)
          _other -> nil
        end

      {:ok, path, old, new_text}
    else
      _other -> :ignore
    end
  end

  defp parse_diff_block(_block), do: :ignore

  @spec format_diff_within_budget(
          String.t() | nil,
          String.t(),
          String.t(),
          diff_budget(),
          [String.t()]
        ) :: {:cont, {diff_budget(), [String.t()]}} | {:halt, {diff_budget(), [String.t()]}}
  defp format_diff_within_budget(path, old_text, new_text, budget, acc) do
    header_bytes = if is_binary(path), do: byte_size(path) + 6, else: 0
    block_bytes = byte_size(old_text) + byte_size(new_text) + header_bytes

    cond do
      budget.remaining_output_lines == 0 ->
        {:halt, {budget, ["… remaining diff blocks are not shown" | acc]}}

      block_bytes > budget.remaining_bytes ->
        {:halt, {budget, [over_budget_note(path, acc) | acc]}}

      true ->
        case compute_diff_lines(old_text, new_text, budget.remaining_myers_lines) do
          :over_budget ->
            {:halt, {budget, [over_budget_note(path, acc) | acc]}}

          {:ok, changed_lines, myers_used} ->
            {shown, rest} = Enum.split(changed_lines, budget.remaining_output_lines)

            lines =
              case rest do
                [] -> shown
                _more -> shown ++ ["… #{length(rest)} more changed lines are not shown"]
              end

            formatted = format_diff_with_header(path, lines)

            next_budget = %{
              budget
              | remaining_bytes: budget.remaining_bytes - block_bytes,
                remaining_myers_lines: budget.remaining_myers_lines - myers_used,
                remaining_output_lines: budget.remaining_output_lines - length(shown)
            }

            if rest == [] do
              {:cont, {next_budget, [formatted | acc]}}
            else
              {:halt, {next_budget, [formatted | acc]}}
            end
        end
    end
  end

  @spec over_budget_note(String.t() | nil, [String.t()]) :: String.t()
  defp over_budget_note(path, []),
    do: format_diff_with_header(path, ["Diff is too large to preview."])

  defp over_budget_note(_path, _acc),
    do: "… remaining diff blocks are too large to preview."

  @spec format_diff_with_header(String.t() | nil, [String.t()]) :: String.t()
  defp format_diff_with_header(nil, lines), do: Enum.join(lines, "\n")
  defp format_diff_with_header(path, lines), do: Enum.join(["file: #{path}" | lines], "\n")

  @spec bound_diff_path(String.t()) :: String.t()
  defp bound_diff_path(path) when byte_size(path) <= @max_diff_path_bytes, do: path

  defp bound_diff_path(path) do
    limit = @max_diff_path_bytes - 3
    valid_utf8_prefix(binary_part(path, 0, limit)) <> "..."
  end

  @spec valid_utf8_prefix(binary()) :: String.t()
  defp valid_utf8_prefix(bytes) do
    case :unicode.characters_to_binary(bytes) do
      valid when is_binary(valid) -> valid
      {_status, valid, _rest} -> valid
    end
  end

  @spec compute_diff_lines(String.t(), String.t(), non_neg_integer()) ::
          {:ok, [String.t()], non_neg_integer()} | :over_budget
  defp compute_diff_lines("", new_text, _remaining_myers) do
    {:ok, new_text |> split_diff_lines() |> Enum.map(&("+" <> &1)), 0}
  end

  defp compute_diff_lines(old_text, "", _remaining_myers) do
    {:ok, old_text |> split_diff_lines() |> Enum.map(&("-" <> &1)), 0}
  end

  defp compute_diff_lines(old_text, new_text, remaining_myers) do
    old_lines = split_diff_lines(old_text)
    new_lines = split_diff_lines(new_text)
    myers_cost = length(old_lines) + length(new_lines)

    if myers_cost > remaining_myers do
      :over_budget
    else
      lines =
        List.myers_difference(old_lines, new_lines)
        |> Enum.flat_map(fn
          {:eq, _lines} -> []
          {:del, del_lines} -> Enum.map(del_lines, &("-" <> &1))
          {:ins, ins_lines} -> Enum.map(ins_lines, &("+" <> &1))
        end)

      case lines do
        [] -> {:ok, [terminator_change_note(old_text, new_text)], myers_cost}
        changed -> {:ok, changed, myers_cost}
      end
    end
  end

  @spec terminator_change_note(String.t(), String.t()) :: String.t()
  defp terminator_change_note(old_text, new_text) do
    old_nl? = String.ends_with?(old_text, "\n")
    new_nl? = String.ends_with?(new_text, "\n")

    cond do
      new_nl? and not old_nl? -> "Final newline added"
      old_nl? and not new_nl? -> "Final newline removed"
      true -> "Line endings changed"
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
  defp format_raw_output(%{"error" => error}) when is_binary(error), do: error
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
