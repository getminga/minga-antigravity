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
        {:ok, %{reporter: reporter}}
      end
    else
      {:error, :minga_host_required}
    end
  end
end
