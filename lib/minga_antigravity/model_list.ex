defmodule MingaAntigravity.ModelList do
  @moduledoc """
  Lists Antigravity's models with `agy models` once the extension has started, so `/model` offers them before Antigravity has been used.

  The extension starts this process under its own supervisor (see `MingaAntigravity.child_spec/1`), after `init/1` has registered the provider. `init/1` here returns at once and the command runs in a task under the process's own task supervisor, so neither Minga's startup, a config reload, the extension's `init/1` nor the `/model` list waits for it. A command that runs longer than `:timeout_ms` is stopped.

  When the command returns models they are reported with `MingaAntigravity.report_models/1`. When it fails, times out or lists nothing, the provider stays usable and its ready label says why, and the list fills in when an ACP session reports its models.
  """

  use GenServer

  require Logger

  @default_timeout_ms 15_000
  # How long a timed-out listing has to stop its `agy` process before its task is killed outright.
  @shutdown_ms 2_000
  @ready_label "Antigravity CLI (ACP)"

  @typedoc """
  Runs the listing for a binary and returns its output, or an error to show.

  The default runs `<binary> models`; tests pass a function they control.
  """
  @type runner :: (String.t() -> {:ok, String.t()} | {:error, String.t()})

  @typedoc "Where the outcome goes: the models to report, or the reason none were listed."
  @type reporter :: ({:models, [MingaAntigravity.Models.listed()]} | {:failed, String.t()} ->
                       any())

  @typep state :: %{
           binary: String.t(),
           runner: runner(),
           reporter: reporter(),
           timeout_ms: pos_integer(),
           shutdown_ms: non_neg_integer(),
           task_supervisor: pid(),
           task: Task.t() | nil,
           timer: reference() | nil
         }

  @doc "Starts the listing process; it returns before the command runs."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The ready label shown in `/model` when listing failed, naming why."
  @spec failed_label(String.t()) :: String.t()
  def failed_label(reason), do: "#{@ready_label} · models not listed yet: #{reason}"

  @impl GenServer
  @spec init(keyword()) :: {:ok, state(), {:continue, :list}}
  def init(opts) do
    {:ok, task_supervisor} = Task.Supervisor.start_link()

    state = %{
      binary: Keyword.get(opts, :binary, "agy"),
      runner: Keyword.get(opts, :runner, &run_agy_models/1),
      shutdown_ms: Keyword.get(opts, :shutdown_ms, @shutdown_ms),
      reporter: Keyword.get(opts, :reporter, &report/1),
      timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms),
      task_supervisor: task_supervisor,
      task: nil,
      timer: nil
    }

    {:ok, state, {:continue, :list}}
  end

  @impl GenServer
  def handle_continue(:list, state) do
    runner = state.runner
    binary = state.binary
    task = Task.Supervisor.async_nolink(state.task_supervisor, fn -> runner.(binary) end)
    timer = Process.send_after(self(), {:timeout, task.ref}, state.timeout_ms)
    {:noreply, %{state | task: task, timer: timer}}
  end

  @impl GenServer
  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    cancel_timer(state.timer)
    finish(state, outcome(result))
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    cancel_timer(state.timer)
    finish(state, {:failed, "agy models stopped: #{inspect(reason)}"})
  end

  # Stopping the task stops the `agy` process it runs: the default runner traps the exit, kills its
  # OS process and returns, within `:shutdown_ms`.
  def handle_info({:timeout, ref}, %{task: %Task{ref: ref} = task} = state) do
    _ = Task.shutdown(task, state.shutdown_ms)
    finish(state, {:failed, "agy models did not answer in #{state.timeout_ms} ms"})
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec finish(state(), {:models, [map()]} | {:failed, String.t()}) :: {:noreply, state()}
  defp finish(state, outcome) do
    state.reporter.(outcome)
    {:noreply, %{state | task: nil, timer: nil}}
  end

  @spec outcome({:ok, String.t()} | {:error, String.t()} | term()) ::
          {:models, [map()]} | {:failed, String.t()}
  defp outcome({:ok, output}) when is_binary(output) do
    case MingaAntigravity.Models.parse_listing(output) do
      [] -> {:failed, "agy models listed none (is agy signed in? Run: agy)"}
      models -> {:models, models}
    end
  end

  defp outcome({:error, reason}) when is_binary(reason), do: {:failed, reason}
  defp outcome(other), do: {:failed, "agy models failed: #{inspect(other)}"}

  @spec cancel_timer(reference() | nil) :: :ok
  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) do
    _ = Process.cancel_timer(timer)
    :ok
  end

  # Runs `<binary> models` in the calling task. The task traps exits, so stopping it on a timeout
  # kills the OS process instead of leaving it running after its port closes.
  @spec run_agy_models(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp run_agy_models(binary) do
    Process.flag(:trap_exit, true)

    case System.find_executable(binary) do
      nil ->
        {:error, "#{binary} was not found on PATH"}

      executable ->
        port =
          Port.open({:spawn_executable, executable}, [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: ["models"]
          ])

        {:os_pid, os_pid} = Port.info(port, :os_pid)
        collect(port, os_pid, [])
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  @spec collect(port(), non_neg_integer(), iodata()) :: {:ok, String.t()} | {:error, String.t()}
  defp collect(port, os_pid, output) do
    receive do
      {^port, {:data, data}} ->
        collect(port, os_pid, [output, data])

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(output)}

      {^port, {:exit_status, status}} ->
        {:error, "agy models exited with #{status}: #{last_line(IO.iodata_to_binary(output))}"}

      {:EXIT, _from, reason} ->
        _ = System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
        exit(reason)
    end
  end

  @spec last_line(String.t()) :: String.t()
  defp last_line(output) do
    output |> String.split("\n", trim: true) |> List.last() |> Kernel.||("") |> String.trim()
  end

  # Reports through the provider's reporter. A failure keeps the provider ready, since a session can
  # still start and list its models, and names the reason in its ready label.
  @spec report({:models, [map()]} | {:failed, String.t()}) :: :ok
  defp report({:models, models}), do: MingaAntigravity.report_models(models)

  defp report({:failed, reason}) do
    Logger.warning("[minga_antigravity] #{reason}")
    MingaAntigravity.report_ready(failed_label(reason))
  end
end
