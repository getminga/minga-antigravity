defmodule MingaAntigravity.MCPServer do
  @moduledoc """
  Localhost Streamable HTTP MCP server exposing Minga IDE context and job tools to `agy acp`.

  Binds `{127, 0, 0, 1}` on an ephemeral port using Erlang `:gen_tcp`, authenticates requests with a per-session 32-byte bearer token, and cancels any tracked background jobs when stopped.
  """

  use GenServer

  alias MingaAntigravity.IDEBackend

  @max_body_bytes 262_144
  @supported_protocol_versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @default_protocol_version "2025-11-25"

  @type endpoint_info :: %{
          url: String.t(),
          token: String.t(),
          port: :inet.port_number()
        }

  @typep state :: %{
           listen_socket: :gen_tcp.socket(),
           port: :inet.port_number(),
           token: String.t(),
           backend: module(),
           ctx: IDEBackend.context(),
           tracked_jobs: MapSet.t(String.t()),
           acceptor_pid: pid()
         }

  @doc "Starts the localhost HTTP MCP server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Returns the localhost endpoint URL, bearer token, and bound TCP port."
  @spec endpoint(GenServer.server()) :: endpoint_info()
  def endpoint(server) do
    GenServer.call(server, :endpoint)
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()} | {:stop, term()}
  def init(opts) do
    Process.flag(:trap_exit, true)
    workdir = Keyword.get(opts, :workdir) || File.cwd!()
    session_pid = Keyword.get(opts, :session_pid)
    backend = Keyword.get(opts, :backend, IDEBackend)
    token = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)

    listen_opts = [
      :binary,
      packet: :raw,
      active: false,
      reuseaddr: true,
      ip: {127, 0, 0, 1}
    ]

    case :gen_tcp.listen(0, listen_opts) do
      {:ok, listen_socket} ->
        {:ok, port} = :inet.port(listen_socket)
        server_pid = self()
        acceptor_pid = spawn_link(fn -> accept_loop(listen_socket, server_pid, token) end)

        {:ok,
         %{
           listen_socket: listen_socket,
           port: port,
           token: token,
           backend: backend,
           ctx: %{workdir: workdir, session_pid: session_pid},
           tracked_jobs: MapSet.new(),
           acceptor_pid: acceptor_pid
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call(:endpoint, _from, state) do
    info = %{
      url: "http://127.0.0.1:#{state.port}/mcp",
      token: state.token,
      port: state.port
    }

    {:reply, info, state}
  end

  def handle_call({:call_tool, name, args}, _from, state) do
    {result, next_state} = dispatch_tool(name, args, state)
    {:reply, result, next_state}
  end

  @impl GenServer
  def handle_info({:EXIT, pid, _reason}, %{acceptor_pid: pid} = state) do
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen_socket)

    Enum.each(state.tracked_jobs, fn job_id ->
      try do
        _ = state.backend.cancel_job(state.ctx, job_id)
      catch
        _, _ -> :ok
      end
    end)

    :ok
  end

  @spec accept_loop(:gen_tcp.socket(), pid(), String.t()) :: no_return() | :ok
  defp accept_loop(listen_socket, server_pid, token) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, socket} ->
        Task.start(fn -> handle_connection(socket, server_pid, token) end)
        accept_loop(listen_socket, server_pid, token)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        :ok
    end
  end

  @spec handle_connection(:gen_tcp.socket(), pid(), String.t()) :: :ok
  defp handle_connection(socket, server_pid, token) do
    case read_http_request(socket) do
      {:ok, method, path, headers, body} ->
        handle_http_request(socket, server_pid, token, method, path, headers, body)

      {:error, :payload_too_large} ->
        send_http_response(socket, 413, "Payload Too Large", "text/plain", "Payload Too Large")

      {:error, _reason} ->
        send_http_response(socket, 400, "Bad Request", "text/plain", "Bad Request")
    end
  after
    :gen_tcp.close(socket)
  end

  @spec handle_http_request(
          :gen_tcp.socket(),
          pid(),
          String.t(),
          String.t(),
          String.t(),
          %{String.t() => String.t()},
          binary()
        ) :: :ok
  defp handle_http_request(socket, server_pid, token, method, path, headers, body) do
    if authorized?(headers, token) do
      route_request(socket, server_pid, method, path, body)
    else
      send_http_response(socket, 401, "Unauthorized", "text/plain", "Unauthorized")
    end
  end

  @spec route_request(:gen_tcp.socket(), pid(), String.t(), String.t(), binary()) :: :ok
  defp route_request(socket, server_pid, "POST", path, body) when path in ["/mcp", "/"] do
    case JSON.decode(body) do
      {:ok, %{"method" => method} = msg} when is_binary(method) ->
        if Map.has_key?(msg, "id") do
          response =
            handle_rpc_request(server_pid, msg["id"], method, Map.get(msg, "params", %{}))

          send_http_response(socket, 200, "OK", "application/json", JSON.encode!(response))
        else
          send_http_response(socket, 202, "Accepted", "application/json", "")
        end

      {:ok, _other} ->
        err = rpc_error(nil, -32_600, "Invalid Request")
        send_http_response(socket, 400, "Bad Request", "application/json", JSON.encode!(err))

      {:error, _reason} ->
        err = rpc_error(nil, -32_700, "Parse error")
        send_http_response(socket, 400, "Bad Request", "application/json", JSON.encode!(err))
    end
  end

  defp route_request(socket, _server_pid, _method, _path, _body) do
    send_http_response(socket, 404, "Not Found", "text/plain", "Not Found")
  end

  @spec handle_rpc_request(pid(), term(), String.t(), map()) :: map()
  defp handle_rpc_request(_server_pid, id, "initialize", params) do
    requested = Map.get(params, "protocolVersion")

    negotiated =
      if requested in @supported_protocol_versions,
        do: requested,
        else: @default_protocol_version

    rpc_result(id, %{
      "protocolVersion" => negotiated,
      "capabilities" => %{"tools" => %{}},
      "serverInfo" => %{"name" => "minga-ide", "version" => "0.1.0"}
    })
  end

  defp handle_rpc_request(_server_pid, id, "ping", _params) do
    rpc_result(id, %{})
  end

  defp handle_rpc_request(_server_pid, id, "server/discover", _params) do
    rpc_result(id, %{})
  end

  defp handle_rpc_request(_server_pid, id, "tools/list", _params) do
    rpc_result(id, %{"tools" => tool_definitions()})
  end

  defp handle_rpc_request(server_pid, id, "tools/call", params) do
    name = Map.get(params, "name", "")
    args = Map.get(params, "arguments", %{})

    case GenServer.call(server_pid, {:call_tool, name, args}, 30_000) do
      {:ok, payload} ->
        rpc_result(id, %{
          "content" => [%{"type" => "text", "text" => JSON.encode!(payload)}]
        })

      {:error, reason} ->
        rpc_result(id, %{
          "content" => [%{"type" => "text", "text" => to_string(reason)}],
          "isError" => true
        })
    end
  end

  defp handle_rpc_request(_server_pid, id, method, _params) do
    rpc_error(id, -32_601, "Method not found: #{method}")
  end

  @spec dispatch_tool(String.t(), map(), state()) ::
          {{:ok, term()} | {:error, String.t()}, state()}
  defp dispatch_tool("minga_list_buffers", _args, state) do
    {state.backend.list_buffers(state.ctx), state}
  end

  defp dispatch_tool("minga_read_buffer", %{"path" => path} = args, state) when is_binary(path) do
    opts =
      []
      |> maybe_put_int(:start_line, args["start_line"])
      |> maybe_put_int(:line_count, args["line_count"])

    {state.backend.read_buffer(state.ctx, path, opts), state}
  end

  defp dispatch_tool("minga_read_buffer", _args, state) do
    {{:error, "Missing required argument: path"}, state}
  end

  defp dispatch_tool("minga_lsp_diagnostics", args, state) do
    path =
      case Map.get(args, "path") do
        p when is_binary(p) and p != "" -> p
        _other -> nil
      end

    {state.backend.lsp_diagnostics(state.ctx, path), state}
  end

  defp dispatch_tool("minga_start_job", %{"command" => command} = args, state)
       when is_binary(command) and command != "" do
    opts =
      []
      |> maybe_put_string(:cwd, args["cwd"])
      |> maybe_put_string(:name, args["name"])
      |> maybe_put_int(:timeout_secs, args["timeout_secs"])

    case state.backend.start_job(state.ctx, command, opts) do
      {:ok, %{job_id: job_id} = res} ->
        {{:ok, res}, %{state | tracked_jobs: MapSet.put(state.tracked_jobs, job_id)}}

      other ->
        {other, state}
    end
  end

  defp dispatch_tool("minga_start_job", _args, state) do
    {{:error, "Missing required argument: command"}, state}
  end

  defp dispatch_tool("minga_list_jobs", _args, state) do
    {state.backend.list_jobs(state.ctx), state}
  end

  defp dispatch_tool("minga_job_output", %{"job_id" => job_id}, state)
       when is_binary(job_id) and job_id != "" do
    {state.backend.job_output(state.ctx, job_id), state}
  end

  defp dispatch_tool("minga_job_output", _args, state) do
    {{:error, "Missing required argument: job_id"}, state}
  end

  defp dispatch_tool("minga_cancel_job", %{"job_id" => job_id}, state)
       when is_binary(job_id) and job_id != "" do
    case state.backend.cancel_job(state.ctx, job_id) do
      {:ok, _res} = ok ->
        {ok, %{state | tracked_jobs: MapSet.delete(state.tracked_jobs, job_id)}}

      other ->
        {other, state}
    end
  end

  defp dispatch_tool("minga_cancel_job", _args, state) do
    {{:error, "Missing required argument: job_id"}, state}
  end

  defp dispatch_tool(name, _args, state) do
    {{:error, "Unknown tool: #{name}"}, state}
  end

  @spec maybe_put_int(keyword(), atom(), term()) :: keyword()
  defp maybe_put_int(opts, key, val) when is_integer(val), do: Keyword.put(opts, key, val)
  defp maybe_put_int(opts, _key, _val), do: opts

  @spec maybe_put_string(keyword(), atom(), term()) :: keyword()
  defp maybe_put_string(opts, key, val) when is_binary(val) and val != "",
    do: Keyword.put(opts, key, val)

  defp maybe_put_string(opts, _key, _val), do: opts

  @spec authorized?(%{String.t() => String.t()}, String.t()) :: boolean()
  defp authorized?(headers, expected_token) do
    case Map.get(headers, "authorization") do
      "Bearer " <> provided ->
        byte_size(provided) == byte_size(expected_token) and
          :crypto.hash_equals(provided, expected_token)

      _other ->
        false
    end
  end

  @spec read_http_request(:gen_tcp.socket()) ::
          {:ok, String.t(), String.t(), %{String.t() => String.t()}, binary()}
          | {:error, term()}
  defp read_http_request(socket) do
    with {:ok, raw_headers, rest} <- read_until_headers_end(socket, <<>>),
         {:ok, method, path, headers} <- parse_headers(raw_headers),
         {:ok, body} <- read_body(socket, headers, rest) do
      {:ok, method, path, headers, body}
    end
  end

  @spec read_until_headers_end(:gen_tcp.socket(), binary()) ::
          {:ok, binary(), binary()} | {:error, term()}
  defp read_until_headers_end(socket, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        <<raw_headers::binary-size(pos), 13, 10, 13, 10, rest::binary>> = acc
        {:ok, raw_headers, rest}

      :nomatch ->
        if byte_size(acc) > 16_384 do
          {:error, :headers_too_large}
        else
          case :gen_tcp.recv(socket, 0, 5_000) do
            {:ok, chunk} -> read_until_headers_end(socket, acc <> chunk)
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  @spec parse_headers(binary()) ::
          {:ok, String.t(), String.t(), %{String.t() => String.t()}} | {:error, term()}
  defp parse_headers(raw_headers) do
    case String.split(raw_headers, "\r\n") do
      [request_line | header_lines] ->
        case String.split(request_line, " ", parts: 3) do
          [method, raw_path, _version] ->
            path = raw_path |> String.split("?", parts: 2) |> hd()

            headers =
              Enum.reduce(header_lines, %{}, fn line, acc ->
                case String.split(line, ":", parts: 2) do
                  [k, v] -> Map.put(acc, String.downcase(String.trim(k)), String.trim(v))
                  _other -> acc
                end
              end)

            {:ok, method, path, headers}

          _other ->
            {:error, :invalid_request_line}
        end

      _other ->
        {:error, :empty_headers}
    end
  end

  @spec read_body(:gen_tcp.socket(), %{String.t() => String.t()}, binary()) ::
          {:ok, binary()} | {:error, term()}
  defp read_body(socket, headers, rest) do
    transfer_encoding = Map.get(headers, "transfer-encoding", "") |> String.downcase()

    if String.contains?(transfer_encoding, "chunked") do
      read_chunked_body(socket, rest, <<>>)
    else
      case Map.get(headers, "content-length") do
        nil ->
          {:ok, <<>>}

        len_str ->
          case Integer.parse(String.trim(len_str)) do
            {len, ""} when len >= 0 and len <= @max_body_bytes ->
              read_exact_bytes(socket, rest, len)

            {len, ""} when len > @max_body_bytes ->
              {:error, :payload_too_large}

            _other ->
              {:error, :invalid_content_length}
          end
      end
    end
  end

  @spec read_exact_bytes(:gen_tcp.socket(), binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, term()}
  defp read_exact_bytes(_socket, buf, len) when byte_size(buf) >= len do
    <<body::binary-size(len), _extra::binary>> = buf
    {:ok, body}
  end

  defp read_exact_bytes(socket, buf, len) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> read_exact_bytes(socket, buf <> chunk, len)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec read_chunked_body(:gen_tcp.socket(), binary(), binary()) ::
          {:ok, binary()} | {:error, term()}
  defp read_chunked_body(socket, buf, acc) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        <<size_hex::binary-size(pos), 13, 10, rest::binary>> = buf
        size_str = size_hex |> String.split(";", parts: 2) |> hd() |> String.trim()

        case Integer.parse(size_str, 16) do
          {0, ""} ->
            {:ok, acc}

          {chunk_size, ""} when chunk_size > 0 ->
            if byte_size(acc) + chunk_size > @max_body_bytes do
              {:error, :payload_too_large}
            else
              with {:ok, chunk_and_rest} <- ensure_bytes(socket, rest, chunk_size + 2) do
                <<chunk::binary-size(chunk_size), 13, 10, next_rest::binary>> = chunk_and_rest
                read_chunked_body(socket, next_rest, acc <> chunk)
              end
            end

          _other ->
            {:error, :invalid_chunk}
        end

      :nomatch ->
        case :gen_tcp.recv(socket, 0, 5_000) do
          {:ok, chunk} -> read_chunked_body(socket, buf <> chunk, acc)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @spec ensure_bytes(:gen_tcp.socket(), binary(), non_neg_integer()) ::
          {:ok, binary()} | {:error, term()}
  defp ensure_bytes(_socket, buf, needed) when byte_size(buf) >= needed, do: {:ok, buf}

  defp ensure_bytes(socket, buf, needed) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, chunk} -> ensure_bytes(socket, buf <> chunk, needed)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec send_http_response(:gen_tcp.socket(), pos_integer(), String.t(), String.t(), binary()) ::
          :ok
  defp send_http_response(socket, status, reason, content_type, body) do
    headers = [
      "HTTP/1.1 ",
      Integer.to_string(status),
      " ",
      reason,
      "\r\n",
      "Content-Type: ",
      content_type,
      "\r\n",
      "Content-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\n",
      "Connection: close\r\n\r\n",
      body
    ]

    _ = :gen_tcp.send(socket, headers)
    :ok
  end

  @spec rpc_result(term(), map()) :: map()
  defp rpc_result(id, result) do
    %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  end

  @spec rpc_error(term(), integer(), String.t()) :: map()
  defp rpc_error(id, code, message) do
    %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => message}}
  end

  @spec tool_definitions() :: [map()]
  defp tool_definitions do
    [
      %{
        "name" => "minga_list_buffers",
        "description" => "List all open buffers in the active Minga editor session.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{},
          "additionalProperties" => false
        }
      },
      %{
        "name" => "minga_read_buffer",
        "description" => "Read live contents (including unsaved edits) of an open Minga buffer.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "path" => %{"type" => "string", "description" => "File path of the open buffer"},
            "start_line" => %{
              "type" => "integer",
              "minimum" => 0,
              "description" => "Zero-based start line (default 0)"
            },
            "line_count" => %{
              "type" => "integer",
              "minimum" => 1,
              "description" => "Maximum number of lines to return (default 500)"
            }
          },
          "required" => ["path"]
        }
      },
      %{
        "name" => "minga_lsp_diagnostics",
        "description" => "Query live LSP and compiler diagnostics from Minga.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "path" => %{
              "type" => "string",
              "description" => "Optional file path; omit to query all workspace diagnostics"
            }
          }
        }
      },
      %{
        "name" => "minga_start_job",
        "description" =>
          "Start a background shell command or named service tracked by Minga's job ledger.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "command" => %{"type" => "string", "description" => "Shell command to execute"},
            "cwd" => %{"type" => "string", "description" => "Optional working directory"},
            "name" => %{
              "type" => "string",
              "description" => "Optional service name (runs without timeout)"
            },
            "timeout_secs" => %{
              "type" => "integer",
              "minimum" => 1,
              "description" => "Optional timeout in seconds"
            }
          },
          "required" => ["command"]
        }
      },
      %{
        "name" => "minga_list_jobs",
        "description" => "List background jobs and services in the current Minga session.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{},
          "additionalProperties" => false
        }
      },
      %{
        "name" => "minga_job_output",
        "description" => "Read live or final output for a Minga background job.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "job_id" => %{
              "type" => "string",
              "description" => "Job ID returned by minga_start_job"
            }
          },
          "required" => ["job_id"]
        }
      },
      %{
        "name" => "minga_cancel_job",
        "description" => "Cancel a running Minga background job.",
        "inputSchema" => %{
          "type" => "object",
          "properties" => %{
            "job_id" => %{
              "type" => "string",
              "description" => "Job ID returned by minga_start_job"
            }
          },
          "required" => ["job_id"]
        }
      }
    ]
  end
end
