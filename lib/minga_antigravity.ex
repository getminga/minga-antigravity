defmodule MingaAntigravity do
  @moduledoc """
  Minga extension that connects Google Antigravity CLI (`agy acp`) as an external agent provider.

  Registers `"antigravity"` via `Minga.Extension.Providers.register/2` so users can select Antigravity from `/model` and run conversations on their local `agy` login.
  """

  use Minga.Extension

  @provider_id "antigravity"
  @display_name "Antigravity"

  option(:binary, :string,
    default: "agy",
    description: "Path or executable name for the Antigravity CLI binary"
  )

  option(:model, :string_or_nil,
    default: nil,
    description: "Optional default model slug passed to agy acp (for example gemini-4-neon-high)"
  )

  option(:mode, :string_or_nil,
    default: nil,
    description: "Optional initial ACP execution mode (default, accept-edits, auto, plan)"
  )

  option(:agent, :string_or_nil,
    default: nil,
    description: "Optional custom agy agent name passed via --agent"
  )

  option(:sandbox, :boolean,
    default: false,
    description: "Run agy acp with --sandbox enabled"
  )

  option(:idle_timeout_ms, :non_neg_integer,
    default: 600_000,
    description:
      "Milliseconds of inactivity before reaping the idle agy acp subprocess (0 disables)"
  )

  option(:ide_mcp, :boolean,
    default: true,
    description:
      "Expose Minga buffers, LSP diagnostics, and background jobs to agy via a local HTTP MCP server"
  )

  command(:antigravity_usage, "Check Antigravity plan quota",
    execute: {MingaAntigravity.Usage, :check_command}
  )

  @impl true
  @spec name() :: atom()
  def name, do: :minga_antigravity

  @impl true
  @spec description() :: String.t()
  def description, do: "Google Antigravity (agy acp) agent provider for Minga"

  @impl true
  @spec version() :: String.t()
  def version, do: "0.1.0"

  @impl true
  @spec init(keyword()) :: {:ok, map()} | {:error, term()}
  def init(config) do
    binary = Keyword.get(config, :binary, "agy")

    status =
      case System.find_executable(binary) do
        nil ->
          {:unavailable, :missing_binary,
           "Antigravity CLI (#{binary}) was not found on PATH. Install agy and sign in with: agy"}

        _path ->
          {:ready, "Antigravity CLI (ACP)"}
      end

    if Code.ensure_loaded?(Minga.Extension.Supervisor) do
      with {:ok, reporter} <-
             Minga.Extension.Providers.register(
               id: @provider_id,
               module: MingaAntigravity.Provider,
               display_name: @display_name,
               capabilities: [:streaming, :tools, :thinking, :model_switching]
             ),
           :ok <- Minga.Extension.Providers.report_status(reporter, status) do
        :persistent_term.put({__MODULE__, :reporter}, reporter)
        {:ok, %{reporter: reporter}}
      end
    else
      {:error, :minga_host_required}
    end
  end

  @doc "Reports normalized ACP `availableModels` to Minga when the host supports `report_models/2`."
  @spec report_models([map()]) :: :ok
  def report_models(available_models) when is_list(available_models) do
    if Code.ensure_loaded?(Minga.Extension.Supervisor) and
         function_exported?(Minga.Extension.Providers, :report_models, 2) do
      case :persistent_term.get({__MODULE__, :reporter}, nil) do
        nil ->
          :ok

        reporter ->
          models =
            Enum.flat_map(available_models, fn
              %{"modelId" => id} = m when is_binary(id) ->
                [%{id: id, name: Map.get(m, "name", id)}]

              %{id: id} = m when is_binary(id) ->
                [%{id: id, name: Map.get(m, :name, id)}]

              _other ->
                []
            end)

          _ = apply(Minga.Extension.Providers, :report_models, [reporter, models])
          :ok
      end
    else
      :ok
    end
  end
end
