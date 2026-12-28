defmodule MingaAntigravity.Provider do
  @moduledoc """
  `MingaAgent.Provider` implementation backed by `agy acp --stdio`.

  Manages one ACP subprocess per Minga session, translates ACP `session/update` and `session/request_permission` messages into `MingaAgent.Event` structs, and supports switching models and reasoning effort within the active ACP session.
  """

  @behaviour MingaAgent.Provider

  use GenServer

  require Logger

  alias MingaAgent.Event
  alias MingaAgent.Provider.Help
  alias MingaAgent.TurnUsage
  alias MingaAntigravity.IDEBackend
  alias MingaAntigravity.MCPServer
  alias MingaAntigravity.Models
  alias MingaAntigravity.Protocol
  alias MingaAntigravity.SessionMap

  @line_buffer_bytes 1_048_576

  @default_thinking_options ["low", "medium", "high", "xhigh"]
  @default_idle_timeout_ms 600_000
  @question_request_module Module.concat(Event, QuestionRequest)

  @typep pending_rpc ::
           {:init, GenServer.from() | nil}
           | {:session_new, GenServer.from() | nil}
           | {:session_resume, String.t(), :resume | :load}
           | {:session_fork, GenServer.from(), pid() | nil}
           | {:prompt, String.t()}
           | {:config_option, GenServer.from(), String.t(), String.t(), term()}
           | {:initial_config, String.t(), String.t(), String.t() | nil}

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
           capabilities: map(),
           acp_session_id: String.t() | nil,
           minga_session_id: String.t() | nil,
           session_store_opts: keyword(),
           resume_session_id: String.t() | nil,
           last_acp_session_id: String.t() | nil,
           replaying?: boolean(),
           idle_timeout_ms: non_neg_integer(),
           idle_timer_ref: reference() | nil,
           ide_mcp?: boolean(),
           mcp_backend: module(),
           mcp_server: pid() | nil,
           help_binding: Help.binding() | nil,
           help_module: module(),
           active_request_id: String.t() | nil,
           active_prompt_rpc_id: Protocol.rpc_id() | nil,
           cancelling_rpc_ids: %{Protocol.rpc_id() => true},
           pending_permissions: %{String.t() => {Protocol.rpc_id(), [map()]}},
           pending_questions: %{String.t() => {Protocol.rpc_id(), Protocol.elicitation_meta()}},
           question_request_module: module() | nil,
           denied_tool_calls: %{String.t() => true},
           tool_outputs: %{String.t() => String.t()},
           active_tools: [{String.t(), String.t()}],
           models: [map()],
           catalog: [Models.entry()],
           initial_pending: %{String.t() => true},
           config_failures: %{String.t() => String.t()},
           requested_model: String.t() | nil,
           requested_thinking_level: String.t() | nil,
           current_model: String.t() | nil,
           thinking_level: String.t() | nil,
           thinking_options: [String.t()],
           commands: [map()],
           token_usage: TurnUsage.t() | nil,
           context_limit: pos_integer() | nil,
           queued_prompt: {String.t(), [map()]} | nil
         }

  @impl MingaAgent.Provider
  @spec start_link(MingaAgent.Provider.opts()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl MingaAgent.Provider
  @spec send_prompt(MingaAgent.Provider.provider(), map()) ::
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
  @spec set_model(MingaAgent.Provider.provider(), term()) ::
          :ok | {:error, term()}
  def set_model(pid, model), do: GenServer.call(pid, {:set_model, model}, 15_000)

  @impl MingaAgent.Provider
  @doc "Forks the active ACP session into a new ACP session ID when supported by `agy`."
  @spec fork_session(MingaAgent.Provider.provider()) :: {:ok, String.t()} | {:error, term()}
  def fork_session(pid), do: GenServer.call(pid, :fork_session, 30_000)

  @doc "Returns the available ACP models advertised during session creation."
  @spec available_models(MingaAgent.Provider.provider()) :: {:ok, [map()]}
  def available_models(pid), do: GenServer.call(pid, :available_models)

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()} | {:stop, term()}
  def init(opts) do
    Process.flag(:trap_exit, true)
    subscriber = Keyword.fetch!(opts, :subscriber)
    workdir = Keyword.get(opts, :workdir) || File.cwd!()
    config = read_extension_config(opts)
    binary = Keyword.get(config, :binary, "agy")
    args = build_acp_args(config)
    minga_session_id = Keyword.get(opts, :session_id)
    session_store_opts = Keyword.take(opts, [:store_path])

    resume_session_id =
      case Keyword.get(opts, :resume_session_id) do
        sid when is_binary(sid) and sid != "" ->
          sid

        _other when is_binary(minga_session_id) and minga_session_id != "" ->
          SessionMap.get(minga_session_id, session_store_opts)

        _other ->
          nil
      end

    idle_timeout_ms =
      Keyword.get(opts, :idle_timeout_ms) ||
        Keyword.get(config, :idle_timeout_ms) ||
        @default_idle_timeout_ms

    ide_mcp? = Keyword.get(config, :ide_mcp, true) != false
    mcp_backend = Keyword.get(opts, :mcp_backend, IDEBackend)

    {requested_model, requested_thinking_level} =
      requested_model(Keyword.get(config, :model), Keyword.get(opts, :thinking_level))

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
      capabilities: %{},
      acp_session_id: nil,
      minga_session_id: minga_session_id,
      session_store_opts: session_store_opts,
      resume_session_id: resume_session_id,
      last_acp_session_id: nil,
      replaying?: false,
      idle_timeout_ms: idle_timeout_ms,
      idle_timer_ref: nil,
      ide_mcp?: ide_mcp?,
      mcp_backend: mcp_backend,
      mcp_server: nil,
      help_binding: Keyword.get(opts, :help_binding),
      help_module: Keyword.get(opts, :help_module, Help),
      active_request_id: nil,
      active_prompt_rpc_id: nil,
      cancelling_rpc_ids: %{},
      pending_permissions: %{},
      pending_questions: %{},
      question_request_module:
        Keyword.get(opts, :question_request_module, @question_request_module),
      denied_tool_calls: %{},
      tool_outputs: %{},
      active_tools: [],
      models: [],
      catalog: [],
      initial_pending: %{},
      config_failures: %{},
      requested_model: requested_model,
      requested_thinking_level: requested_thinking_level,
      current_model: requested_model,
      thinking_level: requested_thinking_level,
      thinking_options: @default_thinking_options,
      commands: [],
      token_usage: nil,
      context_limit: nil,
      queued_prompt: nil
    }

    case ensure_subprocess_started(state) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call({:send_prompt, _request}, _from, %{active_request_id: active} = state)
      when is_binary(active) do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:send_prompt, request}, _from, state) do
    state = cancel_idle_timer(state)
    blocks = build_prompt_blocks(request.messages)
    req_id = request.request_id

    case ensure_subprocess_started(state) do
      {:ok, state} ->
        emit(state, req_id, %Event.AgentStart{})

        if is_binary(state.acp_session_id) and map_size(state.cancelling_rpc_ids) == 0 do
          state = dispatch_prompt(state, req_id, blocks)
          {:reply, :ok, state}
        else
          {:reply, :ok, %{state | active_request_id: req_id, queued_prompt: {req_id, blocks}}}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:abort, request_id}, _from, %{active_request_id: request_id} = state) do
    set_help_request(state, nil)
    state = cancel_pending_questions(state)

    cancelling =
      case send_session_cancel(state) do
        :ok when state.active_prompt_rpc_id != nil ->
          Map.put(state.cancelling_rpc_ids, state.active_prompt_rpc_id, true)

        _other ->
          state.cancelling_rpc_ids
      end

    state = %{
      state
      | active_request_id: nil,
        active_prompt_rpc_id: nil,
        cancelling_rpc_ids: cancelling,
        queued_prompt: nil,
        pending_permissions: %{},
        denied_tool_calls: %{},
        tool_outputs: %{},
        active_tools: []
    }

    {:reply, :ok, schedule_idle_timer(state)}
  end

  def handle_call({:abort, _other_request_id}, _from, state), do: {:reply, :ok, state}

  def handle_call(:new_session, _from, state) do
    state =
      state
      |> cancel_idle_timer()
      |> cancel_pending_questions()
      |> retire_mcp_server()
      |> retire_pending_session_rpcs()

    if is_binary(state.active_request_id), do: send_session_cancel(state)

    state = %{
      state
      | acp_session_id: nil,
        resume_session_id: nil,
        last_acp_session_id: nil,
        replaying?: false,
        active_request_id: nil,
        active_prompt_rpc_id: nil,
        cancelling_rpc_ids: %{},
        token_usage: nil,
        queued_prompt: nil,
        pending_permissions: %{},
        denied_tool_calls: %{},
        tool_outputs: %{},
        active_tools: []
    }

    case start_fresh_session(state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:fork_session, _from, %{acp_session_id: nil} = state) do
    {:reply, {:error, :session_not_ready}, state}
  end

  def handle_call(:fork_session, from, state) do
    if fork_supported?(state) do
      state = cancel_idle_timer(state)
      fork = ensure_mcp_server_started(%{state | mcp_server: nil})

      state =
        send_rpc(
          state,
          "session/fork",
          Protocol.session_fork_params(
            state.acp_session_id,
            state.workdir,
            mcp_servers_for_session(fork)
          ),
          {:session_fork, from, fork.mcp_server}
        )

      {:noreply, state}
    else
      {:reply, {:error, :unsupported}, state}
    end
  end

  def handle_call(:available_models, _from, state) do
    {:reply, {:ok, state.models}, state}
  end

  def handle_call(:get_state, _from, state) do
    model_id = state.current_model || "antigravity"

    {:reply,
     {:ok,
      %{
        model: %{
          id: model_id,
          name:
            Models.name(state.catalog, model_id) || model_display_name(state.models, model_id),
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
      if Code.ensure_loaded?(Minga.Extension.Supervisor) do
        MingaAgent.WorkingFolder.at(state.workdir)
      else
        {:folder, state.workdir}
      end

    {:reply, folder, state}
  end

  def handle_call({:set_thinking_level, level}, from, state) when is_binary(level) do
    set_acp_config(state, "thought_level", level, from, :ok)
  end

  def handle_call(:cycle_thinking_level, from, state) do
    next_level = next_thinking_level(thinking_options(state), state.thinking_level)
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
    state = %{state | port: nil, os_pid: nil}
    state = fail_active_request(state, :provider_error, "agy acp exited with status #{status}")
    {:stop, {:acp_exited, status}, state}
  end

  def handle_info({:tool_approval_response, tool_call_id, decision}, state) do
    case Map.pop(state.pending_permissions, tool_call_id) do
      {{rpc_id, options}, rest} ->
        option_id = Protocol.pick_permission_option(options, decision) || "allow"
        state = send_response(state, rpc_id, Protocol.permission_outcome(option_id))

        denied =
          if decision == :reject,
            do: Map.put(state.denied_tool_calls, tool_call_id, true),
            else: state.denied_tool_calls

        {:noreply, %{state | pending_permissions: rest, denied_tool_calls: denied}}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info({:question_response, tool_call_id, outcome}, state) do
    case Map.pop(state.pending_questions, tool_call_id) do
      {{rpc_id, meta}, rest} ->
        state =
          case Protocol.encode_elicitation_outcome(outcome, meta) do
            {:ok, result} -> send_response(state, rpc_id, result)
            {:error, reason} -> send_error_response(state, rpc_id, -32_000, reason)
          end

        {:noreply, %{state | pending_questions: rest}}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info({:question_error, tool_call_id, :question_interrupted}, state) do
    case Map.pop(state.pending_questions, tool_call_id) do
      {{rpc_id, _meta}, rest} ->
        state = send_response(state, rpc_id, %{"action" => "cancel"})
        {:noreply, %{state | pending_questions: rest}}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info({:question_error, tool_call_id, reason}, state) do
    case Map.pop(state.pending_questions, tool_call_id) do
      {{rpc_id, _meta}, rest} ->
        state =
          send_error_response(
            state,
            rpc_id,
            -32_000,
            "Question could not be answered: #{inspect(reason)}"
          )

        {:noreply, %{state | pending_questions: rest}}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info(:idle_timeout, state) do
    state = %{state | idle_timer_ref: nil}

    if state.active_request_id == nil and state.queued_prompt == nil and is_port(state.port) do
      close_port_safely(state.port)
      ensure_os_pid_exited(state.os_pid)
      state = state |> retire_mcp_server() |> retire_pending_session_rpcs()

      {:noreply,
       %{
         state
         | port: nil,
           os_pid: nil,
           acp_session_id: nil,
           pending_rpcs: %{},
           initial_pending: %{},
           line_buffer: [],
           replaying?: false
       }}
    else
      {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    retire_mcp_server(state)
    retire_pending_session_rpcs(state)
    if is_port(state.port), do: close_port_safely(state.port)
    ensure_os_pid_exited(state.os_pid)
    :ok
  end

  @impl GenServer
  def format_status(status), do: Map.update!(status, :state, &Map.delete(&1, :help_binding))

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

      {:request, rpc_id, "elicitation/create", params} ->
        handle_elicitation_request(state, rpc_id, params)

      {:request, rpc_id, method, _params} ->
        Logger.warning("[MingaAntigravity] Unhandled ACP request: #{method}")
        send_error_response(state, rpc_id, -32_601, "Method not found: #{method}")

      _other ->
        state
    end
  end

  @spec handle_rpc_response(state(), Protocol.rpc_id(), {:ok, map()} | {:error, map()}) :: state()
  defp handle_rpc_response(state, id, reply) do
    {entry, pending} = Map.pop(state.pending_rpcs, id)
    state = %{state | pending_rpcs: pending}

    case {entry, reply} do
      {{:init, _from}, {:ok, result}} ->
        capabilities = Map.get(result, "agentCapabilities", %{})
        state = %{state | capabilities: capabilities}
        start_or_resume_session(state)

      {{:init, _from}, {:error, err}} ->
        {kind, message} = classify_rpc_error(err)
        fail_active_request(state, kind, message)

      {{:session_new, _from}, {:ok, result}} ->
        on_session_created(state, result)

      {{:session_new, _from}, {:error, err}} ->
        {kind, message} = classify_rpc_error(err)
        fail_active_request(state, kind, message)

      {{:session_resume, target_id, _method}, {:ok, result}} ->
        state = %{state | replaying?: false, resume_session_id: nil}
        on_session_created(state, Map.put_new(result, "sessionId", target_id))

      {{:session_resume, target_id, method}, {:error, err}} ->
        handle_resume_error(state, target_id, method, err)

      {{:session_fork, from, server}, {:ok, result}} ->
        state = retire_mcp_server(state)
        state = on_session_created(%{state | mcp_server: server}, result)
        GenServer.reply(from, {:ok, state.acp_session_id})
        state

      {{:session_fork, from, server}, {:error, err}} ->
        if server, do: MCPServer.retire(server)
        GenServer.reply(from, {:error, format_rpc_error(err)})
        schedule_idle_timer(state)

      {{:prompt, req_id}, {:ok, result}} ->
        state = %{state | cancelling_rpc_ids: Map.delete(state.cancelling_rpc_ids, id)}

        if state.active_request_id == req_id do
          finish_prompt_turn(state, req_id, result)
        else
          maybe_dispatch_queued_prompt(state)
        end

      {{:prompt, req_id}, {:error, err}} ->
        state = %{state | cancelling_rpc_ids: Map.delete(state.cancelling_rpc_ids, id)}

        if state.active_request_id == req_id do
          {kind, message} = classify_rpc_error(err)
          fail_prompt_turn(state, req_id, kind, message)
        else
          maybe_dispatch_queued_prompt(state)
        end

      {{:config_option, from, config_id, value, reply_value}, {:ok, result}} ->
        GenServer.reply(from, reply_value)

        state =
          state
          |> apply_local_config_option(config_id, value)
          |> apply_reported_config(result)
          |> clear_config_failure(config_id)

        if state.active_request_id == nil, do: schedule_idle_timer(state), else: state

      {{:config_option, from, _config_id, _value, _reply_value}, {:error, err}} ->
        GenServer.reply(from, {:error, format_rpc_error(err)})
        if state.active_request_id == nil, do: schedule_idle_timer(state), else: state

      {{:initial_config, config_id, value, _previous}, {:ok, result}} ->
        state
        |> apply_local_config_option(config_id, value)
        |> apply_reported_config(result)
        |> initial_config_settled(config_id)

      # The session keeps what it started on. Minga still shows the requested model and level, so
      # every prompt fails with the reason until one is picked that agy accepts, instead of running
      # on a model or level the header does not name.
      {{:initial_config, config_id, value, previous}, {:error, err}} ->
        message =
          "Antigravity could not switch #{config_label(config_id)} to #{value}: " <>
            "#{format_rpc_error(err)}. Choose another model or thinking level."

        %{state | config_failures: Map.put(state.config_failures, config_id, message)}
        |> apply_current_config_option(config_id, previous)
        |> initial_config_settled(config_id)

      {nil, _reply} ->
        state
    end
  end

  @spec start_or_resume_session(state()) :: state()
  defp start_or_resume_session(state) do
    state = ensure_mcp_server_started(state)
    mcp_servers = mcp_servers_for_session(state)

    case state.resume_session_id || state.last_acp_session_id do
      target_id when is_binary(target_id) and target_id != "" ->
        cond do
          resume_supported?(state) ->
            send_rpc(
              state,
              "session/resume",
              Protocol.session_resume_params(target_id, state.workdir, mcp_servers),
              {:session_resume, target_id, :resume}
            )

          load_supported?(state) ->
            send_rpc(
              %{state | replaying?: true},
              "session/load",
              Protocol.session_load_params(target_id, state.workdir, mcp_servers),
              {:session_resume, target_id, :load}
            )

          true ->
            state = %{state | resume_session_id: nil, last_acp_session_id: nil}

            emit(state, state.active_request_id || "system", %Event.SystemMessage{
              message:
                "Antigravity ACP server does not support resuming session #{target_id}; started a new session.",
              level: :warning
            })

            send_rpc(
              state,
              "session/new",
              Protocol.session_new_params(state.workdir, mcp_servers),
              {:session_new, nil}
            )
        end

      _none ->
        send_rpc(
          state,
          "session/new",
          Protocol.session_new_params(state.workdir, mcp_servers),
          {:session_new, nil}
        )
    end
  end

  @spec handle_resume_error(state(), String.t(), :resume | :load, map()) :: state()
  defp handle_resume_error(state, target_id, :resume, err) do
    if load_supported?(state) do
      state = state |> retire_mcp_server() |> ensure_mcp_server_started()

      send_rpc(
        %{state | replaying?: true},
        "session/load",
        Protocol.session_load_params(target_id, state.workdir, mcp_servers_for_session(state)),
        {:session_resume, target_id, :load}
      )
    else
      fallback_to_new_session(state, target_id, err)
    end
  end

  defp handle_resume_error(state, target_id, :load, err) do
    fallback_to_new_session(state, target_id, err)
  end

  @spec fallback_to_new_session(state(), String.t(), map()) :: state()
  defp fallback_to_new_session(state, target_id, err) do
    state = state |> retire_mcp_server() |> ensure_mcp_server_started()
    state = %{state | replaying?: false, resume_session_id: nil, last_acp_session_id: nil}

    emit(state, state.active_request_id || "system", %Event.SystemMessage{
      message:
        "Could not resume Antigravity session #{target_id} (#{format_rpc_error(err)}); started a new session.",
      level: :warning
    })

    send_rpc(
      state,
      "session/new",
      Protocol.session_new_params(state.workdir, mcp_servers_for_session(state)),
      {:session_new, nil}
    )
  end

  @spec on_session_created(state(), map()) :: state()
  defp on_session_created(state, result) do
    session_id = Map.fetch!(result, "sessionId")
    models = get_in(result, ["models", "availableModels"]) || []
    config_options = Map.get(result, "configOptions", [])

    if models != [], do: MingaAntigravity.report_models(models)

    catalog = models |> Models.from_acp() |> Models.collapse()
    acp_current_model = find_config_value(config_options, "model") || first_model_id(catalog)
    acp_thinking_level = find_config_value(config_options, "thought_level")
    requested_model = present(state.requested_model)
    requested_level = present(state.requested_thinking_level)
    thinking_options = find_config_options(config_options, "thought_level")

    if is_binary(state.minga_session_id) and state.minga_session_id != "" do
      _ = SessionMap.put(state.minga_session_id, session_id, state.session_store_opts)
    end

    state = %{
      state
      | acp_session_id: session_id,
        last_acp_session_id: session_id,
        resume_session_id: nil,
        models: models,
        catalog: catalog,
        config_failures: %{},
        current_model: requested_model || acp_current_model,
        thinking_level: requested_level || acp_thinking_level,
        thinking_options: thinking_options
    }

    # The model first, then its level, so the session ends on the pair Minga asked for.
    state
    |> send_initial_config("model", requested_model, acp_current_model)
    |> send_initial_config("thought_level", requested_level, acp_thinking_level)
    |> continue_after_session_created()
  end

  # A prompt waits until the requested model and level are applied, so it never runs on another.
  @spec continue_after_session_created(state()) :: state()
  defp continue_after_session_created(state) do
    if map_size(state.initial_pending) > 0,
      do: state,
      else: run_queued_prompt(state)
  end

  @spec run_queued_prompt(state()) :: state()
  defp run_queued_prompt(state) do
    case state.queued_prompt do
      {req_id, blocks} ->
        state = %{state | queued_prompt: nil}
        dispatch_prompt(state, req_id, blocks)

      nil ->
        schedule_idle_timer(state)
    end
  end

  @spec handle_session_update(state(), map()) :: state()
  defp handle_session_update(%{replaying?: true} = state, _params), do: state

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

        %{
          state
          | tool_outputs: Map.delete(state.tool_outputs, call_id),
            active_tools: record_active_tool(state.active_tools, call_id, name)
        }

      {:tool_update, call_id, name, output} when is_binary(req_id) and output != "" ->
        emit(state, req_id, %Event.ToolUpdate{
          tool_call_id: call_id,
          name: name,
          partial_result: output
        })

        %{state | tool_outputs: Map.put(state.tool_outputs, call_id, output)}

      {:tool_end, call_id, name, status, output, is_error} when is_binary(req_id) ->
        {outcome, denied} = resolve_tool_end_outcome(state.denied_tool_calls, call_id, status)

        {last_output, tool_outputs} = Map.pop(state.tool_outputs, call_id)

        final_output =
          cond do
            outcome == :denied -> "Tool rejected by user"
            output == "" and is_binary(last_output) -> last_output
            true -> output
          end

        emit(state, req_id, %Event.ToolEnd{
          tool_call_id: call_id,
          name: name,
          outcome: outcome,
          result: final_output,
          is_error: is_error
        })

        %{
          state
          | denied_tool_calls: denied,
            tool_outputs: tool_outputs,
            active_tools: List.keydelete(state.active_tools, call_id, 0)
        }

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
    raw_args = Map.get(tool_call, "args") || Map.get(tool_call, "rawInput") || %{}
    args = Protocol.normalize_tool_args(name, raw_args)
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

  @spec handle_elicitation_request(state(), Protocol.rpc_id(), term()) :: state()
  defp handle_elicitation_request(state, rpc_id, params) do
    if question_events_supported?(state) do
      handle_session_elicitation(state, rpc_id, params)
    else
      send_error_response(
        state,
        rpc_id,
        -32_601,
        "Interactive questions are not supported by this Minga version"
      )
    end
  end

  @spec handle_session_elicitation(state(), Protocol.rpc_id(), term()) :: state()
  defp handle_session_elicitation(state, rpc_id, %{"sessionId" => sid} = params)
       when is_binary(sid) and sid != "" and not is_map_key(params, "requestId") do
    if sid == state.acp_session_id and is_binary(state.active_request_id) and
         state.active_prompt_rpc_id != nil do
      case Protocol.decode_elicitation(params) do
        {:ok, meta} ->
          base_id = meta.tool_call_id || "elicit_#{rpc_id}"

          # ACP may reuse IDs after a turn ends. A late card reply must not resolve a newer question.
          call_id = "#{base_id}:#{System.unique_integer([:positive, :monotonic])}"
          event = build_question_request_event(state, call_id, meta.question_args)
          emit(state, state.active_request_id, event)
          %{state | pending_questions: Map.put(state.pending_questions, call_id, {rpc_id, meta})}

        {:error, reason} ->
          send_error_response(state, rpc_id, -32_602, reason)
      end
    else
      send_response(state, rpc_id, %{"action" => "cancel"})
    end
  end

  defp handle_session_elicitation(state, rpc_id, _params) do
    send_error_response(
      state,
      rpc_id,
      -32_602,
      "Elicitation requires a non-empty sessionId and does not support requestId"
    )
  end

  @spec cancel_pending_questions(state()) :: state()
  defp cancel_pending_questions(%{pending_questions: pending} = state)
       when map_size(pending) == 0,
       do: state

  defp cancel_pending_questions(%{pending_questions: pending} = state) do
    state =
      Enum.reduce(pending, state, fn {_call_id, {rpc_id, _meta}}, acc ->
        send_response(acc, rpc_id, %{"action" => "cancel"})
      end)

    %{state | pending_questions: %{}}
  end

  @spec finish_prompt_turn(state(), String.t(), map()) :: state()
  defp finish_prompt_turn(state, req_id, result) do
    set_help_request(state, nil)

    state =
      state
      |> cancel_pending_questions()
      |> settle_active_tools(
        req_id,
        "Turn ended before the provider reported this tool's completion."
      )

    usage = parse_usage(Map.get(result, "usage"))
    emit(state, req_id, %Event.AgentEnd{usage: usage})

    %{
      state
      | active_request_id: nil,
        active_prompt_rpc_id: nil,
        token_usage: usage || state.token_usage,
        pending_permissions: %{},
        denied_tool_calls: %{},
        tool_outputs: %{},
        active_tools: []
    }
    |> schedule_idle_timer()
  end

  @spec fail_prompt_turn(state(), String.t(), Event.error_kind(), String.t()) :: state()
  defp fail_prompt_turn(state, req_id, kind, message) do
    set_help_request(state, nil)

    state =
      state
      |> cancel_pending_questions()
      |> settle_active_tools(
        req_id,
        "Turn failed before the provider reported this tool's completion: #{message}"
      )

    emit(state, req_id, %Event.Error{message: message, kind: kind, provider: "antigravity"})

    emit(state, req_id, %Event.AgentEnd{usage: nil})

    %{
      state
      | active_request_id: nil,
        active_prompt_rpc_id: nil,
        pending_permissions: %{},
        denied_tool_calls: %{},
        tool_outputs: %{},
        active_tools: []
    }
    |> schedule_idle_timer()
  end

  @spec record_active_tool([{String.t(), String.t()}], String.t(), String.t()) :: [
          {String.t(), String.t()}
        ]
  defp record_active_tool(active_tools, "", _name), do: active_tools

  defp record_active_tool(active_tools, call_id, name) do
    if List.keymember?(active_tools, call_id, 0) do
      List.keyreplace(active_tools, call_id, 0, {call_id, name})
    else
      active_tools ++ [{call_id, name}]
    end
  end

  @spec resolve_tool_end_outcome(
          %{String.t() => true},
          String.t(),
          :complete | :failed | :cancelled
        ) :: {:complete | :denied | :cancelled | :error, %{String.t() => true}}
  defp resolve_tool_end_outcome(denied_tool_calls, call_id, status) do
    if Map.has_key?(denied_tool_calls, call_id) do
      {:denied, Map.delete(denied_tool_calls, call_id)}
    else
      outcome =
        case status do
          :complete -> :complete
          :cancelled -> :cancelled
          :failed -> :error
        end

      {outcome, denied_tool_calls}
    end
  end

  @spec settle_active_tools(state(), String.t(), String.t()) :: state()
  defp settle_active_tools(%{active_tools: []} = state, _req_id, _fallback_message), do: state

  defp settle_active_tools(state, req_id, fallback_message) do
    {denied, tool_outputs} =
      Enum.reduce(
        state.active_tools,
        {state.denied_tool_calls, state.tool_outputs},
        fn {call_id, name}, {denied_acc, outputs_acc} ->
          {outcome, next_denied} =
            if Map.has_key?(denied_acc, call_id) do
              {:denied, Map.delete(denied_acc, call_id)}
            else
              {:error, denied_acc}
            end

          {last_output, next_outputs} = Map.pop(outputs_acc, call_id)

          result =
            cond do
              outcome == :denied ->
                "Tool rejected by user"

              is_binary(last_output) and last_output != "" ->
                last_output <> "\n\n" <> fallback_message

              true ->
                fallback_message
            end

          emit(state, req_id, %Event.ToolEnd{
            tool_call_id: call_id,
            name: name,
            outcome: outcome,
            result: result,
            is_error: true
          })

          {next_denied, next_outputs}
        end
      )

    %{state | active_tools: [], denied_tool_calls: denied, tool_outputs: tool_outputs}
  end

  @spec fail_active_request(state(), Event.error_kind(), String.t()) :: state()
  defp fail_active_request(%{active_request_id: nil} = state, _kind, _message), do: state

  defp fail_active_request(%{active_request_id: req_id} = state, kind, message),
    do: fail_prompt_turn(state, req_id, kind, message)

  @spec dispatch_prompt(state(), String.t(), [map()]) :: state()
  defp dispatch_prompt(%{config_failures: failures} = state, req_id, _blocks)
       when map_size(failures) > 0 do
    message = failures |> Map.values() |> Enum.join(" ")
    fail_prompt_turn(%{state | active_request_id: req_id}, req_id, :provider_error, message)
  end

  defp dispatch_prompt(state, req_id, blocks) do
    has_image? = Enum.any?(blocks, &(Map.get(&1, "type") == "image"))

    final_blocks =
      if has_image? and not image_supported?(state) do
        emit(state, req_id, %Event.SystemMessage{
          message:
            "Antigravity ACP server does not support image attachments; image parts were omitted from this prompt.",
          level: :warning
        })

        case Enum.reject(blocks, &(Map.get(&1, "type") == "image")) do
          [] -> [Protocol.text_block("")]
          remaining -> remaining
        end
      else
        blocks
      end

    rpc_id = state.next_id
    params = Protocol.session_prompt_blocks_params(state.acp_session_id, final_blocks)
    set_help_request(state, req_id)
    state = send_rpc(state, "session/prompt", params, {:prompt, req_id})
    %{state | active_request_id: req_id, active_prompt_rpc_id: rpc_id}
  end

  @spec maybe_dispatch_queued_prompt(state()) :: state()
  defp maybe_dispatch_queued_prompt(
         %{queued_prompt: {req_id, blocks}, acp_session_id: sid, cancelling_rpc_ids: cancelling} =
           state
       )
       when is_binary(sid) do
    if map_size(cancelling) == 0 and map_size(state.initial_pending) == 0 do
      dispatch_prompt(%{state | queued_prompt: nil}, req_id, blocks)
    else
      state
    end
  end

  defp maybe_dispatch_queued_prompt(state), do: state

  @spec set_acp_config(state(), String.t(), String.t(), GenServer.from(), term()) ::
          {:reply, :ok | {:error, term()}, state()} | {:noreply, state()}
  defp set_acp_config(%{acp_session_id: nil} = state, config_id, value, _from, reply_value) do
    state =
      state |> apply_local_config_option(config_id, value) |> clear_config_failure(config_id)

    {:reply, reply_value, state}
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

  # A choice the session accepted is also what a resumed or respawned session starts on.
  @spec apply_local_config_option(state(), String.t(), String.t()) :: state()
  defp apply_local_config_option(state, "model", value),
    do: %{state | current_model: value, requested_model: value}

  defp apply_local_config_option(state, "thought_level", value),
    do: %{state | thinking_level: value, requested_thinking_level: value}

  defp apply_local_config_option(state, _other, _value), do: state

  @spec apply_current_config_option(state(), String.t(), String.t() | nil) :: state()
  defp apply_current_config_option(state, "model", value), do: %{state | current_model: value}

  defp apply_current_config_option(state, "thought_level", value),
    do: %{state | thinking_level: value}

  defp apply_current_config_option(state, _other, _value), do: state

  @spec send_initial_config(state(), String.t(), String.t() | nil, String.t() | nil) :: state()
  defp send_initial_config(state, _config_id, nil, _current), do: state
  defp send_initial_config(state, _config_id, value, value), do: state

  defp send_initial_config(state, config_id, value, current) do
    params = Protocol.set_config_option_params(state.acp_session_id, config_id, value)

    %{state | initial_pending: Map.put(state.initial_pending, config_id, true)}
    |> send_rpc("session/set_config_option", params, {:initial_config, config_id, value, current})
  end

  @spec initial_config_settled(state(), String.t()) :: state()
  defp initial_config_settled(state, config_id) do
    state = %{state | initial_pending: Map.delete(state.initial_pending, config_id)}

    if map_size(state.initial_pending) == 0 and map_size(state.cancelling_rpc_ids) == 0,
      do: continue_after_session_created(state),
      else: state
  end

  @spec clear_config_failure(state(), String.t()) :: state()
  defp clear_config_failure(state, config_id),
    do: %{state | config_failures: Map.delete(state.config_failures, config_id)}

  @spec config_label(String.t()) :: String.t()
  defp config_label("model"), do: "the model"
  defp config_label("thought_level"), do: "the thinking level"
  defp config_label(other), do: other

  # agy answers a config change with every option's current value; keep what it reports.
  @spec apply_reported_config(state(), map()) :: state()
  defp apply_reported_config(state, %{"configOptions" => options}) when is_list(options) do
    state
    |> apply_current_config_option(
      "model",
      find_config_value(options, "model") || state.current_model
    )
    |> apply_current_config_option(
      "thought_level",
      find_config_value(options, "thought_level") || state.thinking_level
    )
  end

  defp apply_reported_config(state, _result), do: state

  # A model or level chosen before the ACP session exists, or while an idle subprocess is reaped,
  # is applied when the next session is created.
  @spec requested_model(String.t() | nil, String.t() | nil) ::
          {String.t() | nil, String.t() | nil}
  defp requested_model(model, level) when is_binary(model) and model != "" and is_binary(level),
    do: {model, present(level)}

  defp requested_model(model, _level) when is_binary(model) and model != "",
    do: Models.split_id(model)

  defp requested_model(_model, level) when is_binary(level), do: {nil, present(level)}
  defp requested_model(_model, _level), do: {nil, nil}

  @spec present(String.t() | nil) :: String.t() | nil
  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  # The current model's own levels, when the model list names them; otherwise the session's.
  @spec thinking_options(state()) :: [String.t()]
  defp thinking_options(state) do
    case Models.levels(state.catalog, state.current_model) do
      [] -> state.thinking_options
      levels -> levels
    end
  end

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

  @spec start_fresh_session(state()) :: {:ok, state()} | {:error, term()}
  defp start_fresh_session(%{port: port, next_id: id} = state) when is_port(port) do
    if Enum.any?(state.pending_rpcs, fn {_id, rpc} -> match?({:init, _from}, rpc) end) do
      {:ok, state}
    else
      state = ensure_mcp_server_started(state)
      params = Protocol.session_new_params(state.workdir, mcp_servers_for_session(state))

      case safe_port_command(port, Protocol.encode_request(id, "session/new", params)) do
        :ok ->
          {:ok, track_rpc(state, id, {:session_new, nil})}

        {:error, _reason} = error ->
          retire_mcp_server(state)
          error
      end
    end
  end

  defp start_fresh_session(state), do: ensure_subprocess_started(state)

  @spec send_rpc(state(), String.t(), map(), pending_rpc()) :: state()
  defp send_rpc(%{port: port, next_id: id} = state, method, params, pending) when is_port(port) do
    Port.command(port, Protocol.encode_request(id, method, params))
    track_rpc(state, id, pending)
  end

  @spec track_rpc(state(), pos_integer(), pending_rpc()) :: state()
  defp track_rpc(state, id, pending) do
    %{state | next_id: id + 1, pending_rpcs: Map.put(state.pending_rpcs, id, pending)}
  end

  @spec send_session_cancel(state()) :: :ok | :not_sent | {:error, :port_closed}
  defp send_session_cancel(%{port: port, acp_session_id: sid})
       when is_port(port) and is_binary(sid) do
    safe_port_command(
      port,
      Protocol.encode_notification("session/cancel", Protocol.session_cancel_params(sid))
    )
  end

  defp send_session_cancel(_state), do: :not_sent

  @spec send_response(state(), Protocol.rpc_id(), map()) :: state()
  defp send_response(%{port: port} = state, rpc_id, result) when is_port(port) do
    safe_port_command(port, Protocol.encode_response(rpc_id, result))
    state
  end

  defp send_response(state, _rpc_id, _result), do: state

  @spec send_error_response(state(), Protocol.rpc_id(), integer(), String.t()) :: state()
  defp send_error_response(%{port: port} = state, rpc_id, code, message) when is_port(port) do
    safe_port_command(port, Protocol.encode_error_response(rpc_id, code, message))
    state
  end

  defp send_error_response(state, _rpc_id, _code, _message), do: state

  @spec safe_port_command(port(), iodata()) :: :ok | {:error, :port_closed}
  defp safe_port_command(port, data) do
    Port.command(port, data)
    :ok
  rescue
    ArgumentError -> {:error, :port_closed}
  end

  @spec question_events_supported?(state()) :: boolean()
  defp question_events_supported?(%{question_request_module: mod})
       when is_atom(mod) and not is_nil(mod),
       do: Code.ensure_loaded?(mod)

  defp question_events_supported?(_state), do: false

  @spec build_question_request_event(state(), String.t(), map()) :: struct()
  defp build_question_request_event(%{question_request_module: mod}, call_id, question_args) do
    struct!(mod, tool_call_id: call_id, question: question_args, reply_to: self())
  end

  @spec emit(state(), String.t(), Event.t() | struct()) :: :ok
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
    base =
      if Keyword.has_key?(opts, :binary) do
        opts
      else
        if Code.ensure_loaded?(Minga.Extension.Supervisor) do
          [
            binary: Minga.Config.get_extension_option(:minga_antigravity, :binary),
            model: Minga.Config.get_extension_option(:minga_antigravity, :model),
            mode: Minga.Config.get_extension_option(:minga_antigravity, :mode),
            agent: Minga.Config.get_extension_option(:minga_antigravity, :agent),
            sandbox: Minga.Config.get_extension_option(:minga_antigravity, :sandbox),
            idle_timeout_ms:
              Minga.Config.get_extension_option(:minga_antigravity, :idle_timeout_ms),
            ide_mcp: Minga.Config.get_extension_option(:minga_antigravity, :ide_mcp)
          ]
        else
          []
        end
      end

    Keyword.merge(base, Keyword.take(opts, [:idle_timeout_ms, :ide_mcp, :model]))
  end

  @spec ensure_subprocess_started(state()) :: {:ok, state()} | {:error, term()}
  defp ensure_subprocess_started(%{port: port} = state) when is_port(port), do: {:ok, state}

  defp ensure_subprocess_started(state) do
    case open_port(state.binary, state.args, state.workdir) do
      {:ok, port} ->
        state = %{
          state
          | port: port,
            os_pid: port_os_pid(port),
            line_buffer: [],
            capabilities: %{}
        }

        init_params =
          Protocol.initialize_params(elicitation?: question_events_supported?(state))

        state = send_rpc(state, "initialize", init_params, {:init, nil})
        {:ok, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec ensure_mcp_server_started(state()) :: state()
  defp ensure_mcp_server_started(%{ide_mcp?: false} = state), do: state
  defp ensure_mcp_server_started(%{mcp_server: pid} = state) when is_pid(pid), do: state

  defp ensure_mcp_server_started(
         %{capabilities: %{"mcpCapabilities" => %{"http" => true}}} = state
       ) do
    case MCPServer.start_link(
           workdir: state.workdir,
           session_pid: state.subscriber,
           backend: state.mcp_backend,
           help_binding: state.help_binding,
           help_module: state.help_module
         ) do
      {:ok, pid} -> %{state | mcp_server: pid}
      {:error, _reason} -> state
    end
  end

  defp ensure_mcp_server_started(state), do: state

  @spec retire_mcp_server(state()) :: state()
  defp retire_mcp_server(%{mcp_server: pid} = state) when is_pid(pid) do
    MCPServer.retire(pid)
    %{state | mcp_server: nil}
  end

  defp retire_mcp_server(state), do: state

  @spec retire_pending_session_rpcs(state()) :: state()
  defp retire_pending_session_rpcs(state) do
    pending_rpcs =
      Map.reject(state.pending_rpcs, fn
        {_id, {:session_fork, from, server}} ->
          if server, do: MCPServer.retire(server)
          GenServer.reply(from, {:error, :session_replaced})
          true

        {_id, {:session_new, _from}} ->
          true

        {_id, {:session_resume, _sid, _method}} ->
          true

        {_id, _rpc} ->
          false
      end)

    %{state | pending_rpcs: pending_rpcs}
  end

  @spec set_help_request(state(), String.t() | nil) :: :ok
  defp set_help_request(%{mcp_server: pid}, request_id) when is_pid(pid),
    do: MCPServer.set_request(pid, request_id)

  defp set_help_request(_state, _request_id), do: :ok

  @spec mcp_servers_for_session(state()) :: [map()]
  defp mcp_servers_for_session(%{capabilities: caps, mcp_server: pid}) when is_pid(pid) do
    if get_in(caps, ["mcpCapabilities", "http"]) == true do
      %{url: url, token: token} = MCPServer.endpoint(pid)
      [Protocol.http_mcp_server("minga-ide", url, token)]
    else
      []
    end
  end

  defp mcp_servers_for_session(_state), do: []

  @spec cancel_idle_timer(state()) :: state()
  defp cancel_idle_timer(%{idle_timer_ref: nil} = state), do: state

  defp cancel_idle_timer(%{idle_timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | idle_timer_ref: nil}
  end

  @spec schedule_idle_timer(state()) :: state()
  defp schedule_idle_timer(
         %{
           idle_timeout_ms: ms,
           port: port,
           active_request_id: nil,
           queued_prompt: nil
         } = state
       )
       when is_integer(ms) and ms > 0 and is_port(port) do
    state = cancel_idle_timer(state)
    ref = Process.send_after(self(), :idle_timeout, ms)
    %{state | idle_timer_ref: ref}
  end

  defp schedule_idle_timer(state), do: state

  @spec image_supported?(state()) :: boolean()
  defp image_supported?(%{capabilities: caps}) do
    get_in(caps, ["promptCapabilities", "image"]) == true
  end

  @spec resume_supported?(state()) :: boolean()
  defp resume_supported?(%{capabilities: caps}) do
    is_map(get_in(caps, ["sessionCapabilities", "resume"]))
  end

  @spec load_supported?(state()) :: boolean()
  defp load_supported?(%{capabilities: caps}) do
    caps["loadSession"] == true or is_map(get_in(caps, ["sessionCapabilities", "load"]))
  end

  @spec fork_supported?(state()) :: boolean()
  defp fork_supported?(%{capabilities: caps}) do
    is_map(get_in(caps, ["sessionCapabilities", "fork"]))
  end

  @spec build_prompt_blocks([term()]) :: [map()]
  defp build_prompt_blocks(messages) when is_list(messages) do
    blocks =
      messages
      |> Enum.reverse()
      |> Enum.find_value([], fn
        %{role: :user, content: content} when is_binary(content) ->
          [Protocol.text_block(content)]

        %{role: :user, content: parts} when is_list(parts) ->
          encode_content_parts(parts)

        _other ->
          nil
      end)

    if blocks == [], do: [Protocol.text_block("")], else: blocks
  end

  @spec encode_content_parts([term()]) :: [map()]
  defp encode_content_parts(parts) do
    Enum.flat_map(parts, fn
      %{type: :text, text: text} when is_binary(text) ->
        [Protocol.text_block(text)]

      %{type: :image, data: data, media_type: mime} when is_binary(data) and is_binary(mime) ->
        [Protocol.image_block(mime, data)]

      %{type: :image, data: data, mime_type: mime} when is_binary(data) and is_binary(mime) ->
        [Protocol.image_block(mime, data)]

      text when is_binary(text) ->
        [Protocol.text_block(text)]

      _other ->
        []
    end)
  end

  @spec parse_usage(map() | nil) :: TurnUsage.t() | nil
  defp parse_usage(nil), do: nil

  defp parse_usage(usage) when is_map(usage) do
    uncached = Map.get(usage, "inputTokens", 0)
    cached_read = Map.get(usage, "cachedReadTokens", 0)

    %TurnUsage{
      input: uncached + cached_read,
      output: Map.get(usage, "outputTokens", 0),
      cache_read: cached_read,
      cache_write: Map.get(usage, "cachedWriteTokens", 0),
      cost: 0.0
    }
  end

  @spec find_config_value([map()], String.t()) :: String.t() | nil
  defp find_config_value(options, id) do
    case Enum.find(options, &(Map.get(&1, "id") == id)) do
      %{"currentValue" => value} when is_binary(value) -> value
      _other -> nil
    end
  end

  @spec first_model_id([Models.entry()]) :: String.t() | nil
  defp first_model_id([%{id: id} | _rest]), do: id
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

  @spec classify_rpc_error(map()) :: {Event.error_kind(), String.t()}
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
