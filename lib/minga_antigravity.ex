defmodule MingaAntigravity do
  @moduledoc """
  Minga extension that connects Google Antigravity CLI (`agy acp`) as an external agent provider.

  Registers `"antigravity"` via `Minga.Extension.Providers.register/2` so users can select Antigravity from `/model` and run conversations on their local `agy` login.

  Once the extension is running, `MingaAntigravity.ModelList` lists the models with `agy models` in the background and reports them, so `/model` offers them before Antigravity has been used. Each model is listed once, with the thinking levels it offers (see `MingaAntigravity.Models`).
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
    description:
      "Optional default model passed to agy acp (for example gemini-4-neon, or gemini-4-neon-high for a level)"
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

  option(:prompt_timeout_ms, :non_neg_integer,
    default: 120_000,
    description:
      "Milliseconds without ACP prompt progress before reporting a response timeout (0 disables)"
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

  @doc """
  Starts the extension's processes: the background model listing, when the `agy` binary is on PATH.

  Minga starts this after `init/1`, under the extension's supervisor, and stops it with the extension.
  """
  @impl true
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(config) do
    binary = Keyword.get(config, :binary) || "agy"

    children =
      if System.find_executable(binary),
        do: [{MingaAntigravity.ModelList, binary: binary}],
        else: []

    %{
      id: __MODULE__,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
      type: :supervisor
    }
  end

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
               capabilities: [:streaming, :tools, :thinking, :model_switching, :images]
             ),
           :ok <- Minga.Extension.Providers.report_status(reporter, status) do
        :persistent_term.put({__MODULE__, :reporter}, reporter)
        {:ok, %{reporter: reporter}}
      end
    else
      {:error, :minga_host_required}
    end
  end

  @doc """
  Reports Antigravity's models to Minga, one entry per model with the thinking levels it offers.

  Takes the models as `agy models` lists them (`%{id, name}`) or as ACP `availableModels` maps (`"modelId"`, `"name"`). A host without `report_models/2` is left alone.
  """
  @spec report_models([map()]) :: :ok
  def report_models(models) when is_list(models) do
    entries =
      models
      |> Enum.flat_map(&listed/1)
      |> MingaAntigravity.Models.collapse()

    with_reporter(:report_models, fn reporter ->
      if entries != [],
        do: apply(Minga.Extension.Providers, :report_models, [reporter, entries])
    end)
  end

  @doc "Reports the provider as ready with `label`, such as one that says why no models were listed."
  @spec report_ready(String.t()) :: :ok
  def report_ready(label) when is_binary(label) do
    with_reporter(:report_status, fn reporter ->
      apply(Minga.Extension.Providers, :report_status, [reporter, {:ready, label}])
    end)
  end

  @spec listed(term()) :: [MingaAntigravity.Models.listed()]
  defp listed(%{id: id, name: name}) when is_binary(id) and is_binary(name),
    do: [%{id: id, name: name}]

  defp listed(model) when is_map(model), do: MingaAntigravity.Models.from_acp([model])
  defp listed(_other), do: []

  @spec with_reporter(atom(), (term() -> term())) :: :ok
  defp with_reporter(function, fun) do
    if Code.ensure_loaded?(Minga.Extension.Supervisor) and
         function_exported?(Minga.Extension.Providers, function, 2) do
      case :persistent_term.get({__MODULE__, :reporter}, nil) do
        nil -> :ok
        reporter -> _ = fun.(reporter)
      end
    end

    :ok
  end
end
