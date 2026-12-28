defmodule MingaAntigravity.Test.HelpHost do
  use GenServer

  # Captured with Minga.Help.Lookup against the Help reference built from the #6415 host BEAMs.
  @external_resource Path.expand("../fixtures/provider_help.json", __DIR__)
  @fixture @external_resource |> File.read!() |> JSON.decode!()
  @approval_timeout 45_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  def descriptor, do: @fixture["descriptor"]
  def answers, do: @fixture["answers"]
  def unavailable, do: @fixture["unavailable"]

  def set_policy(host, policy), do: GenServer.call(host, {:policy, policy})
  def decide(host, worker, decision), do: GenServer.call(host, {:decide, worker, decision})

  def list_for_session(host, binding), do: GenServer.call(host, {:list, binding})

  def call_for_session(host, binding, request_id, "minga_help", arguments) do
    GenServer.call(host, {:lookup, binding, request_id, arguments}, :infinity)
  end

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       owner: opts[:owner],
       binding: opts[:binding],
       policy: opts[:policy] || :allow,
       approval_timeout: opts[:approval_timeout] || @approval_timeout,
       pending: %{}
     }}
  end

  @impl GenServer
  def handle_call({:policy, policy}, _from, state), do: {:reply, :ok, %{state | policy: policy}}

  def handle_call({:list, binding}, _from, %{binding: binding} = state) do
    tools =
      case state.policy do
        policy when policy in [:deny, :empty_allowlist] -> []
        :duplicate -> [descriptor(), descriptor()]
        _permitted -> [descriptor(), %{"name" => "start_session"}]
      end

    {:reply, {:ok, tools}, state}
  end

  def handle_call(
        {:lookup, binding, request_id, args},
        {worker, _tag} = from,
        %{binding: binding} = state
      ) do
    case state.policy do
      :approval ->
        timer = Process.send_after(self(), {:approval_timeout, worker}, state.approval_timeout)
        pending = Map.put(state.pending, worker, {from, args, timer})

        send(
          state.owner,
          {:help_pending, self(), worker, request_id, args, System.monotonic_time(:millisecond)}
        )

        {:noreply, %{state | pending: pending}}

      policy ->
        send(state.owner, {:help_lookup, self(), request_id, args})
        {:reply, lookup(args, policy), state}
    end
  end

  def handle_call({:decide, worker, decision}, _from, state) do
    {{from, args, timer}, pending} = Map.pop!(state.pending, worker)
    Process.cancel_timer(timer)

    reply =
      if decision == :approve, do: lookup(args, state.policy), else: {:error, :approval_rejected}

    GenServer.reply(from, reply)
    {:reply, :ok, %{state | pending: pending}}
  end

  def handle_call(_unbound, _from, state), do: {:reply, {:error, :stale_provider}, state}

  @impl GenServer
  def handle_info({:approval_timeout, worker}, state) do
    case Map.pop(state.pending, worker) do
      {{from, _args, _timer}, pending} ->
        GenServer.reply(from, {:error, :approval_timeout})
        {:noreply, %{state | pending: pending}}

      {nil, _pending} ->
        {:noreply, state}
    end
  end

  def handle_info({:agent_provider_event, _request_id, _event} = event, state) do
    send(state.owner, event)
    {:noreply, state}
  end

  defp lookup(%{"query" => query} = args, policy) when is_binary(query) and map_size(args) == 1 do
    case policy do
      :deny -> {:error, :permission_denied}
      :empty_allowlist -> {:error, :tool_not_permitted}
      :unavailable -> {:ok, unavailable()}
      _permitted -> {:ok, Map.fetch!(answers(), query)}
    end
  end

  defp lookup(_args, _policy), do: {:error, :invalid_arguments}
end
