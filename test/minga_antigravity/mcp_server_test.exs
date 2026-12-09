defmodule MingaAntigravity.MCPServerTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.MCPServer

  defmodule FakeBackend do
    def list_buffers(%{workdir: workdir}) do
      {:ok,
       [
         %{
           path: Path.join(workdir, "lib/app.ex"),
           name: "app.ex",
           filetype: "elixir",
           dirty: true,
           read_only: false
         }
       ]}
    end

    def read_buffer(_ctx, "/missing.ex", _opts),
      do: {:error, "Buffer is not open in Minga: /missing.ex"}

    def read_buffer(_ctx, path, opts) do
      {:ok,
       %{
         path: path,
         open_in_minga: true,
         dirty: true,
         version: 3,
         total_lines: 10,
         content: "defmodule App do\nend",
         complete: true,
         start_line: Keyword.get(opts, :start_line, 0),
         line_count: Keyword.get(opts, :line_count, 500)
       }}
    end

    def lsp_diagnostics(_ctx, path) do
      {:ok,
       [
         %{
           path: path || "/proj/lib/app.ex",
           line: 2,
           start_line: 1,
           col: 4,
           severity: "warning",
           message: "unused variable x",
           source: "expert",
           code: nil
         }
       ]}
    end

    def start_job(_ctx, command, _opts) do
      send(self_or_test_pid(), {:backend_start_job, command})
      {:ok, %{job_id: "job-42", command: command, cwd: "/proj", status: "running"}}
    end

    def list_jobs(_ctx) do
      {:ok,
       [
         %{
           id: "job-42",
           command: "mix test",
           cwd: "/proj",
           status: "running",
           exit_code: nil,
           started_at: "2026-12-08T00:00:00Z",
           finished_at: nil
         }
       ]}
    end

    def job_output(_ctx, job_id) do
      {:ok, %{job_id: job_id, status: "running", exit_code: nil, output: "Running tests..."}}
    end

    def cancel_job(_ctx, job_id) do
      if pid = Process.get(:test_notify_pid) do
        send(pid, {:backend_cancel_job, job_id})
      else
        if pid = :persistent_term.get({__MODULE__, :notify_pid}, nil) do
          send(pid, {:backend_cancel_job, job_id})
        end
      end

      {:ok, %{job_id: job_id, status: "cancelled"}}
    end

    defp self_or_test_pid do
      :persistent_term.get({__MODULE__, :notify_pid}, self())
    end
  end

  setup do
    :persistent_term.put({FakeBackend, :notify_pid}, self())
    on_exit(fn -> :persistent_term.erase({FakeBackend, :notify_pid}) end)

    {:ok, server} =
      MCPServer.start_link(
        workdir: "/proj",
        session_pid: self(),
        backend: FakeBackend
      )

    endpoint = MCPServer.endpoint(server)
    %{server: server, endpoint: endpoint}
  end

  test "rejects missing or invalid bearer token with 401", %{endpoint: endpoint} do
    body = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => "ping", "params" => %{}})

    assert {401, _headers, "Unauthorized"} = http_post(endpoint.port, "/mcp", body, nil)
    assert {401, _headers, "Unauthorized"} = http_post(endpoint.port, "/mcp", body, "wrong-token")
  end

  test "handles initialize, ping, notifications/initialized, and tools/list", %{
    endpoint: endpoint
  } do
    init_req =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => %{"protocolVersion" => "2025-11-25"}
      })

    assert {200, _headers, init_body} = http_post(endpoint.port, "/mcp", init_req, endpoint.token)
    init_resp = JSON.decode!(init_body)
    assert init_resp["id"] == 1
    assert init_resp["result"]["protocolVersion"] == "2025-11-25"
    assert init_resp["result"]["serverInfo"]["name"] == "minga-ide"

    notif =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "method" => "notifications/initialized",
        "params" => %{}
      })

    assert {202, _headers, ""} = http_post(endpoint.port, "/mcp", notif, endpoint.token)

    ping_req = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "ping", "params" => %{}})
    assert {200, _headers, ping_body} = http_post(endpoint.port, "/mcp", ping_req, endpoint.token)
    assert JSON.decode!(ping_body)["result"] == %{}

    list_req =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list", "params" => %{}})

    assert {200, _headers, list_body} = http_post(endpoint.port, "/mcp", list_req, endpoint.token)
    tools = JSON.decode!(list_body)["result"]["tools"]
    names = Enum.map(tools, & &1["name"])

    assert names == [
             "minga_list_buffers",
             "minga_read_buffer",
             "minga_lsp_diagnostics",
             "minga_start_job",
             "minga_list_jobs",
             "minga_job_output",
             "minga_cancel_job"
           ]

    assert Enum.all?(tools, &is_map(&1["inputSchema"]))
  end

  test "dispatches tools/call for all 7 IDE tools and returns isError on failure", %{
    endpoint: endpoint
  } do
    assert %{"content" => [%{"type" => "text", "text" => text}]} =
             call_tool(endpoint, 10, "minga_list_buffers", %{})

    assert [%{"name" => "app.ex", "dirty" => true}] = JSON.decode!(text)

    assert %{"content" => [%{"type" => "text", "text" => text}]} =
             call_tool(endpoint, 11, "minga_read_buffer", %{
               "path" => "/proj/lib/app.ex",
               "start_line" => 2,
               "line_count" => 20
             })

    decoded_buf = JSON.decode!(text)
    assert decoded_buf["open_in_minga"] == true
    assert decoded_buf["start_line"] == 2
    assert decoded_buf["line_count"] == 20

    assert %{"isError" => true, "content" => [%{"text" => err_text}]} =
             call_tool(endpoint, 12, "minga_read_buffer", %{"path" => "/missing.ex"})

    assert err_text =~ "not open in Minga"

    assert %{"content" => [%{"text" => diag_text}]} =
             call_tool(endpoint, 13, "minga_lsp_diagnostics", %{"path" => "/proj/lib/app.ex"})

    assert [%{"severity" => "warning", "message" => "unused variable x"}] =
             JSON.decode!(diag_text)

    assert %{"content" => [%{"text" => start_text}]} =
             call_tool(endpoint, 14, "minga_start_job", %{"command" => "mix test"})

    assert %{"job_id" => "job-42", "status" => "running"} = JSON.decode!(start_text)

    assert %{"content" => [%{"text" => jobs_text}]} =
             call_tool(endpoint, 15, "minga_list_jobs", %{})

    assert [%{"id" => "job-42"}] = JSON.decode!(jobs_text)

    assert %{"content" => [%{"text" => out_text}]} =
             call_tool(endpoint, 16, "minga_job_output", %{"job_id" => "job-42"})

    assert %{"output" => "Running tests..."} = JSON.decode!(out_text)

    assert %{"content" => [%{"text" => cancel_text}]} =
             call_tool(endpoint, 17, "minga_cancel_job", %{"job_id" => "job-42"})

    assert %{"job_id" => "job-42", "status" => "cancelled"} = JSON.decode!(cancel_text)
    assert_received {:backend_cancel_job, "job-42"}
  end

  test "terminate cancels all still-tracked jobs", %{server: server, endpoint: endpoint} do
    assert %{"content" => [%{"text" => _}]} =
             call_tool(endpoint, 20, "minga_start_job", %{"command" => "sleep 60"})

    assert :ok = GenServer.stop(server, :normal)
    assert_received {:backend_cancel_job, "job-42"}
  end

  defp call_tool(endpoint, id, name, args) do
    req =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => id,
        "method" => "tools/call",
        "params" => %{"name" => name, "arguments" => args}
      })

    assert {200, _headers, body} = http_post(endpoint.port, "/mcp", req, endpoint.token)
    JSON.decode!(body)["result"]
  end

  defp http_post(port, path, body, token) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    auth_header =
      if is_binary(token), do: "Authorization: Bearer #{token}\r\n", else: ""

    req =
      "POST #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Type: application/json\r\n#{auth_header}Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"

    :ok = :gen_tcp.send(socket, req)
    raw = recv_all(socket, <<>>)
    :gen_tcp.close(socket)

    [head, resp_body] = String.split(raw, "\r\n\r\n", parts: 2)
    [status_line | header_lines] = String.split(head, "\r\n")
    [_, code_str | _] = String.split(status_line, " ")
    {String.to_integer(code_str), header_lines, resp_body}
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, chunk} -> recv_all(socket, acc <> chunk)
      {:error, :closed} -> acc
    end
  end
end
