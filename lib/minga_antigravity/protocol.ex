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

  @typep value_schema :: %{type: String.t() | nil, constraints: map()}
  @typep raw_option :: {term(), String.t(), String.t()}

  @type elicitation_field :: %{
          name: String.t(),
          header: String.t(),
          prompt: String.t(),
          required?: boolean(),
          options: [map()],
          value_by_label: %{String.t() => term()},
          schema: value_schema(),
          items: value_schema() | nil,
          other_field: {String.t(), value_schema()} | nil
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
  @schema_annotations ~w(title description default examples deprecated readOnly writeOnly $comment)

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

  @doc "Encodes and validates a Minga question outcome against the requested ACP form."
  @spec encode_elicitation_outcome(term(), elicitation_meta()) ::
          {:ok, map()} | {:error, String.t()}
  def encode_elicitation_outcome(:declined, _meta), do: {:ok, %{"action" => "decline"}}
  def encode_elicitation_outcome(:cancelled, _meta), do: {:ok, %{"action" => "cancel"}}

  def encode_elicitation_outcome({:answered, answer}, %{mode: :legacy, fields: [field]})
      when is_binary(answer) do
    content =
      case Map.fetch(field.value_by_label, answer) do
        {:ok, value} -> %{field.name => if(field.items, do: [value], else: value)}
        :error -> put_text_answer(field, answer, %{})
      end

    accept_content(content, [field])
  end

  def encode_elicitation_outcome({:answered, answers}, %{mode: :structured, fields: fields})
      when is_list(answers) and length(answers) == length(fields) do
    with {:ok, content} <- assemble_structured_content(fields, answers, %{}) do
      accept_content(content, fields)
    end
  end

  def encode_elicitation_outcome(_outcome, _meta),
    do: {:error, "Invalid Minga elicitation outcome"}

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

    with {:ok, required} <- validate_form_schema(schema, props),
         {:ok, raw_fields} <- parse_elicitation_fields(props, required, message),
         fields <- fold_other_fields(raw_fields),
         {:ok, mode, question_args} <- to_question_args(fields) do
      tool_call_id =
        case Map.get(params, "toolCallId") do
          id when is_binary(id) and id != "" -> id
          _other -> nil
        end

      {:ok,
       %{
         tool_call_id: tool_call_id,
         question_args: question_args,
         fields: fields,
         mode: mode
       }}
    end
  end

  @spec validate_form_schema(map(), map()) :: {:ok, [String.t()]} | {:error, String.t()}
  defp validate_form_schema(schema, props) do
    required = Map.get(schema, "required", [])

    with :ok <- allow_schema_keys(schema, ~w(type properties required additionalProperties)) do
      cond do
        Map.get(schema, "type", "object") != "object" ->
          {:error, "Elicitation requestedSchema type must be object"}

        not is_boolean(Map.get(schema, "additionalProperties", true)) ->
          {:error, "Elicitation additionalProperties must be a boolean"}

        map_size(props) > 2 * @max_questions ->
          {:error, "Elicitation has too many properties"}

        not is_list(required) or
          not Enum.all?(required, &(is_binary(&1) and Map.has_key?(props, &1))) or
            Enum.uniq(required) != required ->
          {:error, "Elicitation required must list distinct defined property names"}

        true ->
          {:ok, required}
      end
    end
  end

  @spec parse_elicitation_fields(map(), [String.t()], String.t()) ::
          {:ok, [elicitation_field()]} | {:error, String.t()}
  defp parse_elicitation_fields(props, required, message) do
    optional = props |> Map.keys() |> Enum.reject(&(&1 in required)) |> Enum.sort()

    Enum.reduce_while(required ++ optional, {:ok, []}, fn name, {:ok, acc} ->
      prop = Map.fetch!(props, name)

      case parse_elicitation_field(name, prop, message, name in required) do
        {:ok, field} -> {:cont, {:ok, [field | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, fields} -> {:ok, Enum.reverse(fields)}
      error -> error
    end
  end

  @spec parse_elicitation_field(term(), term(), String.t(), boolean()) ::
          {:ok, elicitation_field()} | {:error, String.t()}
  defp parse_elicitation_field(name, prop, message, required?)
       when is_binary(name) and is_map(prop) do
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

    case parse_property(prop) do
      {:ok, schema, items, raw_options} ->
        {options, value_by_label} =
          build_options(raw_options, not is_nil(items), Map.get(prop, "default"))

        {:ok,
         %{
           name: name,
           header: header,
           prompt: prompt,
           required?: required?,
           options: options,
           value_by_label: value_by_label,
           schema: schema,
           items: items,
           other_field: nil
         }}

      {:error, reason} ->
        {:error, "Elicitation property #{name}: #{reason}"}
    end
  end

  defp parse_elicitation_field(name, _prop, _message, _required?) when is_binary(name),
    do: {:error, "Elicitation property #{name} must be an object"}

  defp parse_elicitation_field(_name, _prop, _message, _required?),
    do: {:error, "Elicitation property names must be strings"}

  @spec parse_property(map()) ::
          {:ok, value_schema(), value_schema() | nil, [raw_option()]} | {:error, String.t()}
  defp parse_property(%{"type" => "array"} = prop) do
    with {:ok, schema} <- parse_value_schema(prop, "array", ["items"]),
         {:ok, items, [_ | _] = options} <- parse_scalar_schema(Map.get(prop, "items"), "anyOf") do
      {:ok, schema, items, options}
    else
      {:ok, _items, []} -> {:error, "array items must define enum or anyOf options"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp parse_property(prop) do
    with {:ok, schema, options} <- parse_scalar_schema(prop, "oneOf") do
      options =
        if schema.type == "boolean" and options == [], do: boolean_options(), else: options

      {:ok, schema, nil, options}
    end
  end

  @spec parse_scalar_schema(term(), String.t()) ::
          {:ok, value_schema(), [raw_option()]} | {:error, String.t()}
  defp parse_scalar_schema(prop, titled_key) when is_map(prop) do
    type = Map.get(prop, "type")
    choice? = Map.has_key?(prop, "enum") or Map.has_key?(prop, titled_key)

    cond do
      type in ["string", "number", "integer", "boolean"] or
          (choice? and (type == "null" or not Map.has_key?(prop, "type"))) ->
        with {:ok, schema} <- parse_value_schema(prop, type, ["enum", titled_key]),
             {:ok, options} <- parse_choices(prop, titled_key, type) do
          {:ok, schema, options}
        end

      not Map.has_key?(prop, "type") ->
        with :ok <- allow_schema_keys(prop, []) do
          {:error, "missing scalar schema type or options"}
        end

      true ->
        {:error, "unsupported schema type #{inspect(type)}"}
    end
  end

  defp parse_scalar_schema(_prop, _titled_key), do: {:error, "array items must be an object"}

  @spec parse_value_schema(map(), String.t() | nil, [String.t()]) ::
          {:ok, value_schema()} | {:error, String.t()}
  defp parse_value_schema(prop, type, shape_keys) do
    constraint_keys =
      case type do
        "string" -> ~w(minLength maxLength)
        type when type in ["number", "integer"] -> ~w(minimum maximum)
        "array" -> ~w(minItems maxItems uniqueItems)
        _other -> []
      end

    with :ok <- allow_schema_keys(prop, ["type"] ++ shape_keys ++ constraint_keys),
         constraints <- Map.take(prop, constraint_keys),
         :ok <- validate_constraints(constraints) do
      {:ok, %{type: type, constraints: constraints}}
    end
  end

  @spec allow_schema_keys(map(), [String.t()]) :: :ok | {:error, String.t()}
  defp allow_schema_keys(schema, keys) do
    unsupported =
      Enum.find(schema, fn {key, _value} -> key not in keys and key not in @schema_annotations end)

    case unsupported do
      nil -> :ok
      {key, _value} -> {:error, "unsupported schema keyword #{inspect(key)}"}
    end
  end

  @spec validate_constraints(map()) :: :ok | {:error, String.t()}
  defp validate_constraints(constraints) do
    invalid =
      Enum.find(constraints, fn
        {"uniqueItems", value} -> not is_boolean(value)
        {key, value} when key in ["minimum", "maximum"] -> not is_number(value)
        {_key, value} -> not is_integer(value) or value < 0
      end)

    cond do
      invalid ->
        {key, _value} = invalid
        {:error, "invalid #{key} constraint"}

      reversed_bounds?(constraints, "minLength", "maxLength") ->
        {:error, "minLength cannot exceed maxLength"}

      reversed_bounds?(constraints, "minimum", "maximum") ->
        {:error, "minimum cannot exceed maximum"}

      reversed_bounds?(constraints, "minItems", "maxItems") ->
        {:error, "minItems cannot exceed maxItems"}

      true ->
        :ok
    end
  end

  @spec reversed_bounds?(map(), String.t(), String.t()) :: boolean()
  defp reversed_bounds?(constraints, min_key, max_key) do
    case constraints do
      %{^min_key => min, ^max_key => max} -> min > max
      _other -> false
    end
  end

  @spec parse_choices(map(), String.t(), String.t() | nil) ::
          {:ok, [raw_option()]} | {:error, String.t()}
  defp parse_choices(prop, titled_key, type) do
    case {Map.fetch(prop, "enum"), Map.fetch(prop, titled_key)} do
      {{:ok, _values}, {:ok, _entries}} ->
        {:error, "enum and #{titled_key} cannot be combined"}

      {{:ok, values}, :error} ->
        parse_options(values, "enum", type)

      {:error, {:ok, entries}} ->
        parse_options(entries, titled_key, type)

      {:error, :error} ->
        {:ok, []}
    end
  end

  @spec parse_options(term(), String.t(), String.t() | nil) ::
          {:ok, [raw_option()]} | {:error, String.t()}
  defp parse_options(entries, key, type) when is_list(entries) and entries != [] do
    if length(entries) > @max_options do
      {:error, "#{key} has more than #{@max_options} options"}
    else
      Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
        with {:ok, {value, _title, _description} = option} <- parse_option(entry, key),
             :ok <- validate_option_type(value, type),
             :ok <- validate_option_uniqueness(acc, value, key) do
          {:cont, {:ok, [option | acc]}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, options} -> {:ok, Enum.reverse(options)}
        error -> error
      end
    end
  end

  defp parse_options(_entries, key, _type), do: {:error, "#{key} must be a non-empty list"}

  @spec parse_option(term(), String.t()) :: {:ok, raw_option()} | {:error, String.t()}
  defp parse_option(value, "enum") do
    if value_of_type?(value, nil),
      do: {:ok, {value, to_string_safe(value), ""}},
      else: {:error, "non-scalar enum option"}
  end

  defp parse_option(%{"const" => value, "title" => title} = entry, key) when is_binary(title) do
    with :ok <- allow_schema_keys(entry, ["const"]) do
      description = Map.get(entry, "description", "")
      {:ok, {value, title, if(is_binary(description), do: description, else: "")}}
    else
      {:error, reason} -> {:error, "#{key} option: #{reason}"}
    end
  end

  defp parse_option(_entry, key), do: {:error, "invalid #{key} option entry"}

  @spec validate_option_type(term(), String.t() | nil) :: :ok | {:error, String.t()}
  defp validate_option_type(value, type) do
    cond do
      not value_of_type?(value, nil) -> {:error, "non-scalar option const"}
      value_of_type?(value, type) -> :ok
      true -> {:error, "option does not match schema type #{type}"}
    end
  end

  @spec validate_option_uniqueness([raw_option()], term(), String.t()) ::
          :ok | {:error, String.t()}
  defp validate_option_uniqueness(options, value, "oneOf") do
    if Enum.any?(options, fn {other, _title, _description} -> other == value end),
      do: {:error, "oneOf option const values must be distinct"},
      else: :ok
  end

  defp validate_option_uniqueness(_options, _value, _key), do: :ok

  @spec boolean_options() :: [raw_option()]
  defp boolean_options, do: [{true, "Yes", ""}, {false, "No", ""}]

  @spec build_options([raw_option()], boolean(), term()) ::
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

  @spec fold_other_fields([elicitation_field()]) :: [elicitation_field()]
  defp fold_other_fields(fields) do
    choice_names = for field <- fields, field.options != [], do: field.name

    {fields, consumed} =
      Enum.reduce(fields, {fields, MapSet.new()}, fn candidate, {acc, used} ->
        if companion_other?(candidate) do
          target_name = companion_target(candidate.name, choice_names)

          if target_name && not has_other_field?(acc, target_name) do
            updated =
              Enum.map(acc, fn field ->
                if field.name == target_name,
                  do: %{field | other_field: {candidate.name, candidate.schema}},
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

  @spec companion_other?(elicitation_field()) :: boolean()
  defp companion_other?(field),
    do: field.options == [] and field.schema.type == "string" and not field.required?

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
            "multi_select" => not is_nil(field.items),
            "options" => field.options
          }
        end)

      {:ok, :structured, %{"questions" => steps}}
    else
      {:error, "Unsupported multi-field elicitation containing free-text property"}
    end
  end

  @spec assemble_structured_content([elicitation_field()], [term()], map()) ::
          {:ok, map()} | {:error, String.t()}
  defp assemble_structured_content([], [], content), do: {:ok, content}

  defp assemble_structured_content([field | fields], [answer | answers], content) do
    case put_structured_answer(field, answer, content) do
      {:ok, content} -> assemble_structured_content(fields, answers, content)
      {:error, reason} -> {:error, "Invalid answer for #{field.name}: #{reason}"}
    end
  end

  @spec put_structured_answer(elicitation_field(), term(), map()) ::
          {:ok, map()} | {:error, String.t()}
  defp put_structured_answer(_field, %{status: :not_answered}, content), do: {:ok, content}

  defp put_structured_answer(field, %{status: :answered, choices: [], text: text}, content)
       when is_binary(text) and text != "",
       do: {:ok, put_text_answer(field, text, content)}

  defp put_structured_answer(
         %{items: %{}} = field,
         %{status: :answered, choices: [_ | _] = choices, text: text},
         content
       )
       when is_binary(text) do
    with {:ok, values} <- selected_values(choices, field.value_by_label, []) do
      content = Map.put(content, field.name, values)
      {:ok, if(text == "", do: content, else: put_text_answer(field, text, content))}
    end
  end

  defp put_structured_answer(
         field,
         %{status: :answered, choices: [label], text: ""},
         content
       ) do
    case Map.fetch(field.value_by_label, label) do
      {:ok, value} -> {:ok, Map.put(content, field.name, value)}
      :error -> {:error, "unknown option label"}
    end
  end

  defp put_structured_answer(_field, _answer, _content), do: {:error, "invalid answer shape"}

  @spec selected_values([term()], map(), [term()]) :: {:ok, [term()]} | {:error, String.t()}
  defp selected_values([], _values, acc), do: {:ok, Enum.reverse(acc)}

  defp selected_values([label | labels], value_by_label, acc) do
    case Map.fetch(value_by_label, label) do
      {:ok, value} -> selected_values(labels, value_by_label, [value | acc])
      :error -> {:error, "unknown option label"}
    end
  end

  @spec put_text_answer(elicitation_field(), String.t(), map()) :: map()
  defp put_text_answer(%{other_field: {name, _schema}}, text, content),
    do: Map.put(content, name, text)

  defp put_text_answer(%{name: name, items: %{type: type}}, text, content) do
    value = coerce_scalar(text, type)
    Map.put(content, name, Map.get(content, name, []) ++ [value])
  end

  defp put_text_answer(%{name: name, schema: %{type: type}}, text, content),
    do: Map.put(content, name, coerce_scalar(text, type))

  @spec accept_content(map(), [elicitation_field()]) :: {:ok, map()} | {:error, String.t()}
  defp accept_content(content, fields) do
    result =
      Enum.reduce_while(fields, :ok, fn field, :ok -> validate_field_content(field, content) end)

    case result do
      :ok -> {:ok, %{"action" => "accept", "content" => content}}
      {:error, _reason} = error -> error
    end
  end

  @spec validate_field_content(elicitation_field(), map()) ::
          {:cont, :ok} | {:halt, {:error, String.t()}}
  defp validate_field_content(field, content) do
    with :ok <- validate_main_answer(field, Map.fetch(content, field.name)),
         :ok <- validate_other_answer(field.other_field, content) do
      {:cont, :ok}
    else
      {:error, _reason} = error -> {:halt, error}
    end
  end

  @spec validate_main_answer(elicitation_field(), {:ok, term()} | :error) ::
          :ok | {:error, String.t()}
  defp validate_main_answer(%{required?: true, name: name}, :error),
    do: {:error, "Missing required elicitation property #{name}"}

  defp validate_main_answer(_field, :error), do: :ok

  defp validate_main_answer(field, {:ok, value}) do
    with :ok <- validate_value(value, field.schema),
         :ok <- validate_choices(value, field.items, field.value_by_label) do
      :ok
    else
      {:error, reason} -> {:error, "Invalid answer for #{field.name}: #{reason}"}
    end
  end

  @spec validate_other_answer({String.t(), value_schema()} | nil, map()) ::
          :ok | {:error, String.t()}
  defp validate_other_answer(nil, _content), do: :ok

  defp validate_other_answer({name, schema}, content) do
    case Map.fetch(content, name) do
      :error ->
        :ok

      {:ok, value} ->
        case validate_value(value, schema) do
          :ok -> :ok
          {:error, reason} -> {:error, "Invalid answer for #{name}: #{reason}"}
        end
    end
  end

  @spec validate_choices(term(), value_schema() | nil, map()) :: :ok | {:error, String.t()}
  defp validate_choices(value, nil, value_by_label), do: validate_choice(value, value_by_label)

  defp validate_choices(values, items, value_by_label) do
    Enum.reduce_while(values, :ok, fn value, :ok ->
      with :ok <- validate_value(value, items),
           :ok <- validate_choice(value, value_by_label) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, "array item #{reason}"}}
      end
    end)
  end

  @spec validate_choice(term(), map()) :: :ok | {:error, String.t()}
  defp validate_choice(value, value_by_label) do
    if map_size(value_by_label) == 0 or
         Enum.any?(value_by_label, fn {_label, allowed} -> allowed == value end),
       do: :ok,
       else: {:error, "value is not an allowed option"}
  end

  @spec validate_value(term(), value_schema()) :: :ok | {:error, String.t()}
  defp validate_value(value, %{type: type, constraints: constraints}) do
    if value_of_type?(value, type) do
      validate_value_constraints(value, type, constraints)
    else
      {:error, "value must have type #{type}"}
    end
  end

  @spec value_of_type?(term(), String.t() | nil) :: boolean()
  defp value_of_type?(value, "string"), do: is_binary(value)
  defp value_of_type?(value, "number"), do: is_number(value)

  defp value_of_type?(value, "integer"),
    do: is_integer(value) or (is_float(value) and trunc(value) == value)

  defp value_of_type?(value, "boolean"), do: is_boolean(value)
  defp value_of_type?(value, "null"), do: is_nil(value)
  defp value_of_type?(value, "array"), do: is_list(value)

  defp value_of_type?(value, nil),
    do: is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value)

  @spec validate_value_constraints(term(), String.t() | nil, map()) :: :ok | {:error, String.t()}
  defp validate_value_constraints(_value, _type, constraints) when map_size(constraints) == 0,
    do: :ok

  defp validate_value_constraints(value, "string", constraints),
    do: validate_bounds(codepoint_count(value, 0), constraints, "minLength", "maxLength")

  defp validate_value_constraints(value, "array", constraints) do
    with :ok <- validate_bounds(length(value), constraints, "minItems", "maxItems") do
      if Map.get(constraints, "uniqueItems", false) and not unique_items?(value),
        do: {:error, "value violates uniqueItems"},
        else: :ok
    end
  end

  defp validate_value_constraints(value, _type, constraints),
    do: validate_bounds(value, constraints, "minimum", "maximum")

  @spec validate_bounds(number(), map(), String.t(), String.t()) :: :ok | {:error, String.t()}
  defp validate_bounds(value, constraints, min_key, max_key) do
    min = Map.get(constraints, min_key)
    max = Map.get(constraints, max_key)

    cond do
      not is_nil(min) and value < min -> {:error, "value violates #{min_key} (#{min})"}
      not is_nil(max) and value > max -> {:error, "value violates #{max_key} (#{max})"}
      true -> :ok
    end
  end

  @spec codepoint_count(String.t(), non_neg_integer()) :: non_neg_integer()
  defp codepoint_count(<<>>, count), do: count
  defp codepoint_count(<<_::utf8, rest::binary>>, count), do: codepoint_count(rest, count + 1)

  @spec unique_items?([term()]) :: boolean()
  defp unique_items?([]), do: true

  defp unique_items?([value | rest]),
    do: not Enum.any?(rest, &(&1 == value)) and unique_items?(rest)

  @spec coerce_scalar(String.t(), String.t() | nil) ::
          String.t() | integer() | float() | boolean()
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
