defmodule MingaAntigravity.ProviderTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event
  alias MingaAntigravity.Provider
  alias MingaAntigravity.Test.HelpHost
  alias MingaAntigravity.Test.HTTPClient

  @command_query %{"query" => "Minga.Config.command/3"}

  defmodule FakeQuestionRequest do
    defstruct [:tool_call_id, :question, :reply_to]
  end

  @mock_acp """
  import json, os, sys

  session_counter = 0
  held_prompts = {}
  image_support = os.environ.get("MOCK_IMAGE_SUPPORT", "1") == "1"
  resume_support = os.environ.get("MOCK_RESUME_SUPPORT", "1") == "1"
  mcp_http_support = os.environ.get("MOCK_MCP_HTTP", "0") == "1"
  record_file = os.environ.get("MOCK_RECORD_FILE")
  pid_file = os.environ.get("MOCK_PID_FILE")
  if pid_file:
      with open(pid_file, "a") as f:
          f.write(f"{os.getpid()}\\n")

  def record_event(event):
      if record_file:
          with open(record_file, "a") as f:
              f.write(json.dumps(event) + "\\n")

  # What real `agy acp` offers: each model by its short id and the levels it accepts. A change
  # answers with every option's value and a config_option_update; an unknown model or a level the
  # model does not offer is refused with -32602.
  model_levels = {
      "gemini-4-neon": ["low", "medium", "high", "xhigh"],
      "gemini-4-carbon": ["low", "high"],
      "gemini-pro-orchestrator-neon": []
  }
  config = {"model": "gemini-4-neon", "thought_level": "high"}

  def config_options():
      return [
          {
              "id": "model",
              "currentValue": config["model"],
              "options": [{"value": m} for m in model_levels]
          },
          {
              "id": "thought_level",
              "currentValue": config["thought_level"],
              "options": [{"value": l} for l in model_levels[config["model"]]]
          }
      ]

  def set_config(config_id, value):
      if config_id == "model":
          for model, levels in model_levels.items():
              if value == model:
                  config["model"] = model
                  return None
              for level in levels:
                  if value == f"{model}-{level}":
                      config["model"] = model
                      config["thought_level"] = level
                      return None
          return f"Unknown model ID: {value}"
      if config_id == "thought_level":
          if value in model_levels[config["model"]]:
              config["thought_level"] = value
              return None
          return f'Thinking level "{value}" is not offered for model "{config["model"]}"'
      return f"Unknown config option: {config_id}"

  def session_payload(sid):
      return {
          "sessionId": sid,
          "models": {"availableModels": [
              {"modelId": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
              {"modelId": "gemini-4-neon-low", "name": "Gemini 4 Neon (Low)"},
              {"modelId": "gemini-4-carbon-low", "name": "Gemini 4 Carbon (Low)"},
              {"modelId": "gemini-4-carbon-high", "name": "Gemini 4 Carbon (High)"},
              {"modelId": "gemini-pro-orchestrator-neon", "name": "Orchestrator (Neon)"}
          ]},
          "configOptions": config_options()
      }

  def elicit(rpc_id, tool_call_id, **scope):
      params = {
          **scope,
          "toolCallId": tool_call_id,
          "mode": "form",
          "message": "Choose target",
          "requestedSchema": {
              "type": "object",
              "properties": {
                  "target": {
                      "type": "string",
                      "title": "Target",
                      "oneOf": [{"const": "a", "title": "Alpha"}, {"const": "b", "title": "Beta"}]
                  }
              }
          }
      }
      print(json.dumps({"jsonrpc": "2.0", "id": rpc_id, "method": "elicitation/create", "params": params}), flush=True)

  for line in sys.stdin:
      line = line.strip()
      if not line:
          continue
      msg = json.loads(line)
      method = msg.get("method")
      mid = msg.get("id")
      if method == "initialize":
          if os.environ.get("MOCK_RECORD_INIT") == "1":
              record_event({"method": method, "params": msg.get("params", {})})
          caps = {
              "loadSession": True,
              "promptCapabilities": {"image": image_support},
              "mcpCapabilities": {"http": mcp_http_support},
              "sessionCapabilities": {
                  "load": {},
                  "fork": {},
                  **({"resume": {}} if resume_support else {})
              }
          }
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": caps}}), flush=True)
      elif method == "session/new":
          record_event({"method": method, "params": msg.get("params", {})})
          session_counter += 1
          sid = f"sess-{session_counter}"
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": session_payload(sid)}), flush=True)
      elif method == "session/cancel":
          record_event({"method": method, "params": msg.get("params", {})})
          cancelled = held_prompts.pop(msg["params"]["sessionId"], None)
          if cancelled is not None:
              print(json.dumps({"jsonrpc": "2.0", "id": cancelled, "result": {"stopReason": "cancelled"}}), flush=True)
      elif method == "session/resume":
          record_event({"method": method, "params": msg.get("params", {})})
          sid = msg["params"]["sessionId"]
          if sid == "missing-sess":
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Session not found"}}), flush=True)
          else:
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": session_payload(sid)}), flush=True)
      elif method == "session/load":
          record_event({"method": method, "params": msg.get("params", {})})
          sid = msg["params"]["sessionId"]
          if sid == "missing-sess":
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Session not found"}}), flush=True)
          else:
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "REPLAYED_HISTORY"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": session_payload(sid)}), flush=True)
      elif method == "session/fork":
          record_event({"method": method, "params": msg.get("params", {})})
          if os.environ.get("MOCK_HOLD_FORK") == "1":
              continue
          session_counter += 1
          sid = f"fork-{session_counter}"
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": session_payload(sid)}), flush=True)
      elif method == "session/set_config_option":
          params = msg.get("params", {})
          record_event({"method": method, "params": params})
          error = set_config(params.get("configId"), params.get("value"))
          if error:
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": error}}), flush=True)
          else:
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": params.get("sessionId"), "update": {"sessionUpdate": "config_option_update", "configOptions": config_options()}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"configOptions": config_options()}}), flush=True)
      elif method == "session/prompt":
          sid = msg["params"]["sessionId"]
          blocks = msg["params"]["prompt"]
          text = blocks[0].get("text", "")
          if text == "AUTH_ERROR":
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "Authentication required: not logged in"}}), flush=True)
          elif text == "NEW_SESSION_ECHO":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": sid}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "HOLD_HELP":
              held_prompts[sid] = mid
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Awaiting Help"}}}}), flush=True)
          elif text == "ECHO_BLOCKS":
              summary = ",".join(b.get("type", "?") for b in blocks)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"{sid}:{summary}"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text in ("ELICIT_QUESTION", "ELICIT_SCOPE"):
              if text == "ELICIT_SCOPE":
                  elicit("el-old", "q-old", sessionId="sess-1")
                  elicit("el-missing", "q-missing")
                  elicit("el-invalid", "q-invalid", sessionId=42)
                  elicit("el-request", "q-request", requestId=42)
                  elicit("el-mixed", "q-mixed", sessionId=sid, requestId=42)

              elicit("el-1", "q-tc-1", sessionId=sid)
              for rline in sys.stdin:
                  rline = rline.strip()
                  if not rline:
                      continue
                  candidate = json.loads(rline)
                  if candidate.get("method") == "session/cancel":
                      record_event({"method": "session/cancel", "params": candidate["params"]})
                  elif "result" in candidate or "error" in candidate:
                      record_event({"method": "elicitation_response", "response": candidate})
                      if candidate.get("id") == "el-1":
                          break
              else:
                  break
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "ELICIT_THEN_EXIT":
              elicit("el-exit", "q-exit", sessionId=sid)
              sys.exit(2)
          elif text == "UNKNOWN_REQUEST":
              print(json.dumps({"jsonrpc": "2.0", "id": "unk-1", "method": "custom/unknown", "params": {}}), flush=True)
              resp_line = sys.stdin.readline().strip()
              if not resp_line:
                  break
              resp = json.loads(resp_line)
              record_event({"method": "unknown_response", "response": resp})
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "EDIT_FILE_EMPTY_OUTPUT":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "edit-1", "name": "edit_file", "rawInput": {"Path": "lib/protocol.ex", "Target": "old_code", "Replacement": "new_code"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "edit-1", "name": "edit_file", "status": "completed", "rawOutput": {}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "EDIT_FILE_STREAMED_DIFF_THEN_STATUS_ONLY_END":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "edit-2", "name": "edit_file", "rawInput": {"Path": "lib/protocol.ex"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "edit-2", "name": "edit_file", "status": "in_progress", "content": [{"type": "diff", "path": "lib/protocol.ex", "oldText": "old_line", "newText": "new_line"}]}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "edit-2", "name": "edit_file", "status": "completed", "rawOutput": {}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "UNSETTLED_TOOLS_FINISH":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "read-ok", "name": "read_file", "rawInput": {"Path": "a.ex"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "read-dropped", "name": "read_file", "rawInput": {"Path": "b.ex"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "read-ok", "name": "read_file", "status": "completed", "rawOutput": {"output": "contents"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "read-dropped", "name": "read_file", "status": "in_progress", "rawOutput": {"output": "partial output"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "UNSETTLED_TOOL_FAIL":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "cmd-dropped", "name": "run_command", "rawInput": {"CommandLine": "mix test"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32000, "message": "upstream reset"}}), flush=True)
          elif text == "DENIED_TOOL_NO_END":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "tc-deny", "name": "run_command", "args": {"CommandLine": "rm -rf /tmp/x"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": "perm-deny", "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "tc-deny", "name": "run_command", "args": {"CommandLine": "rm -rf /tmp/x"}}, "options": [{"optionId": "allow", "kind": "allow_once"}, {"optionId": "deny", "kind": "reject_once"}]}}), flush=True)
              resp_line = sys.stdin.readline().strip()
              if not resp_line:
                  break
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "REUSE_DENIED_ID_COMPLETE":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "tc-deny", "name": "run_command", "args": {"CommandLine": "echo ok"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tc-deny", "name": "run_command", "status": "completed", "rawOutput": {"output": "ok"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
          elif text == "CANCELLED_TOOL":
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call", "toolCallId": "cmd-cancel", "name": "run_command", "rawInput": {"CommandLine": "sleep 10"}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "cmd-cancel", "name": "run_command", "status": "cancelled", "rawOutput": {"output": "cancelled by server"}}}}), flush=True)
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
                    %Event.ToolEnd{
                      tool_call_id: "tc1",
                      outcome: :denied,
                      result: "Tool rejected by user"
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-reject", %Event.AgentEnd{}}, 2_000

    # 2. cycle_thinking_level rotates through the current model's levels (Neon lists low and high)
    assert {:ok, %{"level" => "low"}} = Provider.cycle_thinking_level(pid)
    assert {:ok, %{thinking_level: "low"}} = Provider.get_state(pid)
    assert {:ok, %{"level" => "high"}} = Provider.cycle_thinking_level(pid)
    assert {:ok, %{thinking_level: "high"}} = Provider.get_state(pid)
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

  test "supports image attachments when supported and warns when unsupported" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-img",
               messages: [
                 %{
                   role: :user,
                   content: [
                     %{type: :text, text: "ECHO_BLOCKS"},
                     %{type: :image, data: <<137, 80, 78, 71>>, media_type: "image/png"}
                   ]
                 }
               ]
             })

    assert_receive {:agent_provider_event, "req-img",
                    %Event.TextDelta{delta: "sess-1:text,image"}},
                   2_000

    assert_receive {:agent_provider_event, "req-img", %Event.AgentEnd{}}, 2_000
    GenServer.stop(pid)

    {dir2, wrapper2} = setup_mock_acp(%{"MOCK_IMAGE_SUPPORT" => "0"})
    on_exit(fn -> File.rm_rf(dir2) end)

    {:ok, pid2} = Provider.start_link(subscriber: self(), workdir: dir2, binary: wrapper2)

    assert :ok =
             Provider.send_prompt(pid2, %{
               request_id: "req-noimg",
               messages: [
                 %{
                   role: :user,
                   content: [
                     %{type: :text, text: "ECHO_BLOCKS"},
                     %{type: :image, data: <<1, 2, 3>>, media_type: "image/png"}
                   ]
                 }
               ]
             })

    assert_receive {:agent_provider_event, "req-noimg",
                    %Event.SystemMessage{level: :warning, message: msg}},
                   2_000

    assert msg =~ "does not support image attachments"

    assert_receive {:agent_provider_event, "req-noimg", %Event.TextDelta{delta: "sess-1:text"}},
                   2_000

    assert_receive {:agent_provider_event, "req-noimg", %Event.AgentEnd{}}, 2_000
    GenServer.stop(pid2)
  end

  test "resumes persisted session, falls back to session/new when missing, and forks" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)
    store_path = Path.join(dir, "session_map.json")

    # 1. Start session with minga session_id and verify it persists ACP sessionId
    {:ok, pid1} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        session_id: "minga-1",
        store_path: store_path
      )

    assert :ok =
             Provider.send_prompt(pid1, %{
               request_id: "req-p1",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "req-p1", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "req-p1", %Event.AgentEnd{}}, 2_000
    assert {:ok, [%{"modelId" => "gemini-4-neon-high"} | _rest]} = Provider.available_models(pid1)
    assert MingaAntigravity.SessionMap.get("minga-1", store_path: store_path) == "sess-1"
    GenServer.stop(pid1)

    # 2. Restart with same minga session_id -> resumes "sess-1"
    {:ok, pid2} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        session_id: "minga-1",
        store_path: store_path
      )

    assert :ok =
             Provider.send_prompt(pid2, %{
               request_id: "req-p2",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "req-p2", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "req-p2", %Event.AgentEnd{}}, 2_000

    # 3. Fork creates a new forked session
    assert {:ok, "fork-1"} = Provider.fork_session(pid2)
    GenServer.stop(pid2)

    # 4. Missing remote session falls back to session/new with warning
    {:ok, pid3} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        resume_session_id: "missing-sess"
      )

    assert :ok =
             Provider.send_prompt(pid3, %{
               request_id: "req-p3",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "req-p3",
                    %Event.SystemMessage{level: :warning, message: warn_msg}},
                   2_000

    assert warn_msg =~ "Could not resume Antigravity session missing-sess"
    assert_receive {:agent_provider_event, "req-p3", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "req-p3", %Event.AgentEnd{}}, 2_000
    GenServer.stop(pid3)
  end

  test "runs concurrent sessions independently and reaps/respawns idle subprocesses" do
    {dir1, wrapper1} = setup_mock_acp()
    pid_file = Path.join(dir1, "pids.txt")
    {dir2, wrapper2} = setup_mock_acp(%{"MOCK_PID_FILE" => pid_file})
    on_exit(fn -> File.rm_rf(dir1) end)
    on_exit(fn -> File.rm_rf(dir2) end)

    {:ok, p1} = Provider.start_link(subscriber: self(), workdir: dir1, binary: wrapper1)

    {:ok, p2} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir2,
        binary: wrapper2,
        idle_timeout_ms: 80
      )

    # Concurrent prompts do not leak across sessions
    assert :ok =
             Provider.send_prompt(p1, %{
               request_id: "r1",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert :ok =
             Provider.send_prompt(p2, %{
               request_id: "r2",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "r1", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "r1", %Event.AgentEnd{}}, 2_000
    assert_receive {:agent_provider_event, "r2", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "r2", %Event.AgentEnd{}}, 2_000

    # Wait for p2 idle timeout to reap its subprocess
    Process.sleep(160)

    [first_pid_str] = pid_file |> File.read!() |> String.split("\n", trim: true)
    assert {_, exit_code} = System.cmd("kill", ["-0", first_pid_str], stderr_to_stdout: true)
    assert exit_code != 0

    # Sending another prompt to p2 transparently respawns a new OS process and resumes sess-1
    assert :ok =
             Provider.send_prompt(p2, %{
               request_id: "r3",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "r3", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "r3", %Event.AgentEnd{}}, 2_000

    pids = pid_file |> File.read!() |> String.split("\n", trim: true)
    assert length(pids) == 2
    assert Enum.at(pids, 0) != Enum.at(pids, 1)

    GenServer.stop(p1)
    GenServer.stop(p2)
  end

  test "passes HTTP MCP server when mcpCapabilities.http is true and stops it on exit and idle" do
    dir =
      Path.join(System.tmp_dir!(), "minga-antigravity-mcp-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    record_file = Path.join(dir, "records.jsonl")

    {acp_dir, wrapper} =
      setup_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_FILE" => record_file})

    on_exit(fn -> File.rm_rf(acp_dir) end)

    {pid, _host} = start_help_provider(dir, wrapper, idle_timeout_ms: 200)

    # Wait for session/new to be recorded
    records = wait_for_records(record_file, 1)
    [session_new] = records
    assert session_new["method"] == "session/new"

    endpoint = recorded_endpoint(session_new)
    assert help_definitions(endpoint) == [HelpHost.descriptor()]

    # Idle timeout stops MCPServer
    Process.sleep(300)

    assert {:error, :econnrefused} =
             :gen_tcp.connect({127, 0, 0, 1}, endpoint.port, [:binary, active: false])

    # Sending a prompt wakes up subprocess and starts a fresh MCPServer
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "wake-1",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "wake-1", %Event.AgentEnd{}}, 2_000

    [_, %{"method" => "session/resume"} = resumed] = wait_for_records(record_file, 2)
    restarted_endpoint = recorded_endpoint(resumed)
    assert restarted_endpoint.token != endpoint.token
    assert help_definitions(restarted_endpoint) == [HelpHost.descriptor()]
    GenServer.stop(pid)
  end

  test "discovers installed Help before the first prompt and keeps concurrent sessions separate" do
    {dir1, records1, wrapper1} = recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1"})
    {dir2, records2, wrapper2} = recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1"})
    {provider1, host1} = start_help_provider(dir1, wrapper1)
    {provider2, host2} = start_help_provider(dir2, wrapper2, help_policy: :empty_allowlist)

    [session1] = wait_for_records(records1, 1)
    [session2] = wait_for_records(records2, 1)
    endpoint1 = recorded_endpoint(session1)
    endpoint2 = recorded_endpoint(session2)
    assert endpoint1.token != endpoint2.token
    assert help_definitions(endpoint1) == [HelpHost.descriptor()]
    assert help_definitions(endpoint2) == []

    hold_help_turn(provider1, "request-one")
    hold_help_turn(provider2, "request-two")

    assert_help_answer(endpoint1, "same-rpc")
    assert_receive {:help_lookup, ^host1, "request-one", @command_query}

    assert %{
             "id" => "same-rpc",
             "result" => %{"isError" => true, "content" => [%{"text" => "tool_not_permitted"}]}
           } = HTTPClient.tool(endpoint2, "same-rpc", "minga_help", @command_query)

    assert_receive {:help_lookup, ^host2, "request-two", @command_query}

    assert :ok = Provider.abort(provider1, "request-one")
    assert {:ok, "fork-2"} = Provider.fork_session(provider1)
    [_, _, fork] = wait_for_records(records1, 3)
    assert fork["method"] == "session/fork"
    forked_endpoint = recorded_endpoint(fork)
    assert forked_endpoint.token != endpoint1.token
    assert help_definitions(forked_endpoint) == [HelpHost.descriptor()]
    hold_help_turn(provider1, "forked-request")
    assert_help_answer(forked_endpoint, "after-fork")
    assert_receive {:help_lookup, ^host1, "forked-request", @command_query}

    GenServer.stop(provider1)
    GenServer.stop(provider2)
  end

  test "retires the candidate endpoint when the subprocess goes idle during a fork" do
    {dir, records, wrapper} =
      recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_HOLD_FORK" => "1"})

    {provider, _host} = start_help_provider(dir, wrapper)

    assert :ok =
             Provider.send_prompt(provider, %{
               request_id: "first-turn",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "first-turn", %Event.AgentEnd{}}, 2_000

    fork = Task.async(fn -> Provider.fork_session(provider) end)
    [_, %{"method" => "session/fork"} = pending_fork] = wait_for_records(records, 2)
    endpoint = recorded_endpoint(pending_fork)
    assert help_definitions(endpoint) == [HelpHost.descriptor()]

    assert {:ok, socket} =
             :gen_tcp.connect({127, 0, 0, 1}, endpoint.port, [:binary, active: false])

    send(provider, :idle_timeout)
    assert {:error, :session_replaced} = Task.await(fork, 2_000)
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 2_000)
    :gen_tcp.close(socket)

    GenServer.stop(provider)
  end

  test "offers Help in resume, load, and fallback using a fresh connection for each attempt" do
    scenarios = [
      {"existing-session", "1", ["session/resume"]},
      {"existing-session", "0", ["session/load"]},
      {"missing-sess", "1", ["session/resume", "session/load", "session/new"]}
    ]

    for {saved, resume_support, expected_methods} <- scenarios do
      {dir, records, wrapper} =
        recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RESUME_SUPPORT" => resume_support})

      {provider, host} = start_help_provider(dir, wrapper, resume_session_id: saved)

      attempts = wait_for_records(records, length(expected_methods))
      assert Enum.map(attempts, & &1["method"]) == expected_methods
      endpoints = Enum.map(attempts, &recorded_endpoint/1)
      tokens = Enum.map(endpoints, & &1.token)
      assert length(Enum.uniq(tokens)) == length(expected_methods)
      endpoint = List.last(endpoints)
      assert help_definitions(endpoint) == [HelpHost.descriptor()]

      hold_help_turn(provider, "resumed-request")
      assert_help_answer(endpoint, "after-restore")
      assert_receive {:help_lookup, ^host, "resumed-request", @command_query}
      GenServer.stop(provider)
    end
  end

  test "settles pending Help on abort, session replacement, and provider shutdown" do
    {dir, records, wrapper} = recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1"})
    {provider, host} = start_help_provider(dir, wrapper, help_policy: :approval)
    [session] = wait_for_records(records, 1)
    endpoint = recorded_endpoint(session)

    hold_help_turn(provider, "aborted-request")
    {aborted, old_worker, old_monitor} = pending_help(endpoint, host, "aborted-request")
    assert {:ok, %{is_streaming: true}} = Provider.get_state(provider)
    assert :ok = Provider.abort(provider, "aborted-request")

    hold_help_turn(provider, "replacement-request")
    {current, current_worker, _monitor} = pending_help(endpoint, host, "replacement-request")
    assert_receive {:DOWN, ^old_monitor, :process, ^old_worker, _reason}
    assert :ok = HelpHost.decide(host, old_worker, :approve)
    assert_retired_help(Task.await(aborted))

    assert :ok = HelpHost.decide(host, current_worker, :approve)

    assert %{"id" => "reused-rpc", "result" => %{"content" => [%{"text" => text}]}} =
             Task.await(current)

    assert JSON.decode!(text) == HelpHost.answers()[@command_query["query"]]

    {replaced, replaced_worker, replaced_monitor} =
      pending_help(endpoint, host, "replacement-request")

    assert :ok = Provider.new_session(provider)
    assert_receive {:DOWN, ^replaced_monitor, :process, ^replaced_worker, _reason}
    assert :ok = HelpHost.decide(host, replaced_worker, :approve)
    assert_retired_help(Task.await(replaced))

    [_, _, _, new_session] = wait_for_records(records, 4)
    assert new_session["method"] == "session/new"
    new_endpoint = recorded_endpoint(new_session)
    assert new_endpoint.token != endpoint.token
    assert help_definitions(new_endpoint) == [HelpHost.descriptor()]

    hold_help_turn(provider, "new-session-request")

    {stopped, stopped_worker, stopped_monitor} =
      pending_help(new_endpoint, host, "new-session-request")

    GenServer.stop(provider)
    assert_receive {:DOWN, ^stopped_monitor, :process, ^stopped_worker, _reason}, 2_000
    assert :ok = HelpHost.decide(host, stopped_worker, :approve)
    assert_retired_help(Task.await(stopped))
  end

  test "omits mcpServers when mcpCapabilities.http is false or ide_mcp is false" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-antigravity-nomcp-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    record_no_cap = Path.join(dir, "no_cap.jsonl")

    {acp_dir1, wrapper1} =
      setup_mock_acp(%{"MOCK_MCP_HTTP" => "0", "MOCK_RECORD_FILE" => record_no_cap})

    on_exit(fn -> File.rm_rf(acp_dir1) end)

    {p1, _host1} = start_help_provider(dir, wrapper1)
    [r1] = wait_for_records(record_no_cap, 1)
    assert r1["params"]["mcpServers"] == []
    GenServer.stop(p1)

    record_disabled = Path.join(dir, "disabled.jsonl")

    {acp_dir2, wrapper2} =
      setup_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_FILE" => record_disabled})

    on_exit(fn -> File.rm_rf(acp_dir2) end)

    {p2, _host2} = start_help_provider(dir, wrapper2, ide_mcp: false)

    [r2] = wait_for_records(record_disabled, 1)
    assert r2["params"]["mcpServers"] == []
    GenServer.stop(p2)
  end

  defp start_help_provider(dir, wrapper, opts \\ []) do
    {policy, opts} = Keyword.pop(opts, :help_policy)
    binding = make_ref()

    host =
      start_supervised!({HelpHost, owner: self(), binding: binding, policy: policy}, id: binding)

    {:ok, provider} =
      Provider.start_link(
        [
          subscriber: host,
          workdir: dir,
          binary: wrapper,
          help_binding: binding,
          help_module: HelpHost,
          idle_timeout_ms: 0
        ]
        |> Keyword.merge(opts)
      )

    {provider, host}
  end

  defp recorded_endpoint(record) do
    assert [
             %{
               "name" => "minga-ide",
               "type" => "http",
               "url" => url,
               "headers" => [%{"name" => "Authorization", "value" => "Bearer " <> token}]
             } = server
           ] = record["params"]["mcpServers"]

    assert Map.keys(server) |> Enum.sort() == ["headers", "name", "type", "url"]
    assert %URI{host: "127.0.0.1", path: "/mcp", port: port} = URI.parse(url)
    %{port: port, token: token}
  end

  defp help_definitions(endpoint) do
    %{"result" => %{"tools" => tools}} = HTTPClient.rpc(endpoint, "discover", "tools/list")
    Enum.filter(tools, &(&1["name"] == "minga_help"))
  end

  defp hold_help_turn(provider, request_id) do
    assert :ok =
             Provider.send_prompt(provider, %{
               request_id: request_id,
               messages: [%{role: :user, content: "HOLD_HELP"}]
             })

    assert_receive {:agent_provider_event, ^request_id, %Event.TextDelta{delta: "Awaiting Help"}},
                   2_000
  end

  defp pending_help(endpoint, host, request_id) do
    task =
      Task.async(fn -> HTTPClient.tool(endpoint, "reused-rpc", "minga_help", @command_query) end)

    assert_receive {:help_pending, ^host, worker, ^request_id, @command_query, _since}, 2_000
    {task, worker, Process.monitor(worker)}
  end

  defp assert_help_answer(endpoint, id) do
    assert %{"id" => ^id, "result" => %{"content" => [%{"text" => text}]}} =
             HTTPClient.tool(endpoint, id, "minga_help", @command_query)

    assert JSON.decode!(text) == HelpHost.answers()[@command_query["query"]]
  end

  defp assert_retired_help({:error, reason}) when reason in [:closed, :econnreset], do: :ok

  defp assert_retired_help(response) do
    assert %{
             "id" => "reused-rpc",
             "result" => %{"isError" => true, "content" => [%{"text" => reason}]}
           } = response

    assert reason in ["stale_invocation", "session_unavailable"]
  end

  test "a model id with a level, as saved before levels were listed, starts on that model and level" do
    {dir, record_file, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        model: "gemini-4-neon-xhigh"
      )

    records = wait_for_records(record_file, 2)
    assert Enum.at(records, 0)["method"] == "session/new"
    set_cfg = Enum.at(records, 1)
    assert set_cfg["method"] == "session/set_config_option"
    assert set_cfg["params"]["configId"] == "thought_level"
    assert set_cfg["params"]["value"] == "xhigh"

    assert {:ok, %{model: %{id: "gemini-4-neon", name: "Gemini 4 Neon"}, thinking_level: "xhigh"}} =
             Provider.get_state(pid)

    GenServer.stop(pid)
  end

  test "opts[:model] and opts[:thinking_level] select the model, then its level" do
    {dir, record_file, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        model: "gemini-4-carbon",
        thinking_level: "low"
      )

    [_new, model, level] = wait_for_records(record_file, 3)
    assert %{"configId" => "model", "value" => "gemini-4-carbon"} = model["params"]
    assert %{"configId" => "thought_level", "value" => "low"} = level["params"]

    assert {:ok,
            %{model: %{id: "gemini-4-carbon", name: "Gemini 4 Carbon"}, thinking_level: "low"}} =
             Provider.get_state(pid)

    # Cycling follows the levels this model offers, not every level the session knows.
    assert {:ok, %{"level" => "high"}} = Provider.cycle_thinking_level(pid)
    assert {:ok, %{"level" => "low"}} = Provider.cycle_thinking_level(pid)

    assert :ok = Provider.set_model(pid, "gemini-4-neon")
    assert :ok = Provider.set_thinking_level(pid, "high")

    assert {:ok, %{model: %{id: "gemini-4-neon"}, thinking_level: "high"}} =
             Provider.get_state(pid)

    GenServer.stop(pid)
  end

  test "a level agy refuses at session start fails the prompt with the reason until another is picked" do
    {dir, record_file, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        model: "gemini-4-carbon",
        thinking_level: "xhigh"
      )

    request = %{request_id: "req-1", messages: [%{role: :user, content: "Hi"}]}
    assert :ok = Provider.send_prompt(pid, request)
    assert_receive {:agent_provider_event, "req-1", %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, "req-1",
                    %Event.Error{kind: :provider_error, message: message}},
                   2_000

    assert message =~ "could not switch the thinking level to xhigh"
    assert message =~ "not offered"
    assert_receive {:agent_provider_event, "req-1", %Event.AgentEnd{}}, 2_000

    # Nothing was sent to the model on a level the header does not name.
    refute_received {:agent_provider_event, "req-1", %Event.TextDelta{}}
    assert [_new, _model, %{"params" => %{"value" => "xhigh"}}] = wait_for_records(record_file, 3)

    assert :ok = Provider.set_thinking_level(pid, "low")

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-2",
               messages: [%{role: :user, content: "NEW_SESSION_ECHO"}]
             })

    assert_receive {:agent_provider_event, "req-2", %Event.TextDelta{}}, 2_000
    assert_receive {:agent_provider_event, "req-2", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  test "bridges elicitation/create when question events are supported and handles answers, errors, and abort" do
    {dir, record_file, wrapper} = recorded_mock_acp(%{"MOCK_RECORD_INIT" => "1"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        question_request_module: FakeQuestionRequest
      )

    # 1. Answered question sends accept + content
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-el-1",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-el-1",
                    %FakeQuestionRequest{
                      tool_call_id: call_id,
                      question: %{"questions" => [%{"header" => "Target"}]},
                      reply_to: reply_to
                    }},
                   2_000

    send(
      reply_to,
      {:question_response, call_id,
       {:answered, [%{header: "Target", status: :answered, choices: ["Beta"], text: ""}]}}
    )

    assert_receive {:agent_provider_event, "req-el-1", %Event.AgentEnd{}}, 2_000
    records = wait_for_records(record_file, 3)
    init = Enum.find(records, &(&1["method"] == "initialize"))
    assert get_in(init, ["params", "clientCapabilities", "elicitation", "form"]) == %{}

    el_resp = Enum.find(records, &(&1["method"] == "elicitation_response"))

    assert el_resp["response"]["result"] == %{
             "action" => "accept",
             "content" => %{"target" => "b"}
           }

    # 2. :question_interrupted cancels
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-el-2",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-el-2",
                    %FakeQuestionRequest{tool_call_id: call_id}},
                   2_000

    send(pid, {:question_error, call_id, :question_interrupted})
    assert_receive {:agent_provider_event, "req-el-2", %Event.AgentEnd{}}, 2_000
    records = wait_for_records(record_file, 4)
    [_, el_resp2] = Enum.filter(records, &(&1["method"] == "elicitation_response"))
    assert el_resp2["response"]["result"] == %{"action" => "cancel"}

    # 3. Other question errors send JSON-RPC -32000
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-el-3",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-el-3",
                    %FakeQuestionRequest{tool_call_id: call_id}},
                   2_000

    send(pid, {:question_error, call_id, :no_question_driver})
    assert_receive {:agent_provider_event, "req-el-3", %Event.AgentEnd{}}, 2_000
    records = wait_for_records(record_file, 5)
    [_, _, el_resp3] = Enum.filter(records, &(&1["method"] == "elicitation_response"))
    assert el_resp3["response"]["error"]["code"] == -32_000

    # 4. Abort cancels pending elicitation
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-el-4",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-el-4", %FakeQuestionRequest{}}, 2_000

    assert :ok = Provider.abort(pid, "req-el-4")
    records = wait_for_records(record_file, 6)
    [_, _, _, el_resp4] = Enum.filter(records, &(&1["method"] == "elicitation_response"))
    assert el_resp4["response"]["result"] == %{"action" => "cancel"}

    GenServer.stop(pid)
  end

  test "returns a JSON-RPC error for a form answer outside the requested enum" do
    {dir, record_file, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        question_request_module: FakeQuestionRequest
      )

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-invalid",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-invalid",
                    %FakeQuestionRequest{tool_call_id: call_id, reply_to: reply_to}},
                   2_000

    send(
      reply_to,
      {:question_response, call_id,
       {:answered, [%{header: "Target", status: :answered, choices: ["Neither"], text: ""}]}}
    )

    assert_receive {:agent_provider_event, "req-invalid", %Event.AgentEnd{}}, 2_000

    assert [_, %{"response" => %{"id" => "el-1", "error" => %{"code" => -32_000}} = response}] =
             read_records(record_file)

    refute Map.has_key?(response, "result")
    GenServer.stop(pid)
  end

  test "new_session retires old questions and replies without disrupting the new prompt" do
    {dir, record_file, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        question_request_module: FakeQuestionRequest
      )

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-retiring",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-retiring",
                    %FakeQuestionRequest{tool_call_id: retired_call}},
                   2_000

    assert :ok = Provider.new_session(pid)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-current",
               messages: [%{role: :user, content: "ELICIT_SCOPE"}]
             })

    assert_receive {:agent_provider_event, "req-current",
                    %FakeQuestionRequest{tool_call_id: current_call, reply_to: reply_to}},
                   2_000

    refute_received {:agent_provider_event, "req-current", %FakeQuestionRequest{}}

    send(
      reply_to,
      {:question_response, retired_call,
       {:answered, [%{header: "Target", status: :answered, choices: ["Beta"], text: ""}]}}
    )

    send(reply_to, {:question_error, retired_call, :question_interrupted})
    send(reply_to, {:question_response, current_call, :declined})
    assert_receive {:agent_provider_event, "req-current", %Event.AgentEnd{}}, 2_000

    assert [
             %{"method" => "session/new"},
             %{"response" => %{"id" => "el-1", "result" => %{"action" => "cancel"}}},
             %{"method" => "session/cancel", "params" => %{"sessionId" => "sess-1"}},
             %{"method" => "session/new"}
             | scoped_responses
           ] = read_records(record_file)

    assert [
             %{"id" => "el-old", "result" => %{"action" => "cancel"}},
             %{"id" => "el-missing", "error" => %{"code" => -32_602}},
             %{"id" => "el-invalid", "error" => %{"code" => -32_602}},
             %{"id" => "el-request", "error" => %{"code" => -32_602}},
             %{"id" => "el-mixed", "error" => %{"code" => -32_602}},
             %{"id" => "el-1", "result" => %{"action" => "decline"}}
           ] = Enum.map(scoped_responses, & &1["response"])

    GenServer.stop(pid)
  end

  test "omits elicitation capability when host lacks QuestionRequest and returns -32601 for unknown requests" do
    import ExUnit.CaptureLog

    {dir, record_file, wrapper} = recorded_mock_acp(%{"MOCK_RECORD_INIT" => "1"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        question_request_module: Module.concat(Event, MissingQuestionRequest)
      )

    log =
      capture_log(fn ->
        assert :ok =
                 Provider.send_prompt(pid, %{
                   request_id: "req-el-off",
                   messages: [%{role: :user, content: "ELICIT_QUESTION"}]
                 })

        assert_receive {:agent_provider_event, "req-el-off", %Event.AgentEnd{}}, 2_000

        assert :ok =
                 Provider.send_prompt(pid, %{
                   request_id: "req-unk",
                   messages: [%{role: :user, content: "UNKNOWN_REQUEST"}]
                 })

        assert_receive {:agent_provider_event, "req-unk", %Event.AgentEnd{}}, 2_000
      end)

    assert log =~ "Unhandled ACP request: custom/unknown"
    records = wait_for_records(record_file, 4)
    init = Enum.find(records, &(&1["method"] == "initialize"))
    assert init["params"]["clientCapabilities"] == %{}

    el_resp = Enum.find(records, &(&1["method"] == "elicitation_response"))
    assert el_resp["response"]["error"]["code"] == -32_601

    unk_resp = Enum.find(records, &(&1["method"] == "unknown_response"))
    assert unk_resp["response"]["error"]["code"] == -32_601

    GenServer.stop(pid)
  end

  test "abort succeeds and new_session reports an error when ACP closes before exit is handled" do
    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary])
    Port.close(port)

    # Model the call running before the provider consumes the port's exit status.
    state = %{
      port: port,
      workdir: System.tmp_dir!(),
      idle_timeout_ms: 0,
      idle_timer_ref: nil,
      next_id: 4,
      pending_rpcs: %{3 => {:prompt, "req-closed"}},
      acp_session_id: "sess-1",
      active_request_id: "req-closed",
      active_prompt_rpc_id: 3,
      cancelling_rpc_ids: %{},
      queued_prompt: nil,
      pending_permissions: %{},
      pending_questions: %{"q-tc-1" => {"el-1", %{}}},
      resume_session_id: nil,
      last_acp_session_id: "sess-1",
      replaying?: false,
      token_usage: nil,
      denied_tool_calls: %{},
      tool_outputs: %{},
      active_tools: []
    }

    from = {self(), make_ref()}

    assert {:reply, :ok, %{active_request_id: nil}} =
             Provider.handle_call({:abort, "req-closed"}, from, state)

    assert {:reply, {:error, :port_closed}, _state} =
             Provider.handle_call(:new_session, from, state)
  end

  test "exits cleanly without ArgumentError if agy acp dies while a question is pending" do
    Process.flag(:trap_exit, true)
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        question_request_module: FakeQuestionRequest
      )

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-exit",
               messages: [%{role: :user, content: "ELICIT_THEN_EXIT"}]
             })

    assert_receive {:agent_provider_event, "req-exit", %FakeQuestionRequest{}}, 2_000

    assert_receive {:agent_provider_event, "req-exit", %Event.Error{kind: :provider_error}}, 2_000
    assert_receive {:agent_provider_event, "req-exit", %Event.AgentEnd{}}, 2_000
    assert_receive {:EXIT, ^pid, {:acp_exited, 2}}, 2_000
  end

  test "normalizes edit_file args and emits empty result instead of %{} when rawOutput is empty" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-edit",
               messages: [%{role: :user, content: "EDIT_FILE_EMPTY_OUTPUT"}]
             })

    assert_receive {:agent_provider_event, "req-edit", %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, "req-edit",
                    %Event.ToolStart{
                      tool_call_id: "edit-1",
                      name: "edit_file",
                      args: %{
                        "path" => "lib/protocol.ex",
                        "edits" => [%{"old_text" => "old_code", "new_text" => "new_code"}]
                      }
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-edit",
                    %Event.ToolEnd{
                      tool_call_id: "edit-1",
                      name: "edit_file",
                      outcome: :complete,
                      result: "",
                      is_error: false
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-edit", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  test "retains last reported diff output when completion update omits output" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-streamed-diff",
               messages: [%{role: :user, content: "EDIT_FILE_STREAMED_DIFF_THEN_STATUS_ONLY_END"}]
             })

    expected_diff = "file: lib/protocol.ex\n-old_line\n+new_line"

    assert_receive {:agent_provider_event, "req-streamed-diff",
                    %Event.ToolUpdate{
                      tool_call_id: "edit-2",
                      name: "edit_file",
                      partial_result: ^expected_diff
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-streamed-diff",
                    %Event.ToolEnd{
                      tool_call_id: "edit-2",
                      name: "edit_file",
                      outcome: :complete,
                      result: ^expected_diff,
                      is_error: false
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-streamed-diff", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  test "settles open tools with error ToolEnd before AgentEnd when turn finishes without closing them" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-unsettled-finish",
               messages: [%{role: :user, content: "UNSETTLED_TOOLS_FINISH"}]
             })

    assert_receive {:agent_provider_event, "req-unsettled-finish", %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, "req-unsettled-finish",
                    %Event.ToolStart{tool_call_id: "read-ok", name: "read_file"}},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-finish",
                    %Event.ToolStart{tool_call_id: "read-dropped", name: "read_file"}},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-finish",
                    %Event.ToolEnd{
                      tool_call_id: "read-ok",
                      outcome: :complete,
                      result: "contents",
                      is_error: false
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-finish",
                    %Event.ToolUpdate{
                      tool_call_id: "read-dropped",
                      partial_result: "partial output"
                    }},
                   2_000

    # Synthetic ToolEnd must arrive before AgentEnd and preserve the partial output.
    assert_receive {:agent_provider_event, "req-unsettled-finish",
                    %Event.ToolEnd{
                      tool_call_id: "read-dropped",
                      name: "read_file",
                      outcome: :error,
                      result:
                        "partial output\n\nTurn ended before the provider reported this tool's completion.",
                      is_error: true
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-finish", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  test "settles open tools before Error and AgentEnd when prompt RPC fails" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-unsettled-fail",
               messages: [%{role: :user, content: "UNSETTLED_TOOL_FAIL"}]
             })

    assert_receive {:agent_provider_event, "req-unsettled-fail",
                    %Event.ToolStart{tool_call_id: "cmd-dropped", name: "run_command"}},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-fail",
                    %Event.ToolEnd{
                      tool_call_id: "cmd-dropped",
                      name: "run_command",
                      outcome: :error,
                      result:
                        "Turn failed before the provider reported this tool's completion: upstream reset",
                      is_error: true
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-fail",
                    %Event.Error{message: "upstream reset"}},
                   2_000

    assert_receive {:agent_provider_event, "req-unsettled-fail", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  test "emits cancelled ToolEnd when ACP reports status cancelled" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-cancel-tool",
               messages: [%{role: :user, content: "CANCELLED_TOOL"}]
             })

    assert_receive {:agent_provider_event, "req-cancel-tool",
                    %Event.ToolStart{tool_call_id: "cmd-cancel", name: "run_command"}},
                   2_000

    assert_receive {:agent_provider_event, "req-cancel-tool",
                    %Event.ToolEnd{
                      tool_call_id: "cmd-cancel",
                      name: "run_command",
                      outcome: :cancelled,
                      result: "cancelled by server",
                      is_error: true
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-cancel-tool", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  test "settles denied tool without ACP update using Session's expected result and clears denied_tool_calls across turns" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-deny-no-end",
               messages: [%{role: :user, content: "DENIED_TOOL_NO_END"}]
             })

    assert_receive {:agent_provider_event, "req-deny-no-end",
                    %Event.ToolApproval{tool_call_id: "tc-deny", reply_to: reply_to}},
                   2_000

    send(reply_to, {:tool_approval_response, "tc-deny", :reject})

    assert_receive {:agent_provider_event, "req-deny-no-end",
                    %Event.ToolEnd{
                      tool_call_id: "tc-deny",
                      name: "run_command",
                      outcome: :denied,
                      result: "Tool rejected by user",
                      is_error: true
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-deny-no-end", %Event.AgentEnd{}}, 2_000

    # Reusing the same toolCallId in a subsequent turn must not be misclassified as :denied.
    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-reuse-id",
               messages: [%{role: :user, content: "REUSE_DENIED_ID_COMPLETE"}]
             })

    assert_receive {:agent_provider_event, "req-reuse-id",
                    %Event.ToolEnd{
                      tool_call_id: "tc-deny",
                      outcome: :complete,
                      result: "ok",
                      is_error: false
                    }},
                   2_000

    assert_receive {:agent_provider_event, "req-reuse-id", %Event.AgentEnd{}}, 2_000

    GenServer.stop(pid)
  end

  defp recorded_mock_acp(extra_env \\ %{}) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-antigravity-model-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    record_file = Path.join(dir, "model.jsonl")
    env = Map.put(extra_env, "MOCK_RECORD_FILE", record_file)
    {acp_dir, wrapper} = setup_mock_acp(env)
    on_exit(fn -> File.rm_rf(acp_dir) end)
    {dir, record_file, wrapper}
  end

  defp wait_for_records(path, expected_count, attempts \\ 40)
  defp wait_for_records(path, _expected_count, 0), do: read_records(path)

  defp wait_for_records(path, expected_count, attempts) do
    records = read_records(path)

    if length(records) >= expected_count do
      records
    else
      Process.sleep(25)
      wait_for_records(path, expected_count, attempts - 1)
    end
  end

  defp read_records(path) do
    if File.exists?(path) do
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
    else
      []
    end
  end

  defp setup_mock_acp(env \\ %{}) do
    dir =
      Path.join(System.tmp_dir!(), "minga-antigravity-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    script = Path.join(dir, "mock_acp.py")
    File.write!(script, @mock_acp)

    python = System.find_executable("python3")
    assert is_binary(python)

    exports =
      Enum.map_join(env, "\n", fn {k, v} ->
        "export #{k}=\"#{v}\""
      end)

    wrapper = Path.join(dir, "mock-agy")
    File.write!(wrapper, "#!/bin/sh\n#{exports}\nexec #{python} #{script}\n")
    File.chmod!(wrapper, 0o755)
    {dir, wrapper}
  end
end
