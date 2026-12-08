defmodule MingaAntigravity.Provider do
  @moduledoc """
  `MingaAgent.Provider` implementation backed by `agy acp --stdio`.

  Manages one ACP subprocess per Minga session, translates ACP `session/update` and `session/request_permission` messages into `MingaAgent.Event` structs, and supports switching models and reasoning effort within the active ACP session.
  """

  @behaviour MingaAgent.Provider

  use GenServer

  alias MingaAgent.Event
  alias MingaAgent.TurnUsage
  alias MingaAntigravity.Protocol

  @line_buffer_bytes 1_048_576

  @default_thinking_options ["low", "medium", "high", "xhigh"]

  @typep pending_rpc ::
           {:init, GenServer.from()}
           | {:session_new, GenServer.from() | nil}
           | {:prompt, String.t()}
           | {:config_option, GenServer.from(), String.t(), String.t(), term()}

  @typep state :: %{
           subscriber: pid(),
           workdir: String.t(),
           binary: String.t(),
           args: [String.t()],
           port: port() | nil,
           os_pid: non_neg_integer() | nil,
           line_buffer: iodata(),
           next_id: pos_integer(),
           pending_rpcs: %{Protocol.rpc_id() => pending_rpc()},
           acp_session_id: String.t() | nil,
           active_request_id: String.t() | nil,
           active_prompt_rpc_id: Protocol.rpc_id() | nil,
           cancelling_rpc_ids: MapSet.t(Protocol.rpc_id()),
           pending_permissions: %{String.t() => {Protocol.rpc_id(), [map()]}},
           denied_tool_calls: MapSet.t(String.t()),
           models: [map()],
           current_model: String.t() | nil,
           thinking_level: String.t() | nil,
           thinking_options: [String.t()],
           commands: [map()],
           token_usage: TurnUsage.t() | nil,
           context_limit: pos_integer() | nil,
           queued_prompt: {String.t(), String.t()} | nil
         }

  @impl MingaAgent.Provider
  @spec start_link(MingaAgent.Provider.opts()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl MingaAgent.Provider
  @spec send_prompt(MingaAgent.Provider.provider(), MingaAgent.Session.Request.t()) ::
          :ok | {:error, term()}
  def send_prompt(pid, request), do: GenServer.call(pid, {:send_prompt, request}, 30_000)

  @impl MingaAgent.Provider
  @spec abort(MingaAgent.Provider.provider(), String.t()) :: :ok
  def abort(pid, request_id), do: GenServer.call(pid, {:abort, request_id})

  @impl MingaAgent.Provider
  @spec new_session(MingaAgent.Provider.provider()) :: :ok | {:error, term()}
  def new_session(pid), do: GenServer.call(pid, :new_session, 30_000)

  @impl MingaAgent.Provider
  @spec get_state(MingaAgent.Provider.provider()) ::
          {:ok, MingaAgent.Provider.session_state()} | {:error, term()}
  def get_state(pid), do: GenServer.call(pid, :get_state)

  @impl MingaAgent.Provider
  @spec get_commands(MingaAgent.Provider.provider()) :: {:ok, [map()]} | {:error, term()}
  def get_commands(pid), do: GenServer.call(pid, :get_commands)

  @impl MingaAgent.Provider
  @spec working_folder(MingaAgent.Provider.provider()) :: MingaAgent.Provider.working_folder()
  def working_folder(pid), do: GenServer.call(pid, :working_folder)

  @impl MingaAgent.Provider
  @spec set_thinking_level(MingaAgent.Provider.provider(), String.t()) :: :ok | {:error, term()}
  def set_thinking_level(pid, level),
    do: GenServer.call(pid, {:set_thinking_level, level}, 15_000)

  @impl MingaAgent.Provider
  @spec cycle_thinking_level(MingaAgent.Provider.provider()) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  def cycle_thinking_level(pid), do: GenServer.call(pid, :cycle_thinking_level, 15_000)

  @impl MingaAgent.Provider
  @spec set_model(MingaAgent.Provider.provider(), MingaAgent.ModelSelection.t() | String.t()) ::
          :ok | {:error, term()}
  def set_model(pid, model), do: GenServer.call(pid, {:set_model, model}, 15_000)

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()} | {:stop, term()}
  def init(opts) do
    Process.flag(:trap_exit, true)
    subscriber = Keyword.fetch!(opts, :subscriber)
    workdir = Keyword.get(opts, :workdir) || File.cwd!()
    config = read_extension_config(opts)
    binary = Keyword.get(config, :binary, "agy")
    args = build_acp_args(config)

    state = %{
      subscriber: subscriber,
      workdir: workdir,
      binary: binary,
      args: args,
      port: nil,
      os_pid: nil,
      line_buffer: [],
      next_id: 1,
      pending_rpcs: %{},
      acp_session_id: nil,
      active_request_id: nil,
      active_prompt_rpc_id: nil,
      cancelling_rpc_ids: MapSet.new(),
      pending_permissions: %{},
      denied_tool_calls: MapSet.new(),
      models: [],
      current_model: Keyword.get(config, :model),
      thinking_level: nil,
      thinking_options: @default_thinking_options,
      commands: [],
      token_usage: nil,
      context_limit: nil,
      queued_prompt: nil
    }

    case open_port(binary, args, workdir) do
      {:ok, port} ->
        state = %{state | port: port, os_pid: port_os_pid(port)}
        state = send_rpc(state, "initialize", Protocol.initialize_params(), {:init, nil})
        {:ok, state}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call({:send_prompt, _request}, _from, %{active_request_id: active} = state)
      when is_binary(active) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:send_prompt, request}, _from, state) do
    text = extract_prompt_text(request.messages)
    req_id = request.request_id
    emit(state, req_id, %Event.AgentStart{})

    if is_binary(state.acp_session_id) and MapSet.size(state.cancelling_rpc_ids) == 0 do
      state = dispatch_prompt(state, req_id, text)
      {:reply, :ok, state}
    else
      {:reply, :ok, %{state | active_request_id: req_id, queued_prompt: {req_id, text}}}
    end
  end

  def handle_call({:abort, request_id}, _from, %{active_request_id: request_id} = state) do
    {state, cancelling} =
      if is_binary(state.acp_session_id) do
        next_state =
          send_notification(
            state,
            "session/cancel",
            Protocol.session_cancel_params(state.acp_session_id)
          )

        cancelling =
          if state.active_prompt_rpc_id != nil,
            do: MapSet.put(state.cancelling_rpc_ids, state.active_prompt_rpc_id),
            else: state.cancelling_rpc_ids

        {next_state, cancelling}
      else
        {state, state.cancelling_rpc_ids}
      end

    {:reply, :ok,
     %{
       state
       | active_request_id: nil,
         active_prompt_rpc_id: nil,
         cancelling_rpc_ids: cancelling,
         queued_prompt: nil,
         pending_permissions: %{}
     }}
  end

  def handle_call({:abort, _other_request_id}, _from, state), do: {:reply, :ok, state}

  def handle_call(:new_session, _from, state) do
    state =
      if is_binary(state.active_request_id) and is_binary(state.acp_session_id) do
        send_notification(
          state,
          "session/cancel",
          Protocol.session_cancel_params(state.acp_session_id)
        )
      else
        state
      end

    state =
      state
      |> Map.put(:acp_session_id, nil)
      |> Map.put(:active_request_id, nil)
      |> Map.put(:active_prompt_rpc_id, nil)
      |> Map.put(:cancelling_rpc_ids, MapSet.new())
      |> Map.put(:token_usage, nil)
      |> Map.put(:queued_prompt, nil)
      |> Map.put(:pending_permissions, %{})
      |> Map.put(:denied_tool_calls, MapSet.new())
      |> send_rpc("session/new", Protocol.session_new_params(state.workdir), {:session_new, nil})

    {:reply, :ok, state}
  end

  def handle_call(:get_state, _from, state) do
    model_id = state.current_model || "antigravity"

    {:reply,
     {:ok,
      %{
        model: %{
          id: model_id,
          name: model_display_name(state.models, model_id),
          provider: "antigravity"
        },
        thinking_level: state.thinking_level,
        is_streaming: is_binary(state.active_request_id),
        token_usage: state.token_usage,
        project_root: state.workdir
      }}, state}
  end

  def handle_call(:get_commands, _from, state) do
    {:reply, {:ok, state.commands}, state}
  end

  def handle_call(:working_folder, _from, state) do
    folder =
      if Code.ensure_loaded?(MingaAgent.WorkingFolder) do
        apply(MingaAgent.WorkingFolder, :at, [state.workdir])
      else
        {:folder, state.workdir}
      end

    {:reply, folder, state}
  end

  def handle_call({:set_thinking_level, level}, from, state) when is_binary(level) do
    set_acp_config(state, "thought_level", level, from, :ok)
  end

  def handle_call(:cycle_thinking_level, from, state) do
    next_level = next_thinking_level(state.thinking_options, state.thinking_level)
    set_acp_config(state, "thought_level", next_level, from, {:ok, %{"level" => next_level}})
  end

  def handle_call({:set_model, model}, from, state) when is_binary(model) do
    set_acp_config(state, "model", model, from, :ok)
  end

  def handle_call({:set_model, _other}, _from, state),
    do: {:reply, {:error, :invalid_model}, state}

  @impl GenServer
  def handle_info({port, {:data, {:noeol, chunk}}}, %{port: port} = state) do
    {:noreply, %{state | line_buffer: [state.line_buffer, chunk]}}
  end

  def handle_info({port, {:data, {:eol, chunk}}}, %{port: port} = state) do
    line = IO.iodata_to_binary([state.line_buffer, chunk])
    state = %{state | line_buffer: []}
    {:noreply, handle_stdout_line(state, line)}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state = fail_active_request(state, :provider_error, "agy acp exited with status #{status}")
    {:stop, {:acp_exited, status}, %{state | port: nil, os_pid: nil}}
  end

  def handle_info({:tool_approval_response, tool_call_id, decision}, state) do
    case Map.pop(state.pending_permissions, tool_call_id) do
      {{rpc_id, options}, rest} ->
        option_id = Protocol.pick_permission_option(options, decision) || "allow"
        state = send_response(state, rpc_id, Protocol.permission_outcome(option_id))

        denied =
          if decision == :reject,
            do: MapSet.put(state.denied_tool_calls, tool_call_id),
            else: state.denied_tool_calls

        {:noreply, %{state | pending_permissions: rest, denied_tool_calls: denied}}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, %{port: port, os_pid: os_pid}) when is_port(port) do
    close_port_safely(port)
    ensure_os_pid_exited(os_pid)
    :ok
  end

  def terminate(_reason, %{os_pid: os_pid}) do
    ensure_os_pid_exited(os_pid)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  @spec handle_stdout_line(state(), String.t()) :: state()
  defp handle_stdout_line(state, line) do
    case Protocol.decode_line(line) do
      {:response, id, result} ->
        handle_rpc_response(state, id, {:ok, result})

      {:error_response, id, error} ->
        handle_rpc_response(state, id, {:error, error})

      {:notification, "session/update", params} ->
        handle_session_update(state, params)

      {:request, rpc_id, "session/request_permission", params} ->
        handle_permission_request(state, rpc_id, params)

      _other ->
        state
    end
  end

  @spec handle_rpc_response(state(), Protocol.rpc_id(), {:ok, map()} | {:error, map()}) :: state()
  defp handle_rpc_response(state, id, reply) do
    {entry, pending} = Map.pop(state.pending_rpcs, id)
    state = %{state | pending_rpcs: pending}

    case {entry, reply} do
      {{:init, _from}, {:ok, _result}} ->
        send_rpc(
          state,
          "session/new",
          Protocol.session_new_params(state.workdir),
          {:session_new, nil}
        )

      {{:init, _from}, {:error, err}} ->
        {kind, message} = classify_rpc_error(err)
        fail_active_request(state, kind, message)

      {{:session_new, _from}, {:ok, result}} ->
        on_session_created(state, result)

      {{:session_new, _from}, {:error, err}} ->
        {kind, message} = classify_rpc_error(err)
        fail_active_request(state, kind, message)

      {{:prompt, req_id}, {:ok, result}} ->
        state = %{state | cancelling_rpc_ids: MapSet.delete(state.cancelling_rpc_ids, id)}

        if state.active_request_id == req_id do
          finish_prompt_turn(state, req_id, result)
        else
          maybe_dispatch_queued_prompt(state)
        end

      {{:prompt, req_id}, {:error, err}} ->
        state = %{state | cancelling_rpc_ids: MapSet.delete(state.cancelling_rpc_ids, id)}

        if state.active_request_id == req_id do
          {kind, message} = classify_rpc_error(err)
          fail_prompt_turn(state, req_id, kind, message)
        else
          maybe_dispatch_queued_prompt(state)
        end

      {{:config_option, from, config_id, value, reply_value}, {:ok, _result}} ->
        GenServer.reply(from, reply_value)
        apply_local_config_option(state, config_id, value)

      {{:config_option, from, _config_id, _value, _reply_value}, {:error, err}} ->
        GenServer.reply(from, {:error, format_rpc_error(err)})
        state

      {nil, _reply} ->
        state
    end
  end

  @spec on_session_created(state(), map()) :: state()
  defp on_session_created(state, result) do
    session_id = Map.fetch!(result, "sessionId")
    models = get_in(result, ["models", "availableModels"]) || []
    config_options = Map.get(result, "configOptions", [])

    current_model =
      state.current_model || find_config_value(config_options, "model") ||
        first_model_id(models)

    thinking_level = find_config_value(config_options, "thought_level")
    thinking_options = find_config_options(config_options, "thought_level")

    state = %{
      state
      | acp_session_id: session_id,
        models: models,
        current_model: current_model,
        thinking_level: thinking_level,
        thinking_options: thinking_options
    }

    case state.queued_prompt do
      {req_id, text} ->
        state = %{state | queued_prompt: nil}
        dispatch_prompt(state, req_id, text)

      nil ->
        state
    end
  end

  @spec handle_session_update(state(), map()) :: state()
  defp handle_session_update(%{active_request_id: req_id} = state, params) do
    case Protocol.decode_session_update(params) do
      {:text_delta, text} when is_binary(req_id) ->
        emit(state, req_id, %Event.TextDelta{delta: text})
        state

      {:thinking_delta, text} when is_binary(req_id) ->
        emit(state, req_id, %Event.ThinkingDelta{delta: text})
        state

      {:tool_start, call_id, name, args} when is_binary(req_id) ->
        emit(state, req_id, %Event.ToolStart{tool_call_id: call_id, name: name, args: args})
        state

      {:tool_update, call_id, name, output} when is_binary(req_id) and output != "" ->
        emit(state, req_id, %Event.ToolUpdate{
          tool_call_id: call_id,
          name: name,
          partial_result: output
        })

        state

      {:tool_end, call_id, name, status, output, is_error} when is_binary(req_id) ->
        {outcome, denied} =
          if MapSet.member?(state.denied_tool_calls, call_id) do
            {:denied, MapSet.delete(state.denied_tool_calls, call_id)}
          else
            {if(status == :complete, do: :complete, else: :error), state.denied_tool_calls}
          end

        emit(state, req_id, %Event.ToolEnd{
          tool_call_id: call_id,
          name: name,
          outcome: outcome,
          result: output,
          is_error: is_error
        })

        %{state | denied_tool_calls: denied}

      {:context_usage, used, size} when is_binary(req_id) ->
        emit(state, req_id, %Event.ContextUsage{
          estimated_tokens: used,
          reported_tokens: used,
          context_limit: size || state.context_limit,
          estimation_method: :reported
        })

        %{state | context_limit: size || state.context_limit}

      {:available_commands, commands} ->
        %{state | commands: commands}

      _other ->
        state
    end
  end

  @spec handle_permission_request(state(), Protocol.rpc_id(), map()) :: state()
  defp handle_permission_request(%{active_request_id: req_id} = state, rpc_id, params)
       when is_binary(req_id) do
    tool_call = Map.get(params, "toolCall", %{})
    call_id = Map.get(tool_call, "toolCallId", "perm_#{rpc_id}")
    name = Map.get(tool_call, "name") || Map.get(tool_call, "title", "tool")
    args = Map.get(tool_call, "args") || Map.get(tool_call, "rawInput") || %{}
    options = Map.get(params, "options", [])

    emit(state, req_id, %Event.ToolApproval{
      tool_call_id: call_id,
      name: name,
      args: args,
      reply_to: self(),
      working_directory: state.workdir
    })

    %{state | pending_permissions: Map.put(state.pending_permissions, call_id, {rpc_id, options})}
  end

  defp handle_permission_request(state, rpc_id, params) do
    options = Map.get(params, "options", [])
    option_id = Protocol.pick_permission_option(options, :reject) || "deny"
    send_response(state, rpc_id, Protocol.permission_outcome(option_id))
  end

  @spec finish_prompt_turn(state(), String.t(), map()) :: state()
  defp finish_prompt_turn(state, req_id, result) do
    usage = parse_usage(Map.get(result, "usage"))
    emit(state, req_id, %Event.AgentEnd{usage: usage})

    %{
      state
      | active_request_id: nil,
        active_prompt_rpc_id: nil,
        token_usage: usage || state.token_usage,
        pending_permissions: %{}
    }
  end

  @spec fail_prompt_turn(state(), String.t(), Event.Error.kind(), String.t()) :: state()
  defp fail_prompt_turn(state, req_id, kind, message) do
    emit(state, req_id, %Event.Error{message: message, kind: kind, provider: "antigravity"})

    emit(state, req_id, %Event.AgentEnd{usage: nil})
    %{state | active_request_id: nil, active_prompt_rpc_id: nil, pending_permissions: %{}}
  end

  @spec fail_active_request(state(), Event.Error.kind(), String.t()) :: state()
  defp fail_active_request(%{active_request_id: nil} = state, _kind, _message), do: state

  defp fail_active_request(%{active_request_id: req_id} = state, kind, message),
    do: fail_prompt_turn(state, req_id, kind, message)

  @spec dispatch_prompt(state(), String.t(), String.t()) :: state()
  defp dispatch_prompt(state, req_id, text) do
    rpc_id = state.next_id
    params = Protocol.session_prompt_params(state.acp_session_id, text)
    state = send_rpc(state, "session/prompt", params, {:prompt, req_id})
    %{state | active_request_id: req_id, active_prompt_rpc_id: rpc_id}
  end

  @spec maybe_dispatch_queued_prompt(state()) :: state()
  defp maybe_dispatch_queued_prompt(
         %{queued_prompt: {req_id, text}, acp_session_id: sid, cancelling_rpc_ids: cancelling} =
           state
       )
       when is_binary(sid) do
    if MapSet.size(cancelling) == 0 do
      dispatch_prompt(%{state | queued_prompt: nil}, req_id, text)
    else
      state
    end
  end

  defp maybe_dispatch_queued_prompt(state), do: state

  @spec set_acp_config(state(), String.t(), String.t(), GenServer.from(), term()) ::
          {:reply, :ok | {:error, term()}, state()} | {:noreply, state()}
  defp set_acp_config(%{acp_session_id: nil} = state, _config_id, _value, _from, _reply_value) do
    {:reply, {:error, :session_not_ready}, state}
  end

  defp set_acp_config(state, config_id, value, from, reply_value) do
    params = Protocol.set_config_option_params(state.acp_session_id, config_id, value)

    {:noreply,
     send_rpc(
       state,
       "session/set_config_option",
       params,
       {:config_option, from, config_id, value, reply_value}
     )}
  end

  @spec apply_local_config_option(state(), String.t(), String.t()) :: state()
  defp apply_local_config_option(state, "model", value), do: %{state | current_model: value}

  defp apply_local_config_option(state, "thought_level", value),
    do: %{state | thinking_level: value}

  defp apply_local_config_option(state, _other, _value), do: state

  @spec open_port(String.t(), [String.t()], String.t()) :: {:ok, port()} | {:error, term()}
  defp open_port(binary, args, workdir) do
    case System.find_executable(binary) do
      nil ->
        {:error, {:missing_executable, binary}}

      exe ->
        port =
          Port.open({:spawn_executable, exe}, [
            :binary,
            :exit_status,
            :use_stdio,
            {:line, @line_buffer_bytes},
            {:args, args},
            {:cd, workdir}
          ])

        {:ok, port}
    end
  end

  @spec send_rpc(state(), String.t(), map(), pending_rpc()) :: state()
  defp send_rpc(%{port: port, next_id: id} = state, method, params, pending) when is_port(port) do
    Port.command(port, Protocol.encode_request(id, method, params))
    %{state | next_id: id + 1, pending_rpcs: Map.put(state.pending_rpcs, id, pending)}
  end

  @spec send_notification(state(), String.t(), map()) :: state()
  defp send_notification(%{port: port} = state, method, params) when is_port(port) do
    Port.command(port, Protocol.encode_notification(method, params))
    state
  end

  @spec send_response(state(), Protocol.rpc_id(), map()) :: state()
  defp send_response(%{port: port} = state, rpc_id, result) when is_port(port) do
    Port.command(port, Protocol.encode_response(rpc_id, result))
    state
  end

  @spec emit(state(), String.t(), Event.t()) :: :ok
  defp emit(%{subscriber: subscriber}, request_id, event) do
    send(subscriber, {:agent_provider_event, request_id, event})
    :ok
  end

  @spec build_acp_args(keyword()) :: [String.t()]
  defp build_acp_args(config) do
    ["acp", "--stdio"]
    |> maybe_flag("--agent", Keyword.get(config, :agent))
    |> maybe_bool_flag("--sandbox", Keyword.get(config, :sandbox, false))
    |> Kernel.++(Keyword.get(config, :extra_args, []))
  end

  @spec maybe_flag([String.t()], String.t(), String.t() | nil) :: [String.t()]
  defp maybe_flag(args, _flag, nil), do: args
  defp maybe_flag(args, _flag, ""), do: args
  defp maybe_flag(args, flag, value), do: args ++ [flag, value]

  @spec maybe_bool_flag([String.t()], String.t(), boolean()) :: [String.t()]
  defp maybe_bool_flag(args, flag, true), do: args ++ [flag]
  defp maybe_bool_flag(args, _flag, _false), do: args

  @spec read_extension_config(keyword()) :: keyword()
  defp read_extension_config(opts) do
    if Keyword.has_key?(opts, :binary) do
      opts
    else
      if Code.ensure_loaded?(Minga.Config.Options) do
        [
          binary: Minga.Config.Options.get_extension_option(:minga_antigravity, :binary),
          model: Minga.Config.Options.get_extension_option(:minga_antigravity, :model),
          mode: Minga.Config.Options.get_extension_option(:minga_antigravity, :mode),
          agent: Minga.Config.Options.get_extension_option(:minga_antigravity, :agent),
          sandbox: Minga.Config.Options.get_extension_option(:minga_antigravity, :sandbox)
        ]
      else
        []
      end
    end
  end

  @spec extract_prompt_text([term()]) :: String.t()
  defp extract_prompt_text(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value("", fn
      %{role: :user, content: content} when is_binary(content) -> content
      %{role: :user, content: parts} when is_list(parts) -> join_text_parts(parts)
      _other -> nil
    end)
  end

  @spec join_text_parts([term()]) :: String.t()
  defp join_text_parts(parts) do
    Enum.map_join(parts, "\n", fn
      %{type: :text, text: text} when is_binary(text) -> text
      text when is_binary(text) -> text
      _other -> ""
    end)
  end

  @spec parse_usage(map() | nil) :: TurnUsage.t() | nil
  defp parse_usage(nil), do: nil

  defp parse_usage(usage) when is_map(usage) do
    uncached = Map.get(usage, "inputTokens", 0)
    cached_read = Map.get(usage, "cachedReadTokens", 0)

    TurnUsage.new(
      uncached + cached_read,
      Map.get(usage, "outputTokens", 0),
      cached_read,
      Map.get(usage, "cachedWriteTokens", 0),
      0.0
    )
  end

  @spec find_config_value([map()], String.t()) :: String.t() | nil
  defp find_config_value(options, id) do
    case Enum.find(options, &(Map.get(&1, "id") == id)) do
      %{"currentValue" => value} when is_binary(value) -> value
      _other -> nil
    end
  end

  @spec first_model_id([map()]) :: String.t() | nil
  defp first_model_id([%{"modelId" => id} | _rest]), do: id
  defp first_model_id(_), do: nil

  @spec model_display_name([map()], String.t()) :: String.t()
  defp model_display_name(models, id) do
    case Enum.find(models, &(Map.get(&1, "modelId") == id)) do
      %{"name" => name} when is_binary(name) -> name
      _other -> "Antigravity"
    end
  end

  @spec find_config_options([map()], String.t()) :: [String.t()]
  defp find_config_options(options, id) do
    with %{"options" => entries} when is_list(entries) <-
           Enum.find(options, &(Map.get(&1, "id") == id)),
         values when values != [] <-
           Enum.flat_map(entries, fn
             %{"value" => value} when is_binary(value) -> [value]
             value when is_binary(value) -> [value]
             _other -> []
           end) do
      values
    else
      _other -> @default_thinking_options
    end
  end

  @spec next_thinking_level([String.t()], String.t() | nil) :: String.t()
  defp next_thinking_level([], _current), do: "high"

  defp next_thinking_level(options, current) do
    case Enum.find_index(options, &(&1 == current)) do
      nil ->
        hd(options)

      idx ->
        next_idx = rem(idx + 1, length(options))
        Enum.at(options, next_idx)
    end
  end

  @spec port_os_pid(port()) :: non_neg_integer() | nil
  defp port_os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} when is_integer(os_pid) -> os_pid
      _other -> nil
    end
  end

  @spec close_port_safely(port()) :: :ok
  defp close_port_safely(port) do
    Port.close(port)
    :ok
  catch
    :error, _ -> :ok
  end

  @spec ensure_os_pid_exited(non_neg_integer() | nil) :: :ok
  defp ensure_os_pid_exited(nil), do: :ok

  defp ensure_os_pid_exited(os_pid) when is_integer(os_pid) do
    if wait_for_os_pid_exit(os_pid, 5) do
      :ok
    else
      _ = System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true)
      :ok
    end
  end

  @spec wait_for_os_pid_exit(non_neg_integer(), non_neg_integer()) :: boolean()
  defp wait_for_os_pid_exit(_os_pid, 0), do: false

  defp wait_for_os_pid_exit(os_pid, attempts) do
    case System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {_, 0} ->
        receive do
        after
          30 -> wait_for_os_pid_exit(os_pid, attempts - 1)
        end

      _not_alive ->
        true
    end
  end

  @spec classify_rpc_error(map()) :: {Event.Error.kind(), String.t()}
  defp classify_rpc_error(err) do
    message = format_rpc_error(err)
    lower = String.downcase(message)
    code = Map.get(err, "code")

    auth_message? =
      String.contains?(lower, [
        "not logged in",
        "not signed in",
        "authentication required",
        "unauthenticated",
        "unauthorized",
        "sign in",
        "login required"
      ]) or (code in [-32000, 401] and String.contains?(lower, "auth"))

    if auth_message? do
      {:auth_failed, "Antigravity CLI is not signed in. Run: agy"}
    else
      {:provider_error, message}
    end
  end

  @spec format_rpc_error(map()) :: String.t()
  defp format_rpc_error(%{"message" => message}) when is_binary(message), do: message
  defp format_rpc_error(other), do: inspect(other)
end
