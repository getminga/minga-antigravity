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

  @type elicitation_field :: %{
          name: String.t(),
          header: String.t(),
          prompt: String.t(),
          multi_select: boolean(),
          options: [map()],
          value_by_label: %{String.t() => term()},
          value_type: String.t(),
          other_field: String.t() | nil
        }

  @type elicitation_meta :: %{
          tool_call_id: String.t() | nil,
          question_args: map(),
          fields: [elicitation_field()],
          mode: :structured | :legacy
        }

  @header_limit 64
  @choice_limit 256
  @prompt_limit 4_096
  @max_questions 4
  @max_options 8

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

  @doc "Encodes a JSON-RPC 2.0 error response for a server-initiated request."
  @spec encode_error_response(rpc_id(), integer(), String.t()) :: iodata()
  def encode_error_response(id, code, message) when is_integer(code) and is_binary(message) do
    payload = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => %{"code" => code, "message" => message}
    }

    [JSON.encode!(payload), "\n"]
  end

  @doc "Builds the ACP `initialize` params."
  @spec initialize_params(keyword()) :: map()
  def initialize_params(opts \\ []) do
    capabilities =
      if Keyword.get(opts, :elicitation?, false),
        do: %{"elicitation" => %{"form" => %{}}},
        else: %{}

    %{
      "protocolVersion" => 1,
      "clientCapabilities" => capabilities,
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

  @doc "Decodes an ACP `elicitation/create` form request into `MingaAgent.Question` arguments and mapping metadata."
  @spec decode_elicitation(map()) :: {:ok, elicitation_meta()} | {:error, String.t()}
  def decode_elicitation(params) when is_map(params) do
    mode = Map.get(params, "mode", "form")
    schema = Map.get(params, "requestedSchema")
    props = if is_map(schema), do: Map.get(schema, "properties"), else: nil

    cond do
      mode != "form" ->
        {:error, "Only form elicitation mode is supported"}

      not is_map(props) or map_size(props) == 0 ->
        {:error, "Elicitation requestedSchema must define non-empty properties"}

      true ->
        build_elicitation_meta(params, schema, props)
    end
  end

  def decode_elicitation(_params), do: {:error, "Elicitation params must be an object"}

  @doc "Encodes a Minga question outcome into an ACP `elicitation/create` result."
  @spec encode_elicitation_outcome(term(), elicitation_meta()) :: map()
  def encode_elicitation_outcome(:declined, _meta), do: %{"action" => "decline"}
  def encode_elicitation_outcome(:cancelled, _meta), do: %{"action" => "cancel"}

  def encode_elicitation_outcome({:answered, answer}, %{mode: :legacy, fields: [field]})
      when is_binary(answer) do
    content =
      case Map.fetch(field.value_by_label, answer) do
        {:ok, mapped} ->
          value = if field.multi_select, do: [mapped], else: mapped
          %{field.name => value}

        :error ->
          cond do
            is_binary(field.other_field) ->
              %{field.other_field => answer}

            field.multi_select ->
              %{field.name => [answer]}

            true ->
              %{field.name => coerce_scalar(answer, field.value_type)}
          end
      end

    %{"action" => "accept", "content" => content}
  end

  def encode_elicitation_outcome({:answered, answers}, %{mode: :structured, fields: fields})
      when is_list(answers) do
    content =
      fields
      |> Enum.zip(answers)
      |> Enum.reduce(%{}, &put_structured_answer/2)

    %{"action" => "accept", "content" => content}
  end

  def encode_elicitation_outcome(_other, _meta), do: %{"action" => "cancel"}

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

  @spec build_elicitation_meta(map(), map(), map()) ::
          {:ok, elicitation_meta()} | {:error, String.t()}
  defp build_elicitation_meta(params, schema, props) do
    message = Map.get(params, "message", "")
    required = schema |> Map.get("required", []) |> normalize_required(props)
    required_set = MapSet.new(required)

    ordered_keys =
      required ++ (props |> Map.keys() |> Enum.reject(&(&1 in required_set)) |> Enum.sort())

    tool_call_id =
      case Map.get(params, "toolCallId") do
        id when is_binary(id) and id != "" -> id
        _other -> nil
      end

    with {:ok, raw_fields} <- parse_elicitation_fields(ordered_keys, props, message),
         fields <- fold_other_fields(raw_fields, required_set),
         {:ok, mode, question_args} <- to_question_args(fields) do
      {:ok,
       %{
         tool_call_id: tool_call_id,
         question_args: question_args,
         fields: fields,
         mode: mode
       }}
    end
  end

  @spec normalize_required(term(), map()) :: [String.t()]
  defp normalize_required(list, props) when is_list(list) do
    list
    |> Enum.filter(&(is_binary(&1) and Map.has_key?(props, &1)))
    |> Enum.uniq()
  end

  defp normalize_required(_other, _props), do: []

  @spec parse_elicitation_fields([String.t()], map(), String.t()) ::
          {:ok, [elicitation_field()]} | {:error, String.t()}
  defp parse_elicitation_fields(keys, props, message) do
    Enum.reduce_while(keys, {:ok, []}, fn name, {:ok, acc} ->
      prop = Map.fetch!(props, name)

      case parse_elicitation_field(name, prop, message) do
        {:ok, field} -> {:cont, {:ok, [field | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, fields} -> {:ok, Enum.reverse(fields)}
      error -> error
    end
  end

  @spec parse_elicitation_field(String.t(), term(), String.t()) ::
          {:ok, elicitation_field()} | {:error, String.t()}
  defp parse_elicitation_field(name, prop, message) when is_map(prop) do
    header =
      single_line_text(
        first_present([Map.get(prop, "title"), humanize_name(name)]),
        @header_limit,
        "Question"
      )

    prompt =
      multiline_text(
        first_present([Map.get(prop, "description"), message, Map.get(prop, "title"), name]),
        @prompt_limit,
        header
      )

    default = Map.get(prop, "default")

    case classify_property(prop) do
      {:ok, multi_select, raw_options, value_type} ->
        if length(raw_options) > @max_options do
          {:error, "Elicitation property #{name} has more than #{@max_options} options"}
        else
          {options, value_by_label} = build_options(raw_options, multi_select, default)

          {:ok,
           %{
             name: name,
             header: header,
             prompt: prompt,
             multi_select: multi_select,
             options: options,
             value_by_label: value_by_label,
             value_type: value_type,
             other_field: nil
           }}
        end

      {:error, _reason} = error ->
        {:error, "Elicitation property #{name}: #{elem(error, 1)}"}
    end
  end

  defp parse_elicitation_field(name, _prop, _message),
    do: {:error, "Elicitation property #{name} must be an object"}

  @spec classify_property(map()) ::
          {:ok, boolean(), [{term(), String.t(), String.t()}], String.t()} | {:error, String.t()}
  defp classify_property(%{"oneOf" => entries} = prop) when is_list(entries) do
    with {:ok, options} <- parse_titled_options(entries) do
      {:ok, false, options, Map.get(prop, "type", "string")}
    end
  end

  defp classify_property(%{"enum" => values} = prop) when is_list(values) do
    with {:ok, options} <- parse_enum_options(values) do
      {:ok, false, options, Map.get(prop, "type", "string")}
    end
  end

  defp classify_property(%{"type" => "array", "items" => %{"anyOf" => entries}})
       when is_list(entries) do
    with {:ok, options} <- parse_titled_options(entries) do
      {:ok, true, options, "array"}
    end
  end

  defp classify_property(%{"type" => "array", "items" => %{"enum" => values}})
       when is_list(values) do
    with {:ok, options} <- parse_enum_options(values) do
      {:ok, true, options, "array"}
    end
  end

  defp classify_property(%{"type" => "boolean"}) do
    {:ok, false, [{true, "Yes", ""}, {false, "No", ""}], "boolean"}
  end

  defp classify_property(%{"type" => type}) when type in ["string", "number", "integer"] do
    {:ok, false, [], type}
  end

  defp classify_property(_prop), do: {:error, "unsupported schema type"}

  @spec parse_enum_options([term()]) ::
          {:ok, [{term(), String.t(), String.t()}]} | {:error, String.t()}
  defp parse_enum_options(values) do
    Enum.reduce_while(values, {:ok, []}, fn val, {:ok, acc} ->
      if is_binary(val) or is_number(val) or is_boolean(val) or is_nil(val) do
        {:cont, {:ok, [{val, to_string_safe(val), ""} | acc]}}
      else
        {:halt, {:error, "non-scalar enum option"}}
      end
    end)
    |> case do
      {:ok, options} -> {:ok, Enum.reverse(options)}
      error -> error
    end
  end

  @spec parse_titled_options([term()]) ::
          {:ok, [{term(), String.t(), String.t()}]} | {:error, String.t()}
  defp parse_titled_options(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn
      %{"const" => val, "title" => title} = entry, {:ok, acc} when is_binary(title) ->
        desc = Map.get(entry, "description", "")
        {:cont, {:ok, [{val, title, if(is_binary(desc), do: desc, else: "")} | acc]}}

      _other, _acc ->
        {:halt, {:error, "invalid option entry"}}
    end)
    |> case do
      {:ok, options} -> {:ok, Enum.reverse(options)}
      error -> error
    end
  end

  @spec build_options([{term(), String.t(), String.t()}], boolean(), term()) ::
          {[map()], %{String.t() => term()}}
  defp build_options(raw_options, multi_select, default) do
    {options, value_by_label, _used, _seen_rec?} =
      Enum.reduce(raw_options, {[], %{}, MapSet.new(), false}, fn {val, raw_title, raw_desc},
                                                                  {opts, map, used, seen_rec?} ->
        {clean_title, prefixed_rec?} = strip_recommended_prefix(raw_title)
        wants_rec? = prefixed_rec? or (not is_nil(default) and val == default)
        recommended? = wants_rec? and (multi_select or not seen_rec?)

        label =
          clean_title
          |> single_line_text(@choice_limit, scalar_fallback(val))
          |> unique_label(used)

        option = %{
          "label" => label,
          "description" => sanitize_description(raw_desc),
          "recommended" => recommended?
        }

        {[option | opts], Map.put(map, label, val), MapSet.put(used, label),
         seen_rec? or recommended?}
      end)

    {Enum.reverse(options), value_by_label}
  end

  @spec strip_recommended_prefix(String.t()) :: {String.t(), boolean()}
  defp strip_recommended_prefix(title) do
    trimmed = String.trim(title)

    case Regex.run(~r/^\(Recommended\)\s*(.+)$/is, trimmed) do
      [_full, rest] -> {rest, true}
      nil -> {title, false}
    end
  end

  @spec unique_label(String.t(), MapSet.t(String.t())) :: String.t()
  defp unique_label(label, used) do
    if MapSet.member?(used, label), do: unique_label_suffix(label, used, 2), else: label
  end

  @spec unique_label_suffix(String.t(), MapSet.t(String.t()), pos_integer()) :: String.t()
  defp unique_label_suffix(label, used, n) do
    suffix = " (#{n})"
    candidate = truncate_utf8_bytes(label, @choice_limit - byte_size(suffix)) <> suffix

    if MapSet.member?(used, candidate),
      do: unique_label_suffix(label, used, n + 1),
      else: candidate
  end

  @spec fold_other_fields([elicitation_field()], MapSet.t(String.t())) :: [elicitation_field()]
  defp fold_other_fields(fields, required_set) do
    choice_names = for field <- fields, field.options != [], do: field.name

    {fields, consumed} =
      Enum.reduce(fields, {fields, MapSet.new()}, fn candidate, {acc, used} ->
        if companion_other?(candidate, required_set) do
          target_name = companion_target(candidate.name, choice_names)

          if target_name && not has_other_field?(acc, target_name) do
            updated =
              Enum.map(acc, fn field ->
                if field.name == target_name,
                  do: %{field | other_field: candidate.name},
                  else: field
              end)

            {updated, MapSet.put(used, candidate.name)}
          else
            {acc, used}
          end
        else
          {acc, used}
        end
      end)

    Enum.reject(fields, &MapSet.member?(consumed, &1.name))
  end

  @spec companion_other?(elicitation_field(), MapSet.t(String.t())) :: boolean()
  defp companion_other?(field, required_set) do
    field.options == [] and field.value_type == "string" and
      not MapSet.member?(required_set, field.name)
  end

  @spec companion_target(String.t(), [String.t()]) :: String.t() | nil
  defp companion_target("other", [single]), do: single

  defp companion_target(name, choice_names) do
    if String.ends_with?(name, "_other") do
      base = String.replace_suffix(name, "_other", "")
      if base in choice_names, do: base
    end
  end

  @spec has_other_field?([elicitation_field()], String.t()) :: boolean()
  defp has_other_field?(fields, name) do
    Enum.any?(fields, &(&1.name == name and not is_nil(&1.other_field)))
  end

  @spec to_question_args([elicitation_field()]) ::
          {:ok, :legacy | :structured, map()} | {:error, String.t()}
  defp to_question_args([]), do: {:error, "Elicitation produced no questions"}

  defp to_question_args(fields) when length(fields) > @max_questions do
    {:error, "Elicitation has more than #{@max_questions} questions"}
  end

  defp to_question_args([%{options: options} = field]) when length(options) <= 1 do
    {:ok, :legacy,
     %{
       "prompt" => field.prompt,
       "choices" => Enum.map(options, &Map.fetch!(&1, "label"))
     }}
  end

  defp to_question_args(fields) do
    if Enum.all?(fields, &(length(&1.options) in 2..@max_options)) do
      steps =
        Enum.map(fields, fn field ->
          %{
            "header" => field.header,
            "prompt" => field.prompt,
            "multi_select" => field.multi_select,
            "options" => field.options
          }
        end)

      {:ok, :structured, %{"questions" => steps}}
    else
      {:error, "Unsupported multi-field elicitation containing free-text property"}
    end
  end

  @spec put_structured_answer({elicitation_field(), map()}, map()) :: map()
  defp put_structured_answer({_field, %{status: :not_answered}}, content), do: content

  defp put_structured_answer(
         {%{multi_select: true} = field, %{choices: choices, text: text}},
         content
       ) do
    values = Enum.map(choices, &Map.get(field.value_by_label, &1, &1))

    cond do
      text != "" and is_binary(field.other_field) ->
        content = if values != [], do: Map.put(content, field.name, values), else: content
        Map.put(content, field.other_field, text)

      text != "" ->
        Map.put(content, field.name, values ++ [text])

      true ->
        Map.put(content, field.name, values)
    end
  end

  defp put_structured_answer({field, %{choices: [label], text: ""}}, content) do
    Map.put(content, field.name, Map.get(field.value_by_label, label, label))
  end

  defp put_structured_answer({field, %{choices: [], text: text}}, content) when text != "" do
    if is_binary(field.other_field) do
      Map.put(content, field.other_field, text)
    else
      Map.put(content, field.name, coerce_scalar(text, field.value_type))
    end
  end

  defp put_structured_answer({_field, _answer}, content), do: content

  @spec coerce_scalar(String.t(), String.t()) :: String.t() | integer() | float() | boolean()
  defp coerce_scalar(text, "integer") do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> n
      _other -> text
    end
  end

  defp coerce_scalar(text, "number") do
    case Float.parse(String.trim(text)) do
      {n, ""} -> n
      _other -> text
    end
  end

  defp coerce_scalar(text, "boolean") do
    case text |> String.trim() |> String.downcase() do
      "true" -> true
      "yes" -> true
      "false" -> false
      "no" -> false
      _other -> text
    end
  end

  defp coerce_scalar(text, _type), do: text

  @spec first_present([term()]) :: String.t()
  defp first_present(candidates) do
    Enum.find_value(candidates, "", fn
      text when is_binary(text) -> if String.trim(text) != "", do: text
      _other -> nil
    end)
  end

  @spec humanize_name(String.t()) :: String.t()
  defp humanize_name(name) do
    name
    |> String.replace(~r/[_-]+/, " ")
    |> String.trim()
    |> case do
      "" -> "Question"
      text -> text
    end
  end

  @spec sanitize_description(String.t()) :: String.t()
  defp sanitize_description(text) when is_binary(text) do
    cleaned = text |> strip_control_chars() |> String.trim() |> truncate_utf8_bytes(@prompt_limit)
    if cleaned == "", do: "", else: cleaned
  end

  defp sanitize_description(_other), do: ""

  @spec single_line_text(term(), pos_integer(), String.t()) :: String.t()
  defp single_line_text(text, limit, fallback) do
    cleaned = clean_single_line(text, limit)
    if cleaned == "", do: clean_single_line_or_option(fallback, limit), else: cleaned
  end

  @spec clean_single_line(term(), pos_integer()) :: String.t()
  defp clean_single_line(text, limit) do
    text
    |> to_string_safe()
    |> String.replace(~r/[\t\r\n\p{Zl}\p{Zp}]+/u, " ")
    |> strip_control_chars()
    |> String.trim()
    |> truncate_utf8_bytes(limit)
  end

  @spec clean_single_line_or_option(String.t(), pos_integer()) :: String.t()
  defp clean_single_line_or_option(fallback, limit) do
    cleaned = clean_single_line(fallback, limit)
    if cleaned == "", do: "Option", else: cleaned
  end

  @spec scalar_fallback(term()) :: String.t()
  defp scalar_fallback(val) when is_binary(val) or is_number(val) or is_boolean(val),
    do: to_string(val)

  defp scalar_fallback(_other), do: "Option"

  @spec multiline_text(term(), pos_integer(), String.t()) :: String.t()
  defp multiline_text(text, limit, fallback) do
    cleaned =
      text
      |> to_string_safe()
      |> strip_control_chars()
      |> String.trim()
      |> truncate_utf8_bytes(limit)

    if cleaned == "", do: fallback, else: cleaned
  end

  @spec to_string_safe(term()) :: String.t()
  defp to_string_safe(text) when is_binary(text), do: text
  defp to_string_safe(nil), do: ""
  defp to_string_safe(other), do: to_string(other)

  @spec strip_control_chars(String.t()) :: String.t()
  defp strip_control_chars(text) do
    String.replace(text, ~r/[\x{0}-\x{8}\x{B}-\x{1F}\x{7F}-\x{9F}]/u, "")
  end

  @spec truncate_utf8_bytes(String.t(), pos_integer()) :: String.t()
  defp truncate_utf8_bytes(text, limit) when byte_size(text) <= limit, do: text

  defp truncate_utf8_bytes(text, limit) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({"", 0}, fn grapheme, {acc, size} ->
      next_size = size + byte_size(grapheme)

      if next_size <= limit do
        {:cont, {acc <> grapheme, next_size}}
      else
        {:halt, {acc, size}}
      end
    end)
    |> elem(0)
    |> String.trim_trailing()
  end
end
