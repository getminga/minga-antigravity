defmodule MingaAntigravity.MCPServerTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.MCPServer
  alias MingaAntigravity.Test.HelpHost
  alias MingaAntigravity.Test.HTTPClient

  import MingaAntigravity.Test.HTTPClient, only: [post: 4]

  @command_query %{"query" => "Minga.Config.command/3"}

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

    def start_job(%{session_pid: pid}, command, _opts) do
      send(pid, {:backend_start_job, command})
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

    def cancel_job(%{session_pid: pid}, job_id) do
      send(pid, {:backend_cancel_job, job_id})
      {:ok, %{job_id: job_id, status: "cancelled"}}
    end
  end

  setup do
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

    assert {401, _headers, "Unauthorized"} = post(endpoint.port, "/mcp", body, nil)
    assert {401, _headers, "Unauthorized"} = post(endpoint.port, "/mcp", body, "wrong-token")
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

    assert {200, _headers, init_body} = post(endpoint.port, "/mcp", init_req, endpoint.token)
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

    assert {202, _headers, ""} = post(endpoint.port, "/mcp", notif, endpoint.token)

    ping_req = JSON.encode!(%{"jsonrpc" => "2.0", "id" => 2, "method" => "ping", "params" => %{}})
    assert {200, _headers, ping_body} = post(endpoint.port, "/mcp", ping_req, endpoint.token)
    assert JSON.decode!(ping_body)["result"] == %{}

    list_req =
      JSON.encode!(%{"jsonrpc" => "2.0", "id" => 3, "method" => "tools/list", "params" => %{}})

    assert {200, _headers, list_body} = post(endpoint.port, "/mcp", list_req, endpoint.token)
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

  test "uses the host's Help definition and returns the core answers unchanged", %{
    endpoint: unbound
  } do
    {server, endpoint, host} = help_endpoint()
    private_tools = listed_tools(unbound)
    assert listed_tools(endpoint) == private_tools ++ [HelpHost.descriptor()]

    assert_help_error(
      HTTPClient.tool(endpoint, "before-turn", "minga_help", @command_query),
      "stale_request"
    )

    :ok = MCPServer.set_request(server, "request-minga")

    for {query, expected} <- HelpHost.answers() do
      response = HTTPClient.tool(endpoint, "rpc-#{query}", "minga_help", %{"query" => query})
      assert help_payload(response, "rpc-#{query}") == expected
      assert_receive {:help_lookup, ^host, "request-minga", %{"query" => ^query}}
    end

    response = HTTPClient.tool(endpoint, "malformed", "minga_help", %{"query" => 5})
    assert_help_error(response, "invalid_arguments")
    assert_receive {:help_lookup, ^host, "request-minga", %{"query" => 5}}

    for name <- ["run_command", "start_session"] do
      response = HTTPClient.tool(endpoint, "unknown", name, %{})
      assert_help_error(response, "Unknown tool: #{name}")
    end

    :ok = HelpHost.set_policy(host, :unavailable)
    response = HTTPClient.tool(endpoint, "missing-docs", "minga_help", @command_query)
    assert help_payload(response, "missing-docs") == HelpHost.unavailable()

    for policy <- [:duplicate, :empty_allowlist] do
      :ok = HelpHost.set_policy(host, policy)
      assert listed_tools(endpoint) == private_tools
    end

    assert_help_error(
      HTTPClient.tool(endpoint, "denied", "minga_help", @command_query),
      "tool_not_permitted"
    )
  end

  test "omits Help when the host lacks the shared contract", %{endpoint: unbound} do
    for {host, error} <- [
          {MingaAgent.Provider.Help, "host_required"},
          {MingaAntigravity.IDEBackend, "Unknown tool: minga_help"}
        ] do
      {server, endpoint, _fake} = help_endpoint(help_module: host)
      assert listed_tools(endpoint) == listed_tools(unbound)
      :ok = MCPServer.set_request(server, "request-minga")

      assert_help_error(
        HTTPClient.tool(endpoint, "missing-host", "minga_help", @command_query),
        error
      )
    end
  end

  test "returns approval denial and rechecks permission when approval was pending" do
    {server, endpoint, host} = help_endpoint(policy: :approval)
    :ok = MCPServer.set_request(server, "request-minga")

    rejected =
      Task.async(fn -> HTTPClient.tool(endpoint, "rejected", "minga_help", @command_query) end)

    assert_receive {:help_pending, ^host, worker, "request-minga", @command_query, _since}, 2_000
    :ok = HelpHost.decide(host, worker, :reject)
    assert_help_error(Task.await(rejected), "approval_rejected")

    revoked =
      Task.async(fn -> HTTPClient.tool(endpoint, "revoked", "minga_help", @command_query) end)

    assert_receive {:help_pending, ^host, worker, "request-minga", @command_query, _since}, 2_000
    :ok = HelpHost.set_policy(host, :deny)
    :ok = HelpHost.decide(host, worker, :approve)
    assert_help_error(Task.await(revoked), "permission_denied")

    {server, endpoint, _host} = help_endpoint(policy: :approval, approval_timeout: 50)
    :ok = MCPServer.set_request(server, "request-minga")

    assert_help_error(
      HTTPClient.tool(endpoint, "timed-out", "minga_help", @command_query),
      "approval_timeout"
    )
  end

  @tag timeout: 50_000
  test "keeps the original HTTP call open past 30 seconds of pending approval" do
    {server, endpoint, host} = help_endpoint(policy: :approval)
    :ok = MCPServer.set_request(server, "request-minga")

    lookup =
      Task.async(fn ->
        HTTPClient.tool(endpoint, "original-rpc", "minga_help", @command_query, 48_000)
      end)

    assert_receive {:help_pending, ^host, worker, "request-minga", @command_query, pending_since},
                   2_000

    hold = make_ref()
    Process.send_after(self(), hold, 30_100)
    assert_receive ^hold, 34_000
    assert System.monotonic_time(:millisecond) - pending_since > 30_000

    assert %{"id" => "ping-rpc", "result" => %{}} = HTTPClient.rpc(endpoint, "ping-rpc", "ping")
    assert HelpHost.descriptor() in listed_tools(endpoint)
    ref = lookup.ref
    refute_received {^ref, _reply}

    :ok = HelpHost.decide(host, worker, :approve)

    assert help_payload(Task.await(lookup), "original-rpc") ==
             HelpHost.answers()[@command_query["query"]]
  end

  defp help_endpoint(opts \\ []) do
    binding = make_ref()

    host_opts = Keyword.merge(opts, owner: self(), binding: binding)
    host = start_supervised!({HelpHost, host_opts}, id: {:help, binding})

    server =
      start_supervised!(
        {MCPServer,
         workdir: "/proj",
         session_pid: host,
         help_binding: binding,
         help_module: opts[:help_module] || HelpHost},
        id: {:endpoint, binding}
      )

    {server, MCPServer.endpoint(server), host}
  end

  defp listed_tools(endpoint),
    do: HTTPClient.rpc(endpoint, "list", "tools/list")["result"]["tools"]

  defp call_tool(endpoint, id, name, args),
    do: HTTPClient.tool(endpoint, id, name, args)["result"]

  defp help_payload(response, id) do
    assert %{
             "jsonrpc" => "2.0",
             "id" => ^id,
             "result" => %{"content" => [%{"type" => "text", "text" => text}]} = result
           } = response

    refute Map.has_key?(result, "isError")
    JSON.decode!(text)
  end

  defp assert_help_error(response, text) do
    assert %{
             "result" => %{"isError" => true, "content" => [%{"type" => "text", "text" => ^text}]}
           } = response
  end
end
