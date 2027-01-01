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
  @default_prompt_timeout_ms 120_000
  @cancel_grace_ms 1_000
  @setup_timeout_ms 15_000
  @unconfirmed_cancel "Antigravity did not confirm that the previous prompt ended. Review its tool activity before opening another session."
  @question_request_module Module.concat(Event, QuestionRequest)
  @host_session_module Module.concat(MingaAgent, Session)
  @host_transcript_module Module.concat(@host_session_module, Transcript)

  # The runtime supports :timeout on the same Error struct shipped by SDK 0.2.2.
  @typep prompt_error_kind :: Event.error_kind() | :timeout
  @typep prompt_error_event :: %Event.Error{
           message: String.t(),
           kind: prompt_error_kind(),
           provider: String.t(),
           recovery: nil
         }

  @typep timeout_host :: :standalone | {module(), module()}

  @typep endpoint :: {pid(), :atomics.atomics_ref()}

  @typep pending_rpc ::
           {:init, GenServer.from() | nil}
           | {:session_new, GenServer.from() | nil}
           | {:session_resume, String.t(), :resume | :load}
           | {:session_rebind, String.t()}
           | {:session_fork, GenServer.from(), endpoint() | nil}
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
           mcp_server: endpoint() | nil,
           retiring_endpoint: {pid(), :draining | :acknowledged} | nil,
           rebind_session_id: String.t() | nil,
           setup_timer: reference() | nil,
           setup_timeout_ms: pos_integer(),
           blocked_reason: String.t() | nil,
           reset_from: GenServer.from() | nil,
           help_pending?: boolean(),
           help_binding: Help.binding() | nil,
           help_module: module(),
           active_request_id: String.t() | nil,
           active_prompt_rpc_id: Protocol.rpc_id() | nil,
           prompt_timeout_ms: non_neg_integer(),
           typed_timeout_events?: boolean(),
           prompt_timer: {reference(), integer()} | nil,
           cancelling_prompt: {Protocol.rpc_id(), reference() | nil} | nil,
           pending_permissions: %{pid() => {Protocol.rpc_id(), String.t(), [map()]}},
           permission_ids: MapSet.t(String.t()),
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

  defguardp restoring_saved_session?(state)
            when state.setup_timer != nil and state.rebind_session_id == nil and
                   is_binary(state.resume_session_id)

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

    prompt_timeout_ms = Keyword.get(config, :prompt_timeout_ms) || @default_prompt_timeout_ms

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
      retiring_endpoint: nil,
      rebind_session_id: nil,
      setup_timer: nil,
      setup_timeout_ms: Keyword.get(opts, :setup_timeout_ms, @setup_timeout_ms),
      blocked_reason: nil,
      reset_from: nil,
      help_pending?: false,
      help_binding: Keyword.get(opts, :help_binding),
      help_module: Keyword.get(opts, :help_module, Help),
      active_request_id: nil,
      active_prompt_rpc_id: nil,
      prompt_timeout_ms: prompt_timeout_ms,
      typed_timeout_events?:
        opts |> Keyword.get_lazy(:timeout_host, &timeout_host/0) |> typed_timeout_events?(),
      prompt_timer: nil,
      cancelling_prompt: nil,
      pending_permissions: %{},
      permission_ids: MapSet.new(),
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

  def handle_call({:send_prompt, _request}, _from, %{reset_from: from} = state)
      when from != nil do
    {:reply, {:error, :busy}, state}
  end

  def handle_call({:send_prompt, request}, _from, %{blocked_reason: reason} = state)
      when is_binary(reason) do
    {:reply, :ok, refuse_prompt(state, request.request_id, reason)}
  end

  def handle_call({:send_prompt, request}, _from, %{cancelling_prompt: {_id, nil}} = state) do
    {:reply, :ok, refuse_prompt(state, request.request_id, @unconfirmed_cancel)}
  end

  def handle_call({:send_prompt, request}, _from, state) do
    state = cancel_idle_timer(state)
    blocks = build_prompt_blocks(request.messages)
    req_id = request.request_id

    case ensure_subprocess_started(state) do
      {:ok, state} ->
        emit(state, req_id, %Event.AgentStart{})

        state = %{state | active_request_id: req_id, queued_prompt: {req_id, blocks}}
        {:reply, :ok, dispatch_queued_prompt(state)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:abort, request_id}, _from, %{active_request_id: request_id} = state) do
    state =
      state
      |> begin_prompt_cancellation()
      |> cancel_prompt_inputs()
      |> clear_active_prompt()

    {:reply, :ok, state}
  end

  def handle_call({:abort, _other_request_id}, _from, state), do: {:reply, :ok, state}

  def handle_call(:new_session, _from, %{blocked_reason: reason} = state) when is_binary(reason),
    do: {:reply, {:error, reason}, state}

  def handle_call(:new_session, _from, %{cancelling_prompt: {_id, nil}} = state),
    do: {:reply, {:error, @unconfirmed_cancel}, state}

  def handle_call(:new_session, _from, %{reset_from: pending} = state) when pending != nil,
    do: {:reply, {:error, :busy}, state}

  def handle_call(:new_session, _from, %{queued_prompt: {_, _}} = state),
    do: {:reply, {:error, :busy}, state}

  def handle_call(:new_session, _from, %{setup_timer: timer, retiring_endpoint: nil} = state)
      when timer != nil do
    {:reply, {:error, :session_not_ready}, state}
  end

  def handle_call(:new_session, from, state) do
    state = cancel_idle_timer(state)

    cond do
      current_endpoint_lost?(state) ->
        refuse_setup_after_endpoint_loss(state)

      is_port(state.port) and Port.info(state.port) == nil ->
        {:reply, {:error, :port_closed}, state}

      state.active_prompt_rpc_id != nil or state.cancelling_prompt != nil or
          state.retiring_endpoint != nil ->
        state =
          state
          |> begin_prompt_cancellation()
          |> cancel_prompt_inputs()
          |> clear_active_prompt()

        {:noreply, %{state | reset_from: from}}

      true ->
        {reply, state} = reset_session(state)
        {:reply, reply, state}
    end
  end

  def handle_call(:fork_session, _from, %{acp_session_id: nil} = state) do
    {:reply, {:error, :session_not_ready}, state}
  end

  def handle_call(:fork_session, _from, state)
      when state.active_request_id != nil or state.cancelling_prompt != nil or
             state.rebind_session_id != nil or state.setup_timer != nil or
             state.blocked_reason != nil do
    {:reply, {:error, :busy}, state}
  end

  def handle_call(:fork_session, from, state) do
    cond do
      current_endpoint_lost?(state) ->
        refuse_setup_after_endpoint_loss(state)

      fork_supported?(state) ->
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

      true ->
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

  def handle_info({port, {:exit_status, status}}, %{port: port} = state)
      when state.cancelling_prompt != nil or state.retiring_endpoint != nil or
             state.rebind_session_id != nil or state.blocked_reason != nil do
    case state.cancelling_prompt do
      {_id, timer} when is_reference(timer) -> Process.cancel_timer(timer)
      _other -> :ok
    end

    state =
      cond do
        is_binary(state.blocked_reason) ->
          state

        state.cancelling_prompt != nil ->
          reason =
            "Antigravity exited with status #{status} without confirming that the previous prompt ended. No new prompt was sent."

          block_session(state, :request_admission_refused, reason)

        state.retiring_endpoint != nil ->
          reason =
            "Antigravity exited with status #{status} before its previous IDE tool endpoint finished draining. No new prompt was sent."

          block_session(state, :request_admission_refused, reason)

        true ->
          reason =
            "Antigravity exited with status #{status} before reconnecting its IDE tools. No new prompt was sent."

          block_session(state, :request_admission_refused, reason)
      end

    {:noreply, %{state | port: nil, os_pid: nil, cancelling_prompt: nil}}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state)
      when restoring_saved_session?(state) do
    state =
      refuse_session_restore(
        %{state | port: nil, os_pid: nil},
        "Antigravity exited with status #{status} while restoring the saved chat.",
        "Check that agy can start and is signed in, then retry this chat."
      )

    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state = %{state | port: nil, os_pid: nil}
    message = "agy acp exited with status #{status}"

    state =
      state |> reply_to_reset({:error, message}) |> fail_active_request(:provider_error, message)

    {:stop, {:acp_exited, status}, state}
  end

  def handle_info(
        {:mcp_help_pending, server, rpc_id, pending?},
        %{mcp_server: {server, _gate}, active_prompt_rpc_id: rpc_id} = state
      ) do
    {:noreply, update_help_wait(state, pending?)}
  end

  def handle_info({:mcp_drained, server}, %{retiring_endpoint: {server, :draining}} = state) do
    {:noreply, %{state | retiring_endpoint: {server, :acknowledged}}}
  end

  def handle_info({:EXIT, server, :normal}, %{retiring_endpoint: {server, :acknowledged}} = state) do
    state = %{state | retiring_endpoint: nil}
    {:noreply, state |> cancel_session_setup() |> settle_cancellation()}
  end

  def handle_info({:EXIT, server, _reason}, %{retiring_endpoint: {server, _phase}} = state) do
    state = %{state | retiring_endpoint: nil}

    if state.blocked_reason do
      {:noreply, state}
    else
      reason =
        "Antigravity's previous IDE tool endpoint exited without confirming that its work stopped. No new prompt was sent."

      {:noreply, block_session(state, :request_admission_refused, reason)}
    end
  end

  def handle_info({:EXIT, offer, _reason}, %{pending_permissions: pending} = state)
      when is_map_key(pending, offer) do
    {{rpc_id, _call_id, _options}, rest} = Map.pop(pending, offer)
    state = send_response(state, rpc_id, Protocol.permission_cancelled())
    {:noreply, refresh_prompt_timer(%{state | pending_permissions: rest})}
  end

  def handle_info({:EXIT, server, _reason}, %{mcp_server: {server, _gate}} = state) do
    {:noreply, quarantine_endpoint_loss(state)}
  end

  def handle_info({:permission_decision, offer, decision}, state) do
    case Map.pop(state.pending_permissions, offer) do
      {{rpc_id, tool_call_id, options}, rest} ->
        decision = permission_decision(decision)

        result =
          case Protocol.pick_permission_option(options, decision) do
            option_id when is_binary(option_id) -> Protocol.permission_outcome(option_id)
            nil -> Protocol.permission_cancelled()
          end

        state = send_response(state, rpc_id, result)

        denied =
          if decision == :reject,
            do: Map.put(state.denied_tool_calls, tool_call_id, true),
            else: state.denied_tool_calls

        state = %{state | pending_permissions: rest, denied_tool_calls: denied}
        {:noreply, refresh_prompt_timer(state)}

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

        {:noreply, refresh_prompt_timer(%{state | pending_questions: rest})}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info({:question_error, tool_call_id, :question_interrupted}, state) do
    case Map.pop(state.pending_questions, tool_call_id) do
      {{rpc_id, _meta}, rest} ->
        state = send_response(state, rpc_id, %{"action" => "cancel"})
        {:noreply, refresh_prompt_timer(%{state | pending_questions: rest})}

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

        {:noreply, refresh_prompt_timer(%{state | pending_questions: rest})}

      {nil, _rest} ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:timeout, timer, {:prompt_response, rpc_id}},
        %{
          prompt_timer: {timer, deadline},
          active_prompt_rpc_id: rpc_id,
          active_request_id: req_id
        } =
          state
      ) do
    remaining = deadline - System.monotonic_time(:millisecond)

    state =
      if remaining > 0 do
        timer = :erlang.start_timer(remaining, self(), {:prompt_response, rpc_id})
        %{state | prompt_timer: {timer, deadline}}
      else
        state
        |> begin_prompt_cancellation()
        |> fail_prompt_turn(req_id, :timeout, "Antigravity stopped responding during the prompt.")
      end

    {:noreply, state}
  end

  def handle_info(
        {:timeout, timer, {:prompt_cancel, rpc_id}},
        %{cancelling_prompt: {rpc_id, timer}} = state
      ) do
    state = %{state | cancelling_prompt: {rpc_id, nil}}
    state = reply_to_reset(state, {:error, @unconfirmed_cancel})
    {:noreply, fail_active_request(state, :request_admission_refused, @unconfirmed_cancel)}
  end

  def handle_info({:timeout, timer, :session_setup}, %{setup_timer: timer} = state)
      when restoring_saved_session?(state) do
    {:noreply,
     refuse_session_restore(
       state,
       "Antigravity did not finish session setup.",
       "Check that agy is responding, then retry this chat."
     )}
  end

  def handle_info({:timeout, timer, :session_setup}, %{setup_timer: timer} = state) do
    message =
      if state.retiring_endpoint do
        "Antigravity did not confirm that the previous IDE tool endpoint stopped. No new prompt was sent."
      else
        "Antigravity did not finish session setup. No new prompt was sent."
      end

    {:noreply, block_session(state, :request_admission_refused, message)}
  end

  def handle_info({:acp_write_failed, id, reason}, %{cancelling_prompt: {id, _timer}} = state) do
    Logger.warning("[MingaAntigravity] Could not write ACP prompt: #{inspect(reason)}")
    {:noreply, state}
  end

  def handle_info({:acp_write_failed, id, reason}, state) do
    error = %{"message" => "Could not write ACP request: #{inspect(reason)}"}
    {:noreply, settle_rpc_response(state, id, {:error, error})}
  end

  def handle_info(:idle_timeout, state) do
    state = %{state | idle_timer_ref: nil}

    cond do
      current_endpoint_lost?(state) ->
        {:noreply, quarantine_endpoint_loss(state)}

      state.active_request_id == nil and state.cancelling_prompt == nil and
        state.setup_timer == nil and state.retiring_endpoint == nil and
        state.blocked_reason == nil and is_port(state.port) ->
        {:noreply, retire_subprocess(state)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    cancel_prompt_inputs(state)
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
  defp handle_rpc_response(%{cancelling_prompt: {id, timer}} = state, id, reply) do
    if prompt_terminal_reply?(reply) do
      if timer, do: Process.cancel_timer(timer)
      state = %{state | cancelling_prompt: nil, pending_rpcs: Map.delete(state.pending_rpcs, id)}

      settle_cancellation(state)
    else
      state
    end
  end

  defp handle_rpc_response(%{active_prompt_rpc_id: id} = state, id, reply) do
    cond do
      current_endpoint_lost?(state) -> quarantine_endpoint_loss(state)
      prompt_terminal_reply?(reply) -> settle_rpc_response(state, id, reply)
      true -> state
    end
  end

  defp handle_rpc_response(state, id, reply), do: settle_rpc_response(state, id, reply)

  @spec settle_rpc_response(state(), Protocol.rpc_id(), {:ok, map()} | {:error, map()}) :: state()
  defp settle_rpc_response(state, id, reply) do
    {entry, pending} = Map.pop(state.pending_rpcs, id)
    state = %{state | pending_rpcs: pending}

    case {entry, reply} do
      {{:init, _from}, {:ok, result}} ->
        capabilities = Map.get(result, "agentCapabilities", %{})
        state = %{state | capabilities: capabilities}
        start_or_resume_session(state)

      {{:init, _from}, {:error, err}} when restoring_saved_session?(state) ->
        refuse_restore_rpc(state, err)

      {{:init, _from}, {:error, err}} ->
        {kind, message} = classify_rpc_error(err)
        block_session(state, kind, message)

      {{:session_new, _from}, {:ok, %{"sessionId" => sid} = result}}
      when is_binary(sid) and sid != "" ->
        on_session_created(state, result)

      {{:session_new, _from}, {:ok, _malformed}} when restoring_saved_session?(state) ->
        refuse_session_restore(state, "Antigravity did not return a replacement session ID.")

      {{:session_new, _from}, {:ok, _malformed}} ->
        block_session(
          state,
          :request_admission_refused,
          "Antigravity did not return a session ID. No new prompt was sent."
        )

      {{:session_new, _from}, {:error, err}} when restoring_saved_session?(state) ->
        refuse_restore_rpc(state, err)

      {{:session_new, _from}, {:error, err}} ->
        {kind, message} = classify_rpc_error(err)
        block_session(state, kind, message)

      {{:session_resume, target_id, _method}, {:ok, result}} ->
        finish_session_resume(state, target_id, result, "resuming")

      {{:session_resume, target_id, method}, {:error, err}} ->
        handle_resume_error(state, target_id, method, err)

      {{:session_fork, from, server}, {:ok, result}} ->
        state = retire_mcp_server(state)
        state = on_session_created(%{state | mcp_server: server}, result)
        GenServer.reply(from, {:ok, state.acp_session_id})
        state

      {{:session_fork, from, endpoint}, {:error, err}} ->
        if endpoint, do: MCPServer.retire(elem(endpoint, 0))
        GenServer.reply(from, {:error, format_rpc_error(err)})
        schedule_idle_timer(state)

      {{:prompt, req_id}, {:ok, result}} ->
        finish_prompt_turn(state, req_id, result)

      {{:prompt, req_id}, {:error, err}} ->
        {kind, message} = classify_prompt_rpc_error(err)
        state = if kind == :timeout, do: revoke_prompt_endpoint(state), else: state
        fail_prompt_turn(state, req_id, kind, message)

      {{:session_rebind, target_id}, {:ok, result}} ->
        finish_session_resume(state, target_id, result, "reconnecting")

      {{:session_rebind, _target_id}, {:error, err}} ->
        block_session(
          state,
          :request_admission_refused,
          "Antigravity could not reconnect its IDE tools: #{format_rpc_error(err)}. No new prompt was sent."
        )

      {{:config_option, from, config_id, value, reply_value}, {:ok, result}} ->
        GenServer.reply(from, reply_value)

        state =
          state
          |> apply_local_config_option(config_id, value)
          |> apply_reported_config(result)
          |> clear_config_failure(config_id)

        dispatch_after_config(state)

      {{:config_option, from, _config_id, _value, _reply_value}, {:error, err}} ->
        GenServer.reply(from, {:error, format_rpc_error(err)})
        dispatch_after_config(state)

      {{:initial_config, config_id, value, _previous}, {:ok, result}} ->
        state
        |> apply_local_config_option(config_id, value)
        |> apply_reported_config(result)
        |> initial_config_settled(config_id)

      {{:initial_config, config_id, value, previous}, {:error, err}} ->
        if restoring_saved_session?(state) and initial_config_unresolved?(err) do
          refuse_restore_rpc(state, err)
        else
          reject_initial_config(state, config_id, value, previous, err)
        end

      {nil, _reply} ->
        state
    end
  end

  @spec start_or_resume_session(state()) :: state()
  defp start_or_resume_session(%{rebind_session_id: sid} = state) when is_binary(sid) do
    # Idle reaping closes the CLI, not the requirement to reattach this exact session.
    rebind_session(state, sid)
  end

  defp start_or_resume_session(state) do
    case state.resume_session_id do
      target_id when is_binary(target_id) and target_id != "" ->
        cond do
          resume_supported?(state) -> restore_session(state, target_id, :resume)
          load_supported?(state) -> restore_session(state, target_id, :load)
          true -> refuse_unsupported_restore(state)
        end

      _none ->
        state = ensure_mcp_server_started(state)

        send_rpc(
          state,
          "session/new",
          Protocol.session_new_params(state.workdir, mcp_servers_for_session(state)),
          {:session_new, nil}
        )
    end
  end

  defp restore_session(state, target_id, method) do
    state = ensure_mcp_server_started(state)
    mcp_servers = mcp_servers_for_session(state)

    case method do
      :resume ->
        send_rpc(
          state,
          "session/resume",
          Protocol.session_resume_params(target_id, state.workdir, mcp_servers),
          {:session_resume, target_id, :resume}
        )

      :load ->
        send_rpc(
          %{state | replaying?: true},
          "session/load",
          Protocol.session_load_params(target_id, state.workdir, mcp_servers),
          {:session_resume, target_id, :load}
        )
    end
  end

  @spec finish_session_resume(state(), String.t(), map(), String.t()) :: state()
  defp finish_session_resume(state, target_id, result, action) do
    case Map.get(result, "sessionId", target_id) do
      ^target_id ->
        on_session_created(
          %{state | replaying?: false},
          Map.put_new(result, "sessionId", target_id)
        )

      _other ->
        block_session(
          state,
          :request_admission_refused,
          "Antigravity returned another session while #{action}. No new prompt was sent."
        )
    end
  end

  @spec handle_resume_error(state(), String.t(), :resume | :load, map()) :: state()
  defp handle_resume_error(state, target_id, method, err) do
    {status, data_code} = rpc_error_indicators(err)

    missing? =
      match?(%{"code" => -32_603, "message" => "Session not found"}, err) and
        status in [nil, 404, "NOT_FOUND"] and data_code in [nil, 404, "NOT_FOUND"]

    method_not_found? =
      match?(%{"code" => -32_601}, err) and
        status in [nil, "UNIMPLEMENTED"] and data_code in [nil, "UNIMPLEMENTED"]

    cond do
      method == :resume and (method_not_found? or missing?) and load_supported?(state) ->
        state |> retire_mcp_server() |> restore_session(target_id, :load)

      missing? ->
        fallback_to_new_session(state, target_id, err)

      method_not_found? ->
        refuse_unsupported_restore(state)

      true ->
        refuse_restore_rpc(state, err)
    end
  end

  defp refuse_unsupported_restore(state) do
    refuse_session_restore(
      state,
      "This version of agy does not support restoring the saved chat.",
      "Update agy to a version that supports session resume or load, then retry this chat."
    )
  end

  defp refuse_restore_rpc(state, err) do
    {_kind, detail} = classify_rpc_error(err)
    refuse_session_restore(state, "Antigravity could not restore the saved chat (#{detail}).")
  end

  defp refuse_session_restore(state, reason, action \\ "Resolve the error and retry this chat.") do
    message =
      "#{reason} The chat is still linked to its saved session. No new prompt was sent. #{action}"

    # No prompt reached this subprocess. Let the next request retry setup with the same ID.
    state
    |> cancel_session_setup()
    |> retire_subprocess()
    |> fail_active_request(:request_admission_refused, message)
  end

  @spec fallback_to_new_session(state(), String.t(), map()) :: state()
  defp fallback_to_new_session(state, target_id, err) do
    state = state |> retire_mcp_server() |> ensure_mcp_server_started()
    state = %{state | replaying?: false}

    emit(state, state.active_request_id || "system", %Event.SystemMessage{
      message:
        "Could not resume Antigravity session #{target_id} (#{format_rpc_error(err)}); starting a new session.",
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

    state = %{
      state
      | acp_session_id: session_id,
        models: models,
        catalog: catalog,
        config_failures: %{},
        current_model: requested_model || acp_current_model,
        thinking_level: requested_level || acp_thinking_level,
        thinking_options: thinking_options
    }

    # A restored or replacement ID stays provisional until initial configuration settles.
    state = if restoring_saved_session?(state), do: state, else: remember_session(state)

    # The model first, then its level, so the session ends on the pair Minga asked for.
    state
    |> send_initial_config("model", requested_model, acp_current_model)
    |> send_initial_config("thought_level", requested_level, acp_thinking_level)
    |> finish_session_setup()
  end

  defp remember_session(%{acp_session_id: session_id} = state) do
    if is_binary(state.minga_session_id) and state.minga_session_id != "" do
      _ = SessionMap.put(state.minga_session_id, session_id, state.session_store_opts)
    end

    %{state | last_acp_session_id: session_id, resume_session_id: nil}
  end

  # Only start a prompt after session setup and any previous prompt have both settled.
  @spec dispatch_queued_prompt(state()) :: state()
  defp dispatch_queued_prompt(
         %{
           cancelling_prompt: nil,
           setup_timer: nil,
           rebind_session_id: sid,
           queued_prompt: {_, _}
         } = state
       )
       when is_binary(sid) do
    rebind_session(state, sid)
  end

  defp dispatch_queued_prompt(
         %{acp_session_id: sid, setup_timer: nil, cancelling_prompt: nil} = state
       )
       when is_binary(sid) do
    case state.queued_prompt do
      {req_id, blocks} ->
        if current_endpoint_lost?(state) do
          quarantine_endpoint_loss(state)
        else
          dispatch_prompt(%{state | queued_prompt: nil}, req_id, blocks)
        end

      nil ->
        schedule_idle_timer(state)
    end
  end

  defp dispatch_queued_prompt(state), do: state

  @spec handle_session_update(state(), map()) :: state()
  defp handle_session_update(
         %{acp_session_id: sid, replaying?: false} = state,
         %{"sessionId" => sid} = params
       )
       when is_binary(sid) do
    case Protocol.decode_session_update(params) do
      {:available_commands, commands} ->
        %{state | commands: commands}

      :ignored ->
        state

      {:session_info, _info} ->
        state

      update when state.active_prompt_rpc_id != nil ->
        state
        |> handle_prompt_update(state.active_request_id, update)
        |> refresh_prompt_timer()

      _other ->
        state
    end
  end

  defp handle_session_update(state, _params), do: state

  @spec handle_prompt_update(state(), String.t(), Protocol.update_event()) :: state()
  defp handle_prompt_update(state, req_id, update) do
    case update do
      {:text_delta, text} ->
        emit(state, req_id, %Event.TextDelta{delta: text})
        state

      {:thinking_delta, text} ->
        emit(state, req_id, %Event.ThinkingDelta{delta: text})
        state

      {:tool_start, call_id, name, args} ->
        emit(state, req_id, %Event.ToolStart{tool_call_id: call_id, name: name, args: args})

        %{
          state
          | tool_outputs: Map.delete(state.tool_outputs, call_id),
            active_tools: record_active_tool(state.active_tools, call_id, name)
        }

      {:tool_update, call_id, name, output} when output != "" ->
        emit(state, req_id, %Event.ToolUpdate{
          tool_call_id: call_id,
          name: name,
          partial_result: output
        })

        %{state | tool_outputs: Map.put(state.tool_outputs, call_id, output)}

      {:tool_end, call_id, name, status, output, is_error} ->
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

      {:context_usage, used, size} ->
        emit(state, req_id, %Event.ContextUsage{
          estimated_tokens: used,
          reported_tokens: used,
          context_limit: size || state.context_limit,
          estimation_method: :reported
        })

        %{state | context_limit: size || state.context_limit}

      _other ->
        state
    end
  end

  @spec handle_permission_request(state(), Protocol.rpc_id(), map()) :: state()
  defp handle_permission_request(
         %{acp_session_id: sid, active_request_id: req_id, active_prompt_rpc_id: prompt_id} =
           state,
         rpc_id,
         %{"sessionId" => sid} = params
       )
       when is_binary(sid) and prompt_id != nil do
    tool_call = Map.get(params, "toolCall", %{})
    call_id = Map.get(tool_call, "toolCallId", "perm_#{rpc_id}")

    if MapSet.member?(state.permission_ids, call_id) do
      reject_duplicate_permission(state, rpc_id)
    else
      offer_permission(state, req_id, rpc_id, call_id, tool_call, Map.get(params, "options", []))
    end
  end

  defp handle_permission_request(state, rpc_id, _params) do
    send_response(state, rpc_id, Protocol.permission_cancelled())
  end

  @spec offer_permission(state(), String.t(), Protocol.rpc_id(), String.t(), map(), [map()]) ::
          state()
  defp offer_permission(state, req_id, rpc_id, call_id, tool_call, options) do
    name = Map.get(tool_call, "name") || Map.get(tool_call, "title", "tool")
    raw_args = Map.get(tool_call, "args") || Map.get(tool_call, "rawInput") || %{}
    args = Protocol.normalize_tool_args(name, raw_args)
    owner = self()

    offer =
      spawn_link(fn ->
        receive do
          {:tool_approval_response, ^call_id, decision} ->
            send(owner, {:permission_decision, self(), decision})
        end
      end)

    emit(state, req_id, %Event.ToolApproval{
      tool_call_id: call_id,
      name: name,
      args: args,
      reply_to: offer,
      working_directory: state.workdir
    })

    state = %{
      state
      | pending_permissions:
          Map.put(state.pending_permissions, offer, {rpc_id, call_id, options}),
        permission_ids: MapSet.put(state.permission_ids, call_id)
    }

    refresh_prompt_timer(state)
  end

  @spec reject_duplicate_permission(state(), Protocol.rpc_id()) :: state()
  defp reject_duplicate_permission(state, rpc_id) do
    state = send_response(state, rpc_id, Protocol.permission_cancelled())

    case Enum.find(state.pending_permissions, fn {_offer, {id, _call, _opts}} -> id == rpc_id end) do
      {offer, _pending} ->
        Process.exit(offer, :shutdown)

        refresh_prompt_timer(%{
          state
          | pending_permissions: Map.delete(state.pending_permissions, offer)
        })

      nil ->
        state
    end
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

          state = %{
            state
            | pending_questions: Map.put(state.pending_questions, call_id, {rpc_id, meta})
          }

          refresh_prompt_timer(state)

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

  defp permission_decision(decision) when decision in [:approve, :approve_session, :approve_turn],
    do: decision

  defp permission_decision(_decision), do: :reject

  @spec cancel_prompt_inputs(state()) :: state()
  defp cancel_prompt_inputs(state) do
    Enum.each(state.pending_questions, fn {_call_id, {rpc_id, _meta}} ->
      send_response(state, rpc_id, %{"action" => "cancel"})
    end)

    Enum.each(state.pending_permissions, fn {offer, {rpc_id, _call_id, _options}} ->
      Process.exit(offer, :shutdown)
      send_response(state, rpc_id, Protocol.permission_cancelled())
    end)

    %{state | pending_questions: %{}, pending_permissions: %{}}
  end

  @spec finish_prompt_turn(state(), String.t(), map()) :: state()
  defp finish_prompt_turn(state, req_id, result) do
    set_help_request(state, nil)

    state =
      state
      |> cancel_prompt_inputs()
      |> settle_active_tools(
        req_id,
        "Turn ended before the provider reported this tool's completion."
      )

    usage = parse_usage(Map.get(result, "usage"))
    emit(state, req_id, %Event.AgentEnd{usage: usage})

    %{state | token_usage: usage || state.token_usage}
    |> clear_active_prompt()
    |> schedule_idle_timer()
  end

  @spec fail_prompt_turn(state(), String.t(), prompt_error_kind(), String.t()) :: state()
  defp fail_prompt_turn(state, req_id, kind, message) do
    set_help_request(state, nil)

    state =
      state
      |> cancel_prompt_inputs()
      |> settle_active_tools(
        req_id,
        "Turn failed before the provider reported this tool's completion: #{message}"
      )

    # ACP owns the prompt and tool execution. A timeout never authorizes replay or Continue.
    event = %Event.Error{message: message, kind: kind, provider: "antigravity", recovery: nil}
    emit(state, req_id, host_error_event(state, event))

    emit(state, req_id, %Event.AgentEnd{usage: nil})

    state
    |> clear_active_prompt()
    |> schedule_idle_timer()
  end

  @spec clear_active_prompt(state()) :: state()
  defp clear_active_prompt(state) do
    state = cancel_prompt_timer(state)

    %{
      state
      | active_request_id: nil,
        active_prompt_rpc_id: nil,
        queued_prompt: nil,
        help_pending?: false,
        permission_ids: MapSet.new(),
        denied_tool_calls: %{},
        tool_outputs: %{},
        active_tools: []
    }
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

  @spec fail_active_request(state(), prompt_error_kind(), String.t()) :: state()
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
    set_help_request(state, req_id, rpc_id)
    state = send_rpc(state, "session/prompt", params, {:prompt, req_id})
    refresh_prompt_timer(%{state | active_request_id: req_id, active_prompt_rpc_id: rpc_id})
  end

  @spec set_acp_config(state(), String.t(), String.t(), GenServer.from(), term()) ::
          {:reply, :ok | {:error, term()}, state()} | {:noreply, state()}
  defp set_acp_config(state, _config_id, _value, _from, _reply_value)
       when state.cancelling_prompt != nil or state.rebind_session_id != nil or
              state.blocked_reason != nil,
       do: {:reply, {:error, :session_not_ready}, state}

  defp set_acp_config(%{acp_session_id: nil} = state, config_id, value, _from, reply_value) do
    state =
      state |> apply_local_config_option(config_id, value) |> clear_config_failure(config_id)

    {:reply, reply_value, state}
  end

  defp set_acp_config(%{setup_timer: timer} = state, _config_id, _value, _from, _reply_value)
       when timer != nil do
    {:reply, {:error, :session_not_ready}, state}
  end

  defp set_acp_config(state, config_id, value, from, reply_value) do
    params = Protocol.set_config_option_params(state.acp_session_id, config_id, value)
    state = if state.active_prompt_rpc_id == nil, do: begin_session_setup(state), else: state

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

  @spec dispatch_after_config(state()) :: state()
  defp dispatch_after_config(state) do
    if state.cancelling_prompt == nil and state.retiring_endpoint == nil and
         state.rebind_session_id == nil do
      finish_session_setup(state)
    else
      state
    end
  end

  # A write failure or deadline leaves it unknown whether agy applied the change.
  defp initial_config_unresolved?(%{"code" => code, "message" => message} = err)
       when is_integer(code) and is_binary(message) do
    {status, data_code} = rpc_error_indicators(err)

    code in [408, 504] or status in [408, 504, "DEADLINE_EXCEEDED"] or
      data_code in [408, 504, "DEADLINE_EXCEEDED"] or
      response_timeout_message?(String.downcase(message))
  end

  defp initial_config_unresolved?(_err), do: true

  # A definite rejection keeps the session usable once Minga picks a config agy accepts.
  defp reject_initial_config(state, config_id, value, previous, err) do
    message =
      "Antigravity could not switch #{config_label(config_id)} to #{value}: " <>
        "#{format_rpc_error(err)}. Choose another model or thinking level."

    %{state | config_failures: Map.put(state.config_failures, config_id, message)}
    |> apply_current_config_option(config_id, previous)
    |> initial_config_settled(config_id)
  end

  @spec initial_config_settled(state(), String.t()) :: state()
  defp initial_config_settled(state, config_id) do
    %{state | initial_pending: Map.delete(state.initial_pending, config_id)}
    |> finish_session_setup()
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
          {:ok, track_rpc(begin_session_setup(state), id, {:session_new, nil})}

        {:error, _reason} = error ->
          retire_mcp_server(state)
          error
      end
    end
  end

  defp start_fresh_session(state), do: ensure_subprocess_started(state)

  @spec send_rpc(state(), String.t(), map(), pending_rpc()) :: state()
  defp send_rpc(%{port: port, next_id: id} = state, method, params, pending) when is_port(port) do
    case safe_port_command(port, Protocol.encode_request(id, method, params)) do
      :ok -> :ok
      {:error, reason} -> send(self(), {:acp_write_failed, id, reason})
    end

    track_rpc(state, id, pending)
  end

  @spec track_rpc(state(), pos_integer(), pending_rpc()) :: state()
  defp track_rpc(state, id, pending) do
    %{state | next_id: id + 1, pending_rpcs: Map.put(state.pending_rpcs, id, pending)}
  end

  @spec begin_prompt_cancellation(state()) :: state()
  defp begin_prompt_cancellation(%{active_prompt_rpc_id: nil} = state), do: state

  defp begin_prompt_cancellation(%{active_prompt_rpc_id: id} = state) do
    state = revoke_prompt_endpoint(state)
    send_session_cancel(state)

    # Session updates name the session, not the prompt RPC. Fence it until this exact prompt ends.
    timer = :erlang.start_timer(@cancel_grace_ms, self(), {:prompt_cancel, id})
    %{state | cancelling_prompt: {id, timer}}
  end

  @spec send_session_cancel(state()) :: :ok | :not_sent | {:error, :port_closed | :port_busy}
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

  @spec safe_port_command(port(), iodata()) :: :ok | {:error, :port_closed | :port_busy}
  defp safe_port_command(port, data) do
    if Port.command(port, data, [:nosuspend]), do: :ok, else: {:error, :port_busy}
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
            prompt_timeout_ms:
              Minga.Config.get_extension_option(:minga_antigravity, :prompt_timeout_ms),
            ide_mcp: Minga.Config.get_extension_option(:minga_antigravity, :ide_mcp)
          ]
        else
          []
        end
      end

    Keyword.merge(
      base,
      Keyword.take(opts, [:idle_timeout_ms, :prompt_timeout_ms, :ide_mcp, :model])
    )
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
            capabilities: %{},
            resume_session_id: state.resume_session_id || state.last_acp_session_id
        }

        init_params =
          Protocol.initialize_params(elicitation?: question_events_supported?(state))

        state = send_rpc(begin_session_setup(state), "initialize", init_params, {:init, nil})
        {:ok, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp prompt_terminal_reply?({:ok, %{"stopReason" => reason}}),
    do: reason in ["cancelled", "end_turn", "max_tokens", "max_turn_requests", "refusal"]

  defp prompt_terminal_reply?({:error, %{"code" => code, "message" => message}}),
    do: is_integer(code) and is_binary(message)

  defp prompt_terminal_reply?(_reply), do: false

  defp refuse_prompt(state, req_id, reason) do
    emit(state, req_id, %Event.AgentStart{})
    fail_prompt_turn(state, req_id, :request_admission_refused, reason)
  end

  defp begin_session_setup(state) do
    timer = :erlang.start_timer(state.setup_timeout_ms, self(), :session_setup)
    %{state | setup_timer: timer}
  end

  defp cancel_session_setup(%{setup_timer: nil} = state), do: state

  defp cancel_session_setup(%{setup_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | setup_timer: nil}
  end

  defp finish_session_setup(%{initial_pending: pending, rebind_session_id: sid} = state)
       when map_size(pending) == 0 and is_binary(sid) do
    case state.mcp_server do
      {pid, _gate} ->
        if Process.alive?(pid) do
          %{state | rebind_session_id: nil} |> cancel_session_setup() |> dispatch_queued_prompt()
        else
          fail_rebind_endpoint(state)
        end

      nil ->
        fail_rebind_endpoint(state)
    end
  end

  defp finish_session_setup(%{initial_pending: pending} = state)
       when map_size(pending) == 0 and restoring_saved_session?(state) do
    if current_endpoint_lost?(state) do
      quarantine_endpoint_loss(state)
    else
      state |> remember_session() |> cancel_session_setup() |> dispatch_queued_prompt()
    end
  end

  defp finish_session_setup(%{initial_pending: pending} = state) when map_size(pending) == 0 do
    state |> cancel_session_setup() |> dispatch_queued_prompt()
  end

  defp finish_session_setup(state), do: state

  @spec current_endpoint_lost?(state()) :: boolean()
  defp current_endpoint_lost?(%{mcp_server: {pid, _gate}}), do: not Process.alive?(pid)
  defp current_endpoint_lost?(_state), do: false

  @spec refuse_setup_after_endpoint_loss(state()) :: {:reply, {:error, String.t()}, state()}
  defp refuse_setup_after_endpoint_loss(state) do
    state = quarantine_endpoint_loss(state)
    {:reply, {:error, state.blocked_reason}, state}
  end

  @spec quarantine_endpoint_loss(state()) :: state()
  defp quarantine_endpoint_loss(state) do
    state = %{state | mcp_server: nil, help_pending?: false}

    cond do
      is_binary(state.rebind_session_id) ->
        fail_rebind_endpoint(state)

      restoring_saved_session?(state) ->
        refuse_session_restore(state, "Antigravity's IDE tool endpoint exited during setup.")

      state.active_prompt_rpc_id != nil ->
        block_session(
          state,
          :provider_error,
          "Antigravity's IDE tool endpoint exited unexpectedly during the prompt. Review any unfinished tool calls before opening another session."
        )

      true ->
        block_session(
          state,
          :request_admission_refused,
          "Antigravity's IDE tool endpoint exited unexpectedly. No new prompt was sent."
        )
    end
  end

  defp fail_rebind_endpoint(state) do
    block_session(
      state,
      :request_admission_refused,
      "Antigravity's replacement IDE tool endpoint stopped during setup. No new prompt was sent."
    )
  end

  defp block_session(state, kind, reason) do
    state =
      state
      |> revoke_prompt_endpoint()
      |> cancel_session_setup()
      |> retire_pending_session_rpcs()
      |> reply_to_reset({:error, reason})

    %{state | pending_rpcs: %{}, blocked_reason: reason}
    |> fail_active_request(kind, reason)
  end

  defp settle_cancellation(state)
       when state.retiring_endpoint != nil or state.cancelling_prompt != nil or
              state.blocked_reason != nil,
       do: state

  defp settle_cancellation(%{reset_from: from} = state) when from != nil do
    {reply, state} = reset_session(state)
    reply_to_reset(state, reply)
  end

  defp settle_cancellation(state), do: dispatch_queued_prompt(state)

  defp rebind_session(state, sid) do
    method =
      cond do
        resume_supported?(state) -> "session/resume"
        load_supported?(state) -> "session/load"
        true -> nil
      end

    if method do
      state = ensure_mcp_server_started(state)

      case mcp_servers_for_session(state) do
        [_endpoint] = endpoints ->
          params = Protocol.session_resume_params(sid, state.workdir, endpoints)

          state = if state.setup_timer == nil, do: begin_session_setup(state), else: state
          state = %{state | replaying?: method == "session/load"}
          send_rpc(state, method, params, {:session_rebind, sid})

        [] ->
          block_session(
            state,
            :request_admission_refused,
            "Antigravity could not open a fresh IDE tools endpoint. No new prompt was sent."
          )
      end
    else
      block_session(
        state,
        :request_admission_refused,
        "Antigravity does not support reconnecting this session with a fresh IDE tools endpoint. No new prompt was sent."
      )
    end
  end

  defp reset_session(state) do
    state =
      state
      |> cancel_prompt_inputs()
      |> retire_mcp_server()
      |> retire_pending_session_rpcs()
      |> clear_active_prompt()

    state = %{
      state
      | acp_session_id: nil,
        resume_session_id: nil,
        last_acp_session_id: nil,
        rebind_session_id: nil,
        replaying?: false,
        initial_pending: %{},
        token_usage: nil
    }

    case start_fresh_session(state) do
      {:ok, state} -> {:ok, state}
      {:error, reason} -> {{:error, reason}, state}
    end
  end

  defp reply_to_reset(%{reset_from: nil} = state, _reply), do: state

  defp reply_to_reset(%{reset_from: from} = state, reply) do
    GenServer.reply(from, reply)
    %{state | reset_from: nil}
  end

  @spec retire_subprocess(state()) :: state()
  defp retire_subprocess(state) do
    state = retire_mcp_server(state, :preserve_jobs)
    if is_port(state.port), do: close_port_safely(state.port)
    ensure_os_pid_exited(state.os_pid)
    state = retire_pending_session_rpcs(state)

    %{
      state
      | port: nil,
        os_pid: nil,
        acp_session_id: nil,
        pending_rpcs: %{},
        initial_pending: %{},
        line_buffer: [],
        replaying?: false
    }
  end

  @spec ensure_mcp_server_started(state()) :: state()
  defp ensure_mcp_server_started(%{ide_mcp?: false} = state), do: state
  defp ensure_mcp_server_started(%{mcp_server: {_pid, _gate}} = state), do: state

  defp ensure_mcp_server_started(
         %{capabilities: %{"mcpCapabilities" => %{"http" => true}}} = state
       ) do
    gate = :atomics.new(1, [])

    case MCPServer.start_link(
           revocation: gate,
           prompt_scoped?: true,
           workdir: state.workdir,
           session_pid: state.subscriber,
           backend: state.mcp_backend,
           help_binding: state.help_binding,
           help_module: state.help_module
         ) do
      {:ok, pid} -> %{state | mcp_server: {pid, gate}}
      {:error, _reason} -> state
    end
  end

  defp ensure_mcp_server_started(state), do: state

  @spec retire_mcp_server(state(), :cancel_jobs | :preserve_jobs) :: state()
  defp retire_mcp_server(state, jobs \\ :cancel_jobs)

  defp retire_mcp_server(%{mcp_server: {pid, gate}} = state, jobs) do
    case jobs do
      :preserve_jobs -> MCPServer.revoke(pid, gate)
      :cancel_jobs -> MCPServer.retire(pid)
    end

    update_help_wait(%{state | mcp_server: nil}, false)
  end

  defp retire_mcp_server(state, _jobs), do: state

  defp revoke_prompt_endpoint(%{mcp_server: {pid, gate}} = state) do
    MCPServer.revoke(pid, gate)

    %{
      state
      | mcp_server: nil,
        retiring_endpoint: {pid, :draining},
        rebind_session_id: state.acp_session_id,
        help_pending?: false
    }
    |> cancel_session_setup()
    |> begin_session_setup()
  end

  defp revoke_prompt_endpoint(state), do: state

  @spec retire_pending_session_rpcs(state()) :: state()
  defp retire_pending_session_rpcs(state) do
    pending_rpcs =
      Map.reject(state.pending_rpcs, fn
        {_id, {:session_fork, from, endpoint}} ->
          if endpoint, do: MCPServer.retire(elem(endpoint, 0))
          GenServer.reply(from, {:error, :session_replaced})
          true

        {_id, {:session_new, _from}} ->
          true

        {_id, {:session_resume, _sid, _method}} ->
          true

        {_id, {:prompt, _req_id}} ->
          true

        {_id, {:initial_config, _config_id, _value, _previous}} ->
          true

        {_id, {:config_option, from, _config_id, _value, _reply_value}} ->
          GenServer.reply(from, {:error, :session_replaced})
          true

        {_id, _rpc} ->
          false
      end)

    %{state | pending_rpcs: pending_rpcs}
  end

  @spec set_help_request(state(), String.t() | nil, Protocol.rpc_id() | nil) :: :ok
  defp set_help_request(state, request_id, rpc_id \\ nil)

  defp set_help_request(%{mcp_server: {pid, _gate}}, request_id, rpc_id),
    do: MCPServer.set_request(pid, request_id, rpc_id)

  defp set_help_request(_state, _request_id, _rpc_id), do: :ok

  @spec update_help_wait(state(), boolean()) :: state()
  defp update_help_wait(%{help_pending?: pending?} = state, pending?), do: state

  defp update_help_wait(state, pending?) do
    refresh_prompt_timer(%{state | help_pending?: pending?})
  end

  @spec mcp_servers_for_session(state()) :: [map()]
  defp mcp_servers_for_session(%{capabilities: caps, mcp_server: {pid, _gate}}) do
    if get_in(caps, ["mcpCapabilities", "http"]) == true do
      %{url: url, token: token} = MCPServer.endpoint(pid)
      [Protocol.http_mcp_server("minga-ide", url, token)]
    else
      []
    end
  end

  defp mcp_servers_for_session(_state), do: []

  @spec refresh_prompt_timer(state()) :: state()
  defp refresh_prompt_timer(
         %{
           active_prompt_rpc_id: id,
           prompt_timeout_ms: ms,
           pending_questions: questions,
           pending_permissions: permissions,
           help_pending?: false
         } = state
       )
       when id != nil and ms > 0 and map_size(questions) == 0 and map_size(permissions) == 0 do
    deadline = System.monotonic_time(:millisecond) + ms

    # Progress extends the deadline without creating a new timer for every streamed chunk.
    timer =
      case state.prompt_timer do
        {timer, _deadline} -> timer
        nil -> :erlang.start_timer(ms, self(), {:prompt_response, id})
      end

    %{state | prompt_timer: {timer, deadline}}
  end

  defp refresh_prompt_timer(state), do: cancel_prompt_timer(state)

  @spec cancel_prompt_timer(state()) :: state()
  defp cancel_prompt_timer(%{prompt_timer: nil} = state), do: state

  defp cancel_prompt_timer(%{prompt_timer: {timer, _deadline}} = state) do
    Process.cancel_timer(timer)
    %{state | prompt_timer: nil}
  end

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
           cancelling_prompt: nil,
           setup_timer: nil,
           retiring_endpoint: nil,
           blocked_reason: nil,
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

  @spec timeout_host() :: timeout_host()
  defp timeout_host do
    if Code.ensure_loaded?(Minga.Extension.Supervisor),
      do: {@host_session_module, @host_transcript_module},
      else: :standalone
  end

  @spec typed_timeout_events?(timeout_host()) :: boolean()
  defp typed_timeout_events?(:standalone), do: true

  defp typed_timeout_events?({session, transcript}) do
    # Minga #6709 added partial_answer/1 alongside the guard against replaying external turns.
    # Hosts with only the timeout formatter can still offer to resend an Antigravity prompt.
    Code.ensure_loaded?(transcript) and
      function_exported?(transcript, :partial_answer, 1) and
      Code.ensure_loaded?(session) and
      function_exported?(session, :transcript_error_message, 2) and
      accepts_typed_timeout?(session)
  end

  @spec accepts_typed_timeout?(module()) :: boolean()
  defp accepts_typed_timeout?(session) do
    event = %Event.Error{kind: :timeout, message: "The Antigravity response timed out."}
    is_binary(apply(session, :transcript_error_message, [event, "antigravity"]))
  rescue
    FunctionClauseError -> false
  end

  @spec host_error_event(state(), prompt_error_event()) :: prompt_error_event()
  defp host_error_event(%{typed_timeout_events?: false}, %Event.Error{kind: :timeout} = event) do
    # Older hosts discard :provider_error details and rewrite "timed out" into a network retry hint.
    %{
      event
      | kind: :unknown,
        message:
          "Antigravity did not finish its response before the deadline. Review any unfinished tool calls before sending a follow-up."
    }
  end

  defp host_error_event(_state, event), do: event

  @spec classify_rpc_error(map()) :: {Event.error_kind(), String.t()}
  defp classify_rpc_error(err) do
    message = format_rpc_error(err)
    lower = String.downcase(message)
    code = Map.get(err, "code")
    {status, data_code} = rpc_error_indicators(err)

    auth_message? =
      String.contains?(lower, [
        "not logged in",
        "not signed in",
        "authentication required",
        "unauthenticated",
        "unauthorized",
        "sign in",
        "login required"
      ]) or code == 401 or status in [401, "UNAUTHENTICATED"] or
        data_code in [401, "UNAUTHENTICATED"] or
        (code == -32000 and String.contains?(lower, "auth"))

    if auth_message? do
      {:auth_failed, "Antigravity CLI is not signed in. Run: agy"}
    else
      {:provider_error, message}
    end
  end

  @spec classify_prompt_rpc_error(map()) :: {prompt_error_kind(), String.t()}
  defp classify_prompt_rpc_error(err) do
    case classify_rpc_error(err) do
      {:provider_error, message} -> classify_prompt_failure(err, message)
      auth_failure -> auth_failure
    end
  end

  @spec classify_prompt_failure(map(), String.t()) :: {prompt_error_kind(), String.t()}
  defp classify_prompt_failure(err, message) do
    code = err["code"]
    status = rpc_error_status(err)
    lower = String.downcase(message)

    cond do
      code == 429 or status in [429, "RESOURCE_EXHAUSTED", "USAGE_LIMIT_REACHED"] or
          String.contains?(lower, [
            "usage limit",
            "usage_limit",
            "quota",
            "daily limit",
            "rate limit",
            "rate_limit",
            "too many requests"
          ]) ->
        # A limit ends the prompt but does not prove that replay is safe.
        {:provider_error, message}

      status in ["CANCELLED", "CANCELED"] or
          String.contains?(lower, ["cancelled", "canceled"]) ->
        {:provider_error, message}

      code in [408, 504] or status in [408, 504, "DEADLINE_EXCEEDED"] or
          response_timeout_message?(lower) ->
        {:timeout, message}

      true ->
        {:provider_error, message}
    end
  end

  @spec rpc_error_indicators(map()) :: {term(), term()}
  defp rpc_error_indicators(%{"data" => data}) when is_map(data),
    do: {data["status"], data["code"]}

  defp rpc_error_indicators(_error), do: {nil, nil}

  @spec rpc_error_status(map()) :: term()
  defp rpc_error_status(err) do
    {status, code} = rpc_error_indicators(err)
    status || code
  end

  @spec response_timeout_message?(String.t()) :: boolean()
  defp response_timeout_message?(message) do
    not Regex.match?(~r/\b(?:tool|permission|approval|elicitation)\b/, message) and
      Regex.match?(~r/\b(?:time[ -]?out|timed out|deadline[ _-]exceeded|etimedout)\b/, message)
  end

  @spec format_rpc_error(map()) :: String.t()
  defp format_rpc_error(%{"message" => message}) when is_binary(message), do: message
  defp format_rpc_error(other), do: inspect(other)
end
