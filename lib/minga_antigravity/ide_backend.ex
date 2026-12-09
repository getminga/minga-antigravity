defmodule MingaAntigravity.IDEBackend do
  @moduledoc """
  Default runtime backend for the Antigravity IDE MCP server.

  Reads live Minga buffers, queries `Minga.Diagnostics`, and manages background jobs through `MingaAgent.Session` and `MingaAgent.Tools.JobOwner`. Never exposes model inference or LLM tools.
  """

  @default_line_count 500
  @max_read_bytes 262_144
  @default_job_timeout_secs 300

  @type context :: %{
          workdir: String.t(),
          session_pid: pid() | nil
        }

  @type buffer_summary :: %{
          path: String.t(),
          name: String.t(),
          filetype: String.t(),
          dirty: boolean(),
          read_only: boolean()
        }

  @type buffer_content :: %{
          path: String.t(),
          open_in_minga: boolean(),
          dirty: boolean(),
          version: non_neg_integer(),
          total_lines: pos_integer(),
          content: String.t(),
          complete: boolean()
        }

  @type diagnostic_entry :: %{
          path: String.t(),
          line: pos_integer(),
          start_line: non_neg_integer(),
          col: non_neg_integer(),
          severity: String.t(),
          message: String.t(),
          source: String.t() | nil,
          code: String.t() | integer() | nil
        }

  @type job_summary :: %{
          id: String.t(),
          command: String.t(),
          cwd: String.t(),
          status: String.t(),
          exit_code: integer() | nil,
          started_at: String.t() | nil,
          finished_at: String.t() | nil
        }

  @doc "Lists open Minga buffers from `Minga.Buffer.Registry`."
  @spec list_buffers(context()) :: {:ok, [buffer_summary()]} | {:error, String.t()}
  def list_buffers(_ctx) do
    if runtime_available?(Minga.Buffer) do
      case Process.whereis(Minga.Buffer.Registry) do
        nil ->
          {:ok, []}

        _pid ->
          entries =
            Registry.select(Minga.Buffer.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])

          buffers =
            entries
            |> Enum.flat_map(fn {key, pid} -> read_listing_info(key, pid) end)
            |> Enum.uniq_by(& &1.path)

          {:ok, buffers}
      end
    else
      {:error, "Minga runtime is not available"}
    end
  end

  @doc "Reads line-bounded content and version metadata from an open Minga buffer."
  @spec read_buffer(context(), String.t(), keyword()) ::
          {:ok, buffer_content()} | {:error, String.t()}
  def read_buffer(ctx, path, opts \\ []) when is_binary(path) and is_list(opts) do
    if runtime_available?(Minga.Buffer) do
      resolved_path = Path.expand(path, ctx.workdir)

      case find_buffer_pid(path, resolved_path) do
        nil ->
          {:error, "Buffer is not open in Minga: #{path}"}

        pid ->
          start_line = max(Keyword.get(opts, :start_line, 0), 0)
          line_count = max(Keyword.get(opts, :line_count, @default_line_count), 1)
          read_open_buffer(pid, resolved_path, start_line, line_count)
      end
    else
      {:error, "Minga runtime is not available"}
    end
  end

  @doc "Queries live LSP diagnostics for a file path or the workspace directory."
  @spec lsp_diagnostics(context(), String.t() | nil) ::
          {:ok, [diagnostic_entry()]} | {:error, String.t()}
  def lsp_diagnostics(ctx, path_or_nil \\ nil) do
    if runtime_available?(Minga.Diagnostics) and runtime_available?(Minga.LSP.SyncServer) do
      case path_or_nil do
        path when is_binary(path) and path != "" ->
          resolved_path = Path.expand(path, ctx.workdir)
          uri = resolve_uri(path, resolved_path)
          diags = apply(Minga.Diagnostics, :for_uri, [uri])
          {:ok, Enum.map(diags, &format_diagnostic(resolved_path, &1))}

        _all ->
          prefix =
            apply(Minga.LSP.SyncServer, :path_to_uri, [ctx.workdir])
            |> String.trim_trailing("/")
            |> Kernel.<>("/")

          pairs = apply(Minga.Diagnostics, :all_for_uri_prefix, [prefix])

          formatted =
            Enum.flat_map(pairs, fn {uri, diags} ->
              file_path = uri_to_path(uri)
              Enum.map(diags, &format_diagnostic(file_path, &1))
            end)

          {:ok, formatted}
      end
    else
      {:error, "Minga diagnostics runtime is not available"}
    end
  end

  @doc "Starts a background shell job or named service tracked by `MingaAgent.Session`."
  @spec start_job(context(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def start_job(%{session_pid: session_pid} = ctx, command, opts \\ [])
      when is_binary(command) and is_list(opts) do
    cond do
      not is_pid(session_pid) ->
        {:error, "No active Minga session"}

      not (runtime_available?(MingaAgent.Session) and
               runtime_available?(MingaAgent.Tools.JobOwner)) ->
        {:error, "Minga job runtime is not available"}

      true ->
        cwd =
          case Keyword.get(opts, :cwd) do
            dir when is_binary(dir) and dir != "" -> Path.expand(dir, ctx.workdir)
            _other -> ctx.workdir
          end

        name =
          case Keyword.get(opts, :name) do
            n when is_binary(n) and n != "" -> n
            _other -> nil
          end

        timeout_secs =
          if name != nil do
            :infinity
          else
            Keyword.get(opts, :timeout_secs) || @default_job_timeout_secs
          end

        spec = %{
          command: command,
          cwd: cwd,
          background?: true,
          timeout_secs: timeout_secs,
          name: name
        }

        case apply(MingaAgent.Session, :admit_job, [session_pid, spec]) do
          {:ok, record, owner} ->
            if is_binary(record.name) and record.name != "" do
              _ = apply(MingaAgent.Tools.JobOwner, :start_service, [owner, record, []])
            else
              _ = apply(MingaAgent.Tools.JobOwner, :start_background, [owner, record, []])
            end

            {:ok,
             %{
               job_id: record.id,
               command: record.command,
               cwd: record.cwd,
               status: "running"
             }}

          {:error, reason} ->
            {:error, "Failed to start job: #{inspect(reason)}"}
        end
    end
  end

  @doc "Lists all retained jobs in the current Minga session."
  @spec list_jobs(context()) :: {:ok, [job_summary()]} | {:error, String.t()}
  def list_jobs(%{session_pid: session_pid}) do
    cond do
      not is_pid(session_pid) ->
        {:error, "No active Minga session"}

      not runtime_available?(MingaAgent.Session) ->
        {:error, "Minga job runtime is not available"}

      true ->
        records = apply(MingaAgent.Session, :jobs, [session_pid])

        summaries =
          Enum.map(records, fn record ->
            %{
              id: record.id,
              command: record.command,
              cwd: record.cwd,
              status: format_job_status(record.status),
              exit_code: extract_exit_code(record.status),
              started_at: format_datetime(record.started_at),
              finished_at: format_datetime(record.finished_at)
            }
          end)

        {:ok, summaries}
    end
  end

  @doc "Returns live or retained output for a job in the current Minga session."
  @spec job_output(context(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def job_output(%{session_pid: session_pid}, job_id) when is_binary(job_id) do
    cond do
      not is_pid(session_pid) ->
        {:error, "No active Minga session"}

      not runtime_available?(MingaAgent.Session) ->
        {:error, "Minga job runtime is not available"}

      true ->
        case apply(MingaAgent.Session, :job, [session_pid, job_id]) do
          {:ok, record} ->
            output =
              if record.status == :running do
                case apply(MingaAgent.Session, :job_live_output, [session_pid, job_id]) do
                  {:ok, live, _summary} when is_binary(live) -> live
                  _other -> record.preview || ""
                end
              else
                record.preview || ""
              end

            {:ok,
             %{
               job_id: record.id,
               status: format_job_status(record.status),
               exit_code: extract_exit_code(record.status),
               output: output
             }}

          {:error, reason} ->
            {:error, "Job not found: #{inspect(reason)}"}
        end
    end
  end

  @doc "Cancels a running job in the current Minga session."
  @spec cancel_job(context(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def cancel_job(%{session_pid: session_pid}, job_id) when is_binary(job_id) do
    cond do
      not is_pid(session_pid) ->
        {:error, "No active Minga session"}

      not runtime_available?(MingaAgent.Session) ->
        {:error, "Minga job runtime is not available"}

      true ->
        case apply(MingaAgent.Session, :cancel_job, [session_pid, job_id]) do
          :ok ->
            {:ok, %{job_id: job_id, status: "cancelled"}}

          {:error, reason} ->
            {:error, "Failed to cancel job #{job_id}: #{inspect(reason)}"}
        end
    end
  end

  @spec runtime_available?(module()) :: boolean()
  defp runtime_available?(module) do
    Code.ensure_loaded?(Minga.Extension.Supervisor) and Code.ensure_loaded?(module)
  end

  @spec read_listing_info(term(), pid()) :: [buffer_summary()]
  defp read_listing_info(key, pid) when is_pid(pid) do
    info = apply(Minga.Buffer, :listing_info, [pid])
    path = info.file_path || fallback_path(key)

    [
      %{
        path: path,
        name: info.name,
        filetype: to_string(info.filetype),
        dirty: info.dirty,
        read_only: info.read_only
      }
    ]
  catch
    :exit, _reason -> []
  end

  defp read_listing_info(_key, _pid), do: []

  @spec fallback_path(term()) :: String.t()
  defp fallback_path(key) when is_binary(key), do: key
  defp fallback_path({_tag, path}) when is_binary(path), do: path
  defp fallback_path(other), do: inspect(other)

  @spec find_buffer_pid(String.t(), String.t()) :: pid() | nil
  defp find_buffer_pid(raw_path, resolved_path) do
    Enum.find_value([resolved_path, raw_path], fn candidate ->
      case apply(Minga.Buffer, :pid_for_file, [candidate]) do
        {:ok, pid} when is_pid(pid) ->
          pid

        _other ->
          case apply(Minga.Buffer, :pid_for_path, [candidate]) do
            {:ok, pid} when is_pid(pid) -> pid
            _other -> nil
          end
      end
    end)
  end

  @spec read_open_buffer(pid(), String.t(), non_neg_integer(), pos_integer()) ::
          {:ok, buffer_content()} | {:error, String.t()}
  defp read_open_buffer(pid, path, start_line, line_count) do
    {content, _selected_count, total_lines, version, complete?} =
      apply(Minga.Buffer, :content_on_lines_with_version, [
        pid,
        start_line,
        line_count,
        @max_read_bytes
      ])

    dirty = apply(Minga.Buffer, :dirty?, [pid])

    {:ok,
     %{
       path: path,
       open_in_minga: true,
       dirty: dirty,
       version: version,
       total_lines: total_lines,
       content: content,
       complete: complete?
     }}
  catch
    :exit, _reason ->
      {:error, "Buffer is no longer available: #{path}"}
  end

  @spec resolve_uri(String.t(), String.t()) :: String.t()
  defp resolve_uri(raw_path, resolved_path) do
    case find_buffer_pid(raw_path, resolved_path) do
      pid when is_pid(pid) -> apply(Minga.LSP.SyncServer, :buffer_uri, [pid])
      _other -> apply(Minga.LSP.SyncServer, :path_to_uri, [resolved_path])
    end
  end

  @spec format_diagnostic(String.t(), map()) :: diagnostic_entry()
  defp format_diagnostic(path, diag) do
    %{
      path: path,
      line: diag.range.start_line + 1,
      start_line: diag.range.start_line,
      col: diag.range.start_col,
      severity: to_string(diag.severity),
      message: diag.message,
      source: diag.source,
      code: diag.code
    }
  end

  @spec uri_to_path(String.t()) :: String.t()
  defp uri_to_path("file://" <> rest), do: URI.decode(rest)
  defp uri_to_path(uri), do: uri

  @spec format_job_status(term()) :: String.t()
  defp format_job_status(:running), do: "running"
  defp format_job_status({:terminal, outcome, _exit_code}), do: to_string(outcome)
  defp format_job_status({:interrupted, reason}), do: "interrupted:#{reason}"
  defp format_job_status(other), do: inspect(other)

  @spec extract_exit_code(term()) :: integer() | nil
  defp extract_exit_code({:terminal, _outcome, exit_code}), do: exit_code
  defp extract_exit_code(_other), do: nil

  @spec format_datetime(DateTime.t() | nil) :: String.t() | nil
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_datetime(_other), do: nil
end
