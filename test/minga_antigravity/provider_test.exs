defmodule MingaAntigravity.ProviderTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event
  alias MingaAntigravity.Provider

  @mock_acp """
  import json, sys

  session_counter = 0

  for line in sys.stdin:
      line = line.strip()
      if not line:
          continue
      msg = json.loads(line)
      method = msg.get("method")
      mid = msg.get("id")
      if method == "initialize":
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}}), flush=True)
      elif method == "session/new":
          session_counter += 1
          sid = f"sess-{session_counter}"
          print(json.dumps({
              "jsonrpc": "2.0",
              "id": mid,
              "result": {
                  "sessionId": sid,
                  "models": {"availableModels": [{"modelId": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"}]},
                  "configOptions": [
                      {"id": "model", "currentValue": "gemini-4-neon-high"},
                      {
                          "id": "thought_level",
                          "currentValue": "high",
                          "options": [{"value": "low"}, {"value": "medium"}, {"value": "high"}, {"value": "xhigh"}]
                      }
                  ]
              }
          }), flush=True)
      elif method == "session/set_config_option":
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {}}), flush=True)
      elif method == "session/prompt":
          sid = msg["params"]["sessionId"]
          text = msg["params"]["prompt"][0]["text"]
          if text == "AUTH_ERROR":
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "Authentication required: not logged in"}}), flush=True)
          elif text == "NEW_SESSION_ECHO":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": sid}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          else:
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Hello "}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "tc1", "name": "run_command", "args": {"CommandLine": "echo hi"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": "perm-1", "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "tc1", "name": "run_command", "args": {"CommandLine": "echo hi"}}, "options": [{"optionId": "allow", "kind": "allow_once"}, {"optionId": "deny", "kind": "reject_once"}]}}), flush=True)
              resp_line = sys.stdin.readline().strip()
              if not resp_line:
                  break
              resp = json.loads(resp_line)
              option = resp["result"]["outcome"]["optionId"]
              status = "failed" if option == "deny" else "completed"
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "name": "run_command", "status": status, "rawOutput": {"output": option}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done."}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 10, "outputTokens": 5, "cachedReadTokens": 2, "cachedWriteTokens": 0}}}), flush=True)
  """

  test "streams text, tool calls, permission approvals, and usage over ACP stdio" do
    dir =
      Path.join(System.tmp_dir!(), "minga-antigravity-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    script = Path.join(dir, "mock_acp.py")
    File.write!(script, @mock_acp)

    python = System.find_executable("python3")
    assert is_binary(python)

    wrapper = Path.join(dir, "mock-agy")
    File.write!(wrapper, "#!/bin/sh\nexec #{python} #{script}\n")
    File.chmod!(wrapper, 0o755)

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper
      )

    request = %{request_id: "req-1", messages: [%{role: :user, content: "Hi"}]}
    assert :ok = Provider.send_prompt(pid, request)

    assert_receive {:agent_provider_event, "req-1", %Event.AgentStart{}}, 2_000
    assert_receive {:agent_provider_event, "req-1", %Event.TextDelta{delta: "Hello "}}, 2_000

    assert_receive {:agent_provider_event, "req-1",
                    %Event.ToolStart{tool_call_id: "tc1", name: "run_command"}},
                   2_000

    assert_receive {:agent_provider_event, "req-1",
                    %Event.ToolApproval{tool_call_id: "tc1", reply_to: reply_to}},
                   2_000

    send(reply_to, {:tool_approval_response, "tc1", :approve})

    assert_receive {:agent_provider_event, "req-1",
                    %Event.ToolEnd{tool_call_id: "tc1", outcome: :complete, result: "allow"}},
                   2_000

    assert_receive {:agent_provider_event, "req-1", %Event.TextDelta{delta: "Done."}}, 2_000

    assert_receive {:agent_provider_event, "req-1",
                    %Event.AgentEnd{
                      usage: %MingaAgent.TurnUsage{input: 12, output: 5, cache_read: 2}
                    }},
                   2_000

    assert :ok = Provider.abort(pid, "req-1")

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-2",
               messages: [%{role: :user, content: "Hi again"}]
             })

    assert_receive {:agent_provider_event, "req-2", %Event.AgentStart{}}, 2_000

    GenServer.stop(pid)
  end

  test "supports tool rejection, thinking cycling, new_session, and auth_failed classification" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    # 1. Tool rejection emits ToolEnd{outcome: :denied}
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-reject",
               messages: [%{role: :user, content: "Run"}]
             })

    assert_receive {:agent_provider_event, "req-reject",
                    %Event.ToolApproval{tool_call_id: "tc1", reply_to: reply_to}},
                   2_000

    send(reply_to, {:tool_approval_response, "tc1", :reject})

    assert_receive {:agent_provider_event, "req-reject",
                    %Event.ToolEnd{tool_call_id: "tc1", outcome: :denied, result: "deny"}},
                   2_000

    assert_receive {:agent_provider_event, "req-reject", %Event.AgentEnd{}}, 2_000

    # 2. cycle_thinking_level rotates through thought_level options and updates state
    assert {:ok, %{"level" => "xhigh"}} = Provider.cycle_thinking_level(pid)
    assert {:ok, %{thinking_level: "xhigh"}} = Provider.get_state(pid)
    assert {:ok, %{"level" => "low"}} = Provider.cycle_thinking_level(pid)
    assert {:ok, %{thinking_level: "low"}} = Provider.get_state(pid)
    assert {:folder, ^dir} = Provider.working_folder(pid)

    # 3. new_session starts a fresh ACP sessionId
    assert :ok = Provider.new_session(pid)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-new",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "req-new", %Event.TextDelta{delta: "sess-2"}}, 2_000
    assert_receive {:agent_provider_event, "req-new", %Event.AgentEnd{}}, 2_000

    # 4. Auth failure RPC error is classified as :auth_failed with actionable sign-in message
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-auth",
               messages: [%{role: :user, content: "AUTH_ERROR"}]
             })

    assert_receive {:agent_provider_event, "req-auth",
                    %Event.Error{
                      kind: :auth_failed,
                      message: "Antigravity CLI is not signed in. Run: agy",
                      provider: "antigravity"
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-auth", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  defp setup_mock_acp do
    dir =
      Path.join(System.tmp_dir!(), "minga-antigravity-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    script = Path.join(dir, "mock_acp.py")
    File.write!(script, @mock_acp)

    python = System.find_executable("python3")
    assert is_binary(python)

    wrapper = Path.join(dir, "mock-agy")
    File.write!(wrapper, "#!/bin/sh\nexec #{python} #{script}\n")
    File.chmod!(wrapper, 0o755)
    {dir, wrapper}
  end
end
