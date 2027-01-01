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

  defmodule LegacyTimeoutFormatter do
    def transcript_error_message(%Event.Error{kind: :unknown, message: message}, _provider),
      do: message
  end

  defmodule TimeoutFormatter do
    def transcript_error_message(%Event.Error{kind: :timeout, message: message}, _provider),
      do: message
  end

  defmodule LegacyTranscript do
  end

  defmodule NoReplayTranscript do
    def partial_answer(_transcript), do: ""
  end

  defmodule JobBackend do
    def list_jobs(%{session_pid: test}) do
      send(test, {:listing_jobs, self()})
      {:ok, []}
    end

    def start_job(%{session_pid: test}, "in-flight", _opts) do
      send(test, {:waiting_for_job, self()})

      receive do
        :finish_job -> {:ok, %{job_id: "in-flight-job"}}
      end
    end

    def start_job(%{session_pid: test}, command, opts) do
      send(test, {:job_started, command})
      if name = opts[:name], do: send(test, {:named_job, name})
      {:ok, %{job_id: "earlier-job"}}
    end

    def cancel_job(%{session_pid: test}, job_id) do
      send(test, {:job_cancelled, job_id})
      {:ok, %{job_id: job_id}}
    end
  end

  @mock_acp """
  import json, os, sys, time

  session_counter = 0
  held_prompts = {}
  cancel_mode = os.environ.get("MOCK_CANCEL_MODE")
  cancel_gate = os.environ.get("MOCK_CANCEL_GATE")
  cancel_probe = os.environ.get("MOCK_CANCEL_PROBE") == "1"
  rebind_gate = os.environ.get("MOCK_REBIND_GATE")
  rebind_session_id = os.environ.get("MOCK_REBIND_SESSION_ID")
  exit_on_rebind = os.environ.get("MOCK_EXIT_ON_REBIND") == "1"
  restore_failure_file = os.environ.get("MOCK_RESTORE_FAILURE_FILE")
  restore_failure_gate = os.environ.get("MOCK_RESTORE_FAILURE_GATE")
  prompt_gate = os.environ.get("MOCK_PROMPT_GATE")
  stall_setup = os.environ.get("MOCK_STALL_SETUP")
  load_support = os.environ.get("MOCK_LOAD_SUPPORT", "1") == "1"
  record_prompts = os.environ.get("MOCK_RECORD_PROMPTS") == "1"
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

  def wait_for_gate(path):
      for _ in range(200):
          if os.path.exists(path):
              break
          time.sleep(0.01)

  def update(sid, payload):
      print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": payload}}), flush=True)

  def text_delta(sid, text):
      update(sid, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}})

  def reply(mid, result):
      print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": result}), flush=True)

  def rpc_error(mid, error):
      print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": error}), flush=True)

  def permission(sid, rpc_id, call_id):
      print(json.dumps({"jsonrpc": "2.0", "id": rpc_id, "method": "session/request_permission",
          "params": {"sessionId": sid, "toolCall": {"toolCallId": call_id, "name": "run_command"},
                     "options": [{"optionId": "allow", "kind": "allow_once"}]}}), flush=True)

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

  def fail_restore(mid, method):
      if not restore_failure_file or not os.path.exists(restore_failure_file):
          return False
      with open(restore_failure_file) as f:
          failure = json.load(f).get(method)
      if failure is None:
          return False
      if restore_failure_gate:
          wait_for_gate(restore_failure_gate)
      if failure == "exit":
          sys.exit(2)
      elif failure == "empty":
          reply(mid, session_payload(""))
      elif failure != "stall":
          rpc_error(mid, failure)
      return True

  def finish_rebind(mid, sid):
      if rebind_gate:
          wait_for_gate(rebind_gate)
      if exit_on_rebind:
          sys.exit(2)
      reply(mid, session_payload(rebind_session_id or sid))
      if rebind_gate:
          print(json.dumps({"jsonrpc": "2.0", "id": "after-rebind", "method": "custom/probe", "params": {}}), flush=True)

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
          if stall_setup == "initialize":
              continue
          caps = {
              "loadSession": load_support,
              "promptCapabilities": {"image": image_support},
              "mcpCapabilities": {"http": mcp_http_support},
              "sessionCapabilities": {
                  **({"load": {}} if load_support else {}),
                  "fork": {},
                  **({"resume": {}} if resume_support else {})
              }
          }
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": caps}}), flush=True)
      elif method == "session/new":
          record_event({"method": method, "params": msg.get("params", {})})
          if fail_restore(mid, method):
              continue
          session_counter += 1
          sid = f"sess-{session_counter}"
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": session_payload(sid)}), flush=True)
      elif method == "session/cancel":
          record_event({"method": method, "params": msg.get("params", {})})
          sid = msg["params"]["sessionId"]
          cancelled = held_prompts.pop(sid, None)
          if cancelled is not None:
              if cancel_mode == "exit":
                  wait_for_gate(cancel_gate)
                  sys.exit(2)
              elif cancel_mode == "delayed":
                  wait_for_gate(cancel_gate)
                  text_delta(sid, "LATE RETIRED TEXT")
                  permission(sid, "retired-permission", "retired-tool")
                  reply(cancelled, {"status": "not_terminal"})
                  text_delta(sid, "LATE TEXT AFTER MALFORMED REPLY")
                  reply(cancelled, {"stopReason": "cancelled", "usage": {"outputTokens": 1000}})
                  if cancel_probe:
                      print(json.dumps({"jsonrpc": "2.0", "id": "after-cancel", "method": "custom/probe", "params": {}}), flush=True)
              elif cancel_mode != "ignore":
                  reply(cancelled, {"stopReason": "cancelled"})
      elif method == "session/resume":
          record_event({"method": method, "params": msg.get("params", {})})
          if stall_setup == "resume" or fail_restore(mid, method):
              continue
          sid = msg["params"]["sessionId"]
          if sid == "missing-sess":
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Session not found"}}), flush=True)
          else:
              finish_rebind(mid, sid)
      elif method == "session/load":
          record_event({"method": method, "params": msg.get("params", {})})
          if fail_restore(mid, method):
              continue
          sid = msg["params"]["sessionId"]
          if sid == "missing-sess":
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32603, "message": "Session not found"}}), flush=True)
          else:
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "REPLAYED_HISTORY"}}}}), flush=True)
              finish_rebind(mid, sid)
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
          if stall_setup == "config" or fail_restore(mid, method):
              continue
          error = set_config(params.get("configId"), params.get("value"))
          if error:
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": error}}), flush=True)
          else:
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": params.get("sessionId"), "update": {"sessionUpdate": "config_option_update", "configOptions": config_options()}}}), flush=True)
              reply(mid, {"configOptions": config_options()})
          if cancel_mode == "progress" and params["sessionId"] in held_prompts:
              text_delta(params["sessionId"], "Still responding")
      elif method == "session/prompt":
          sid = msg["params"]["sessionId"]
          blocks = msg["params"]["prompt"]
          text = blocks[0].get("text", "")
          if record_prompts:
              record_event({"method": method, "params": msg["params"]})
          if text == "RPC_TIMEOUT_WITHOUT_TOOLS":
              rpc_error(mid, {"code": -32603, "message": "Upstream failed", "data": {"status": "DEADLINE_EXCEEDED"}})
          elif text in ("RPC_TIMEOUT", "HOLD_TIMEOUT"):
              text_delta(sid, "Partial answer")
              update(sid, {"sessionUpdate": "tool_call", "toolCallId": "effect", "name": "run_command"})
              update(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "effect",
                           "name": "run_command", "status": "in_progress", "rawOutput": {"output": "partial tool output"}})
              if text == "RPC_TIMEOUT":
                  rpc_error(mid, {"code": -32603, "message": "Upstream failed", "data": {"status": "DEADLINE_EXCEEDED"}})
              else:
                  held_prompts[sid] = mid
                  reply(mid, {"status": "not_terminal"})
          elif text == "HOLD_ENDPOINT_REPLY":
              text_delta(sid, "Partial answer")
              wait_for_gate(prompt_gate)
              text_delta(sid, "LATE PROMPT TEXT")
              reply(mid, {"stopReason": "end_turn"})
              print(json.dumps({"jsonrpc": "2.0", "id": "after-prompt", "method": "custom/probe", "params": {}}), flush=True)
          elif text == "QUOTA_ERROR":
              rpc_error(mid, {"code": 429, "message": "Daily quota exhausted; the request timed out"})
          elif text == "RATE_ERROR":
              rpc_error(mid, {"code": 429, "message": "Too many requests; the request timed out"})
          elif text == "AUTH_TIMEOUT_ERROR":
              rpc_error(mid, {"code": 401, "message": "Request timed out during sign in"})
          elif text == "TOOL_TIMEOUT_ERROR":
              rpc_error(mid, {"code": -32000, "message": "Tool execution timed out"})
          elif text == "RPC_CANCELLED":
              reply(mid, {"stopReason": "cancelled"})
          elif text == "AUTH_ERROR":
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
          elif text in ("ELICIT_QUESTION", "ELICIT_SCOPE", "ELICIT_THEN_HOLD"):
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
              if text == "ELICIT_THEN_HOLD":
                  held_prompts[sid] = mid
              else:
                  reply(mid, {"stopReason": "end_turn"})
          elif text == "REPEAT_APPROVAL":
              permission(sid, "first-offer", "reused-tool")
              permission(sid, "pending-duplicate", "reused-tool")
              for _ in range(2):
                  response = json.loads(sys.stdin.readline())
                  record_event({"method": "permission_response", "response": response})
              permission(sid, "resolved-duplicate", "reused-tool")
              response = json.loads(sys.stdin.readline())
              record_event({"method": "permission_response", "response": response})
              reply(mid, {"stopReason": "end_turn"})
          elif text == "APPROVAL_ONLY":
              permission(sid, "perm-once", "reused-tool")
              response = json.loads(sys.stdin.readline())
              record_event({"method": "permission_response", "response": response})
              reply(mid, {"stopReason": "end_turn"})
          elif text == "APPROVAL_THEN_HOLD":
              permission(sid, "perm-hold", "approval")
              response = json.loads(sys.stdin.readline())
              record_event({"method": "permission_response", "response": response})
              held_prompts[sid] = mid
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
              option = resp["result"]["outcome"].get("optionId", "cancelled")
              status = {"deny": "failed", "cancelled": "cancelled"}.get(option, "completed")
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tc1", "name": "run_command", "status": status, "rawOutput": {"output": option}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Done."}}}}), flush=True)
              print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 10, "outputTokens": 5, "cachedReadTokens": 2, "cachedWriteTokens": 0}}}), flush=True)
      elif mid == "retired-permission":
          record_event({"method": "permission_response", "response": msg})
      elif mid in ("after-cancel", "after-rebind", "after-prompt"):
          record_event({"method": "late_reply_processed", "response": msg})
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

  test "reports an ACP prompt timeout without replaying or losing partial answer and tool output" do
    {dir, records, wrapper} = recorded_mock_acp(%{"MOCK_RECORD_PROMPTS" => "1"})
    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok = send_test_prompt(pid, "rpc-timeout", "RPC_TIMEOUT")
    assert_timeout_progress("rpc-timeout")

    assert_receive {:agent_provider_event, "rpc-timeout",
                    %Event.ToolEnd{tool_call_id: "effect", outcome: :error, result: result}},
                   2_000

    assert result =~ "partial tool output"
    assert result =~ "before the provider reported this tool's completion"
    assert_timeout_ended("rpc-timeout", "Upstream failed")
    assert {:ok, %{is_streaming: false}} = Provider.get_state(pid)

    assert :ok = send_test_prompt(pid, "follow-up", "NEW_SESSION_ECHO")
    assert_receive {:agent_provider_event, "follow-up", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "follow-up", %Event.AgentEnd{}}, 2_000
    assert prompt_records(records) == [{"sess-1", "RPC_TIMEOUT"}, {"sess-1", "NEW_SESSION_ECHO"}]
    refute_received {:agent_provider_event, "rpc-timeout", _event}

    GenServer.stop(pid)
  end

  @timeout_guidance "Antigravity did not finish its response before the deadline. Review any unfinished tool calls before sending a follow-up."

  for {host, modules, kind, message} <- [
        {"before #6703", {LegacyTimeoutFormatter, LegacyTranscript}, :unknown, @timeout_guidance},
        {"#6703 without #6709", {TimeoutFormatter, LegacyTranscript}, :unknown,
         @timeout_guidance},
        {"with #6709", {TimeoutFormatter, NoReplayTranscript}, :timeout, "Upstream failed"}
      ] do
    test "uses safe timeout events on Minga #{host} when the CLI reports no tools" do
      {dir, records, wrapper} = recorded_mock_acp(%{"MOCK_RECORD_PROMPTS" => "1"})

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          timeout_host: unquote(modules)
        )

      assert :ok = send_test_prompt(pid, "host-timeout", "RPC_TIMEOUT_WITHOUT_TOOLS")
      assert_receive {:agent_provider_event, "host-timeout", %Event.AgentStart{}}, 2_000
      kind = unquote(kind)
      message = unquote(message)

      assert_receive {:agent_provider_event, "host-timeout",
                      %Event.Error{kind: ^kind, recovery: nil, message: ^message}},
                     2_000

      assert_receive {:agent_provider_event, "host-timeout", %Event.AgentEnd{}}, 2_000
      refute_received {:agent_provider_event, "host-timeout", %Event.ToolStart{}}
      assert prompt_records(records) == [{"sess-1", "RPC_TIMEOUT_WITHOUT_TOOLS"}]
      GenServer.stop(pid)
    end
  end

  test "fences late ACP output until the exact prompt has a terminal reply" do
    gate =
      Path.join(
        System.tmp_dir!(),
        "antigravity-cancel-gate-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm(gate) end)

    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_CANCEL_MODE" => "delayed",
        "MOCK_CANCEL_GATE" => gate,
        "MOCK_RECORD_PROMPTS" => "1"
      })

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        prompt_timeout_ms: 150
      )

    assert :ok = send_test_prompt(pid, "local-timeout", "HOLD_TIMEOUT")
    assert_timeout_progress("local-timeout")

    assert_receive {:agent_provider_event, "local-timeout",
                    %Event.ToolEnd{tool_call_id: "effect", outcome: :error, result: result}},
                   2_000

    assert result =~ "partial tool output"
    assert_timeout_ended("local-timeout", "Antigravity stopped responding during the prompt.")
    assert {:ok, %{is_streaming: false}} = Provider.get_state(pid)

    assert :ok = send_test_prompt(pid, "follow-up", "NEW_SESSION_ECHO")
    assert_receive {:agent_provider_event, "follow-up", %Event.AgentStart{}}, 2_000

    # Release late chunks and a malformed reply before the exact terminal acknowledgement.
    File.touch!(gate)

    assert_receive {:agent_provider_event, "follow-up", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "follow-up", %Event.AgentEnd{usage: nil}}, 2_000
    refute_received {:agent_provider_event, "follow-up", _event}
    refute_received {:agent_provider_event, "local-timeout", _event}

    assert [
             %{"method" => "session/new"},
             %{"method" => "session/prompt"},
             %{"method" => "session/cancel", "params" => %{"sessionId" => "sess-1"}},
             %{
               "method" => "permission_response",
               "response" => %{"result" => %{"outcome" => %{"outcome" => "cancelled"}}}
             },
             %{"method" => "session/prompt"}
           ] = read_records(records)

    assert prompt_records(records) == [{"sess-1", "HOLD_TIMEOUT"}, {"sess-1", "NEW_SESSION_ECHO"}]
    GenServer.stop(pid)
  end

  test "refuses a queued prompt without replacing a CLI that never acknowledges cancellation" do
    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_CANCEL_MODE" => "ignore",
        "MOCK_RECORD_INIT" => "1",
        "MOCK_RECORD_PROMPTS" => "1"
      })

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        prompt_timeout_ms: 150
      )

    assert :ok = send_test_prompt(pid, "unresponsive", "HOLD_TIMEOUT")
    assert_timeout_progress("unresponsive")
    assert_receive {:agent_provider_event, "unresponsive", %Event.ToolEnd{}}, 2_000
    assert_timeout_ended("unresponsive", "Antigravity stopped responding during the prompt.")

    assert :ok = send_test_prompt(pid, "follow-up", "NEW_SESSION_ECHO")
    assert_refused("follow-up", "Antigravity did not confirm that the previous prompt ended")

    assert Enum.map(read_records(records), & &1["method"]) == [
             "initialize",
             "session/new",
             "session/prompt",
             "session/cancel"
           ]

    assert prompt_records(records) == [{"sess-1", "HOLD_TIMEOUT"}]
    assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
    assert_refused("still-fenced", "Antigravity did not confirm that the previous prompt ended")
    assert {:error, reason} = Provider.new_session(pid)
    assert reason =~ "did not confirm"
    refute_received {:agent_provider_event, "unresponsive", _event}

    GenServer.stop(pid)
  end

  test "keeps an unconfirmed cancellation quarantined when the CLI exits" do
    gate =
      Path.join(System.tmp_dir!(), "antigravity-exit-gate-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(gate) end)

    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_CANCEL_MODE" => "exit",
        "MOCK_CANCEL_GATE" => gate,
        "MOCK_RECORD_INIT" => "1",
        "MOCK_RECORD_PROMPTS" => "1"
      })

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        prompt_timeout_ms: 150
      )

    hold_help_turn(pid, "timeout")
    assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")
    assert :ok = send_test_prompt(pid, "queued", "NEW_SESSION_ECHO")
    File.touch!(gate)

    assert_refused("queued", "exited with status 2 without confirming")
    assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
    assert_refused("still-fenced", "exited with status 2 without confirming")
    assert {:error, reason} = Provider.new_session(pid)
    assert reason =~ "without confirming"
    assert {:ok, %{is_streaming: false}} = Provider.get_state(pid)

    assert Enum.map(read_records(records), & &1["method"]) == [
             "initialize",
             "session/new",
             "session/prompt",
             "session/cancel"
           ]

    GenServer.stop(pid)
  end

  test "refuses same-prompt repeats of pending or already resolved permission tool IDs" do
    {dir, records, wrapper} = recorded_mock_acp()
    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok = send_test_prompt(pid, "repeated", "REPEAT_APPROVAL")

    assert_receive {:agent_provider_event, "repeated",
                    %Event.ToolApproval{tool_call_id: "reused-tool", reply_to: offer}},
                   2_000

    send(offer, {:tool_approval_response, "reused-tool", :approve})
    assert_receive {:agent_provider_event, "repeated", %Event.AgentEnd{}}, 2_000
    refute_received {:agent_provider_event, "repeated", %Event.ToolApproval{}}

    assert Map.new(
             for %{"method" => "permission_response", "response" => response} <-
                   read_records(records),
                 do: {response["id"], response["result"]["outcome"]}
           ) == %{
             "first-offer" => %{"outcome" => "selected", "optionId" => "allow"},
             "pending-duplicate" => %{"outcome" => "cancelled"},
             "resolved-duplicate" => %{"outcome" => "cancelled"}
           }

    GenServer.stop(pid)
  end

  test "rejects without an explicit reject option and never applies an old approval to a reused tool ID" do
    {dir, records, wrapper} = recorded_mock_acp()
    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok = send_test_prompt(pid, "first", "APPROVAL_ONLY")

    assert_receive {:agent_provider_event, "first",
                    %Event.ToolApproval{tool_call_id: "reused-tool", reply_to: old_offer}},
                   2_000

    send(old_offer, {:tool_approval_response, "reused-tool", {:reject, "Denied"}})
    assert_receive {:agent_provider_event, "first", %Event.AgentEnd{}}, 2_000

    assert :ok = send_test_prompt(pid, "second", "APPROVAL_ONLY")

    assert_receive {:agent_provider_event, "second",
                    %Event.ToolApproval{tool_call_id: "reused-tool", reply_to: new_offer}},
                   2_000

    send(old_offer, {:tool_approval_response, "reused-tool", :approve})
    send(new_offer, {:tool_approval_response, "reused-tool", :reject})
    send(new_offer, {:tool_approval_response, "reused-tool", :approve})
    assert_receive {:agent_provider_event, "second", %Event.AgentEnd{}}, 2_000

    responses = read_records(records)

    outcomes =
      for %{"method" => "permission_response", "response" => response} <- responses do
        response["result"]["outcome"]
      end

    assert outcomes == [%{"outcome" => "cancelled"}, %{"outcome" => "cancelled"}]

    GenServer.stop(pid)
  end

  test "bounds stalled initialization, resume and initial configuration without sending a prompt" do
    for stage <- ["initialize", "resume", "config"] do
      {dir, records, wrapper} =
        recorded_mock_acp(%{
          "MOCK_RECORD_INIT" => "1",
          "MOCK_RECORD_PROMPTS" => "1",
          "MOCK_STALL_SETUP" => stage
        })

      opts = [
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        setup_timeout_ms: 300,
        resume_session_id: if(stage == "resume", do: "existing"),
        model: if(stage == "config", do: "gemini-4-carbon")
      ]

      {:ok, pid} = Provider.start_link(opts)
      assert :ok = send_test_prompt(pid, stage, "NEW_SESSION_ECHO")
      assert_refused(stage, "Antigravity did not finish session setup")
      assert prompt_records(records) == []
      GenServer.stop(pid)
    end
  end

  test "a timeout revokes the old MCP endpoint, preserves earlier jobs and rebinds before a follow-up" do
    {dir, records, wrapper} =
      recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_PROMPTS" => "1"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        mcp_backend: JobBackend,
        prompt_timeout_ms: 200
      )

    [session] = wait_for_records(records, 1)
    old = recorded_endpoint(session)
    assert :ok = send_test_prompt(pid, "earlier", "Run")

    assert_receive {:agent_provider_event, "earlier",
                    %Event.ToolApproval{tool_call_id: id, reply_to: reply_to}},
                   2_000

    assert %{"result" => %{"content" => [%{"text" => _text}]}} =
             HTTPClient.tool(old, "start", "minga_start_job", %{"command" => "earlier"})

    assert_receive {:job_started, "earlier"}
    send(reply_to, {:tool_approval_response, id, :approve})
    assert_receive {:agent_provider_event, "earlier", %Event.AgentEnd{}}, 2_000

    # An already opened transport must not gain authority from the next prompt.
    {:ok, delayed} = :gen_tcp.connect({127, 0, 0, 1}, old.port, [:binary, active: false])
    hold_help_turn(pid, "timeout")
    assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")
    assert :ok = send_test_prompt(pid, "follow-up", "Run")

    assert_receive {:agent_provider_event, "follow-up",
                    %Event.ToolApproval{tool_call_id: ^id, reply_to: new_offer}},
                   2_000

    rebind = Enum.find(read_records(records), &(&1["method"] == "session/resume"))
    assert rebind["params"]["sessionId"] == "sess-1"
    assert recorded_endpoint(rebind).token != old.token

    assert_delayed_call_refused(delayed, old, "minga_cancel_job", %{"job_id" => "earlier-job"})

    assert {:error, :econnrefused} =
             HTTPClient.tool(old, "stale-help", "minga_help", @command_query)

    refute_received {:job_cancelled, "earlier-job"}

    send(new_offer, {:tool_approval_response, id, :approve})
    assert_receive {:agent_provider_event, "follow-up", %Event.AgentEnd{}}, 2_000

    assert prompt_records(records) == [
             {"sess-1", "Run"},
             {"sess-1", "HOLD_HELP"},
             {"sess-1", "Run"}
           ]

    GenServer.stop(pid)
    refute_received {:job_cancelled, "earlier-job"}
  end

  test "does not rebind or dispatch while an admitted local tool is still unconfirmed" do
    {dir, records, wrapper} =
      recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_PROMPTS" => "1"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        mcp_backend: JobBackend,
        prompt_timeout_ms: 150,
        setup_timeout_ms: 300
      )

    [session] = wait_for_records(records, 1)
    old = recorded_endpoint(session)
    hold_help_turn(pid, "blocked")

    job =
      Task.async(fn ->
        HTTPClient.tool(old, "job", "minga_start_job", %{"command" => "in-flight"})
      end)

    assert_receive {:waiting_for_job, owner}, 2_000
    retired = Process.monitor(owner)

    assert_timeout_ended("blocked", "Antigravity stopped responding during the prompt.")
    assert :ok = send_test_prompt(pid, "follow-up", "NEW_SESSION_ECHO")

    assert_refused(
      "follow-up",
      "Antigravity did not confirm that the previous IDE tool endpoint stopped"
    )

    assert Enum.map(read_records(records), & &1["method"]) == [
             "session/new",
             "session/prompt",
             "session/cancel"
           ]

    send(owner, :finish_job)
    _job_response = Task.await(job)
    assert_receive {:DOWN, ^retired, :process, ^owner, :normal}, 2_000
    refute_received {:job_cancelled, "in-flight-job"}
    GenServer.stop(pid)
  end

  test "losing a current endpoint with an in-flight job quarantines the active prompt and its late reply" do
    gate =
      Path.join(
        System.tmp_dir!(),
        "antigravity-prompt-gate-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm(gate) end)

    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_MCP_HTTP" => "1",
        "MOCK_RECORD_PROMPTS" => "1",
        "MOCK_PROMPT_GATE" => gate
      })

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        mcp_backend: JobBackend,
        prompt_timeout_ms: 0
      )

    [session] = wait_for_records(records, 1)
    endpoint = recorded_endpoint(session)
    assert :ok = send_test_prompt(pid, "active", "HOLD_ENDPOINT_REPLY")
    assert_receive {:agent_provider_event, "active", %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, "active", %Event.TextDelta{delta: "Partial answer"}},
                   2_000

    job =
      Task.async(fn ->
        HTTPClient.tool(endpoint, "job", "minga_start_job", %{"command" => "in-flight"})
      end)

    assert_receive {:waiting_for_job, owner}, 2_000
    Process.exit(owner, :kill)

    assert_receive {:agent_provider_event, "active",
                    %Event.Error{kind: :provider_error, recovery: nil, message: message}},
                   2_000

    assert message =~ "IDE tool endpoint exited unexpectedly during the prompt"
    assert_receive {:agent_provider_event, "active", %Event.AgentEnd{usage: nil}}, 2_000

    File.touch!(gate)
    assert List.last(wait_for_records(records, 3))["method"] == "late_reply_processed"
    refute_received {:agent_provider_event, "active", _event}

    assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
    assert_refused("still-fenced", "IDE tool endpoint exited unexpectedly")
    assert prompt_records(records) == [{"sess-1", "HOLD_ENDPOINT_REPLY"}]
    assert {:error, reason} = Task.await(job)
    assert reason in [:closed, :econnreset]
    refute_received {:job_cancelled, _job_id}
    GenServer.stop(pid)
  end

  test "idle endpoint loss keeps prior named jobs while deliberate retirement cleans up" do
    for shutdown <- [:unexpected, :deliberate] do
      {dir, records, wrapper} =
        recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_PROMPTS" => "1"})

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          mcp_backend: JobBackend
        )

      [session] = wait_for_records(records, 1)
      endpoint = recorded_endpoint(session)
      assert :ok = send_test_prompt(pid, "earlier", "Run")

      assert_receive {:agent_provider_event, "earlier",
                      %Event.ToolApproval{tool_call_id: id, reply_to: reply_to}},
                     2_000

      assert %{"result" => %{"content" => [%{"text" => _text}]}} =
               HTTPClient.tool(endpoint, "named", "minga_start_job", %{
                 "command" => "serve",
                 "name" => "preview"
               })

      assert_receive {:named_job, "preview"}
      send(reply_to, {:tool_approval_response, id, :approve})
      assert_receive {:agent_provider_event, "earlier", %Event.AgentEnd{}}, 2_000
      assert {:ok, %{is_streaming: false}} = Provider.get_state(pid)

      case shutdown do
        :unexpected ->
          assert %{"result" => %{"content" => [%{"text" => "[]"}]}} =
                   HTTPClient.tool(endpoint, "list", "minga_list_jobs", %{})

          assert_receive {:listing_jobs, owner}, 2_000
          assert :ok = GenServer.stop(owner, :normal)
          refute_received {:job_cancelled, "earlier-job"}
          refute_received {:agent_provider_event, _, %Event.Error{}}

          assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
          assert_refused("still-fenced", "IDE tool endpoint exited unexpectedly")
          assert prompt_records(records) == [{"sess-1", "Run"}]

        :deliberate ->
          assert :ok = Provider.new_session(pid)
          assert_receive {:job_cancelled, "earlier-job"}, 2_000
      end

      GenServer.stop(pid)
    end
  end

  test "an abnormal endpoint exit cannot confirm that an admitted job drained" do
    {dir, records, wrapper} =
      recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_PROMPTS" => "1"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        mcp_backend: JobBackend,
        prompt_timeout_ms: 150
      )

    [session] = wait_for_records(records, 1)
    endpoint = recorded_endpoint(session)
    hold_help_turn(pid, "timeout")

    job =
      Task.async(fn ->
        HTTPClient.tool(endpoint, "job", "minga_start_job", %{"command" => "in-flight"})
      end)

    assert_receive {:waiting_for_job, owner}, 2_000
    assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")
    assert :ok = send_test_prompt(pid, "queued", "NEW_SESSION_ECHO")

    Process.exit(owner, :kill)
    assert_refused("queued", "previous IDE tool endpoint exited without confirming")
    assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
    assert_refused("still-fenced", "previous IDE tool endpoint exited without confirming")
    assert {:error, reason} = Provider.new_session(pid)
    assert reason =~ "without confirming"

    assert Enum.map(read_records(records), & &1["method"]) == [
             "session/new",
             "session/prompt",
             "session/cancel"
           ]

    assert {:error, reason} = Task.await(job)
    assert reason in [:closed, :econnreset]
    refute_received {:job_cancelled, _job_id}
    GenServer.stop(pid)
  end

  test "a CLI exit during replacement resume or load refuses work without exiting the provider" do
    for {resume_support, method} <- [{"1", "session/resume"}, {"0", "session/load"}] do
      gate =
        Path.join(
          System.tmp_dir!(),
          "antigravity-rebind-exit-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm(gate) end)

      {dir, records, wrapper} =
        recorded_mock_acp(%{
          "MOCK_MCP_HTTP" => "1",
          "MOCK_RESUME_SUPPORT" => resume_support,
          "MOCK_RECORD_INIT" => "1",
          "MOCK_RECORD_PROMPTS" => "1",
          "MOCK_EXIT_ON_REBIND" => "1",
          "MOCK_REBIND_GATE" => gate
        })

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          mcp_backend: JobBackend,
          prompt_timeout_ms: 150
        )

      [_, session] = wait_for_records(records, 2)
      old = recorded_endpoint(session)
      hold_help_turn(pid, "timeout")
      assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")
      assert :ok = send_test_prompt(pid, "queued", "NEW_SESSION_ECHO")

      assert [_, _, _, _, %{"method" => ^method} = rebind] = wait_for_records(records, 5)
      replacement = recorded_endpoint(rebind)
      assert replacement.token != old.token

      assert %{"result" => %{"content" => [%{"text" => "[]"}]}} =
               HTTPClient.tool(replacement, "list", "minga_list_jobs", %{})

      assert_receive {:listing_jobs, endpoint}, 2_000
      monitor = Process.monitor(endpoint)
      File.touch!(gate)

      assert_refused("queued", "exited with status 2 before reconnecting its IDE tools")
      assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}, 2_000

      assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
      assert_refused("still-fenced", "exited with status 2 before reconnecting its IDE tools")
      assert {:error, reason} = Provider.new_session(pid)
      assert reason =~ "before reconnecting"
      assert {:ok, %{is_streaming: false}} = Provider.get_state(pid)

      assert Enum.map(read_records(records), & &1["method"]) == [
               "initialize",
               "session/new",
               "session/prompt",
               "session/cancel",
               method
             ]

      GenServer.stop(pid)
    end
  end

  test "losing a replacement endpoint fences its late resume or load success" do
    for {resume_support, method} <- [{"1", "session/resume"}, {"0", "session/load"}] do
      gate =
        Path.join(
          System.tmp_dir!(),
          "antigravity-rebind-gate-#{System.unique_integer([:positive])}"
        )

      on_exit(fn -> File.rm(gate) end)

      {dir, records, wrapper} =
        recorded_mock_acp(%{
          "MOCK_MCP_HTTP" => "1",
          "MOCK_RESUME_SUPPORT" => resume_support,
          "MOCK_RECORD_PROMPTS" => "1",
          "MOCK_REBIND_GATE" => gate
        })

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          mcp_backend: JobBackend,
          prompt_timeout_ms: 150
        )

      hold_help_turn(pid, "timeout")
      assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")
      assert :ok = send_test_prompt(pid, "queued", "NEW_SESSION_ECHO")

      assert [_, _, _, %{"method" => ^method} = rebind] = wait_for_records(records, 4)
      endpoint = recorded_endpoint(rebind)

      assert %{"result" => %{"content" => [%{"text" => "[]"}]}} =
               HTTPClient.tool(endpoint, "list", "minga_list_jobs", %{})

      assert_receive {:listing_jobs, replacement}, 2_000

      Process.exit(replacement, :kill)
      assert_refused("queued", "replacement IDE tool endpoint stopped")
      File.touch!(gate)
      assert List.last(wait_for_records(records, 5))["method"] == "late_reply_processed"

      assert :ok = send_test_prompt(pid, "still-fenced", "NEW_SESSION_ECHO")
      assert_refused("still-fenced", "replacement IDE tool endpoint stopped")
      assert prompt_records(records) == [{"sess-1", "HOLD_HELP"}]
      GenServer.stop(pid)
    end
  end

  test "uses negotiated session/load to rebind when resume is unavailable" do
    {dir, records, wrapper} =
      recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1", "MOCK_RESUME_SUPPORT" => "0"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        prompt_timeout_ms: 150
      )

    hold_help_turn(pid, "timeout")
    assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")
    assert :ok = send_test_prompt(pid, "loaded", "NEW_SESSION_ECHO")
    assert_receive {:agent_provider_event, "loaded", %Event.AgentStart{}}, 2_000
    assert_receive {:agent_provider_event, "loaded", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "loaded", %Event.AgentEnd{}}, 2_000
    refute_received {:agent_provider_event, "loaded", %Event.TextDelta{delta: "REPLAYED_HISTORY"}}
    assert [session, _, load] = read_records(records)
    assert load["method"] == "session/load"
    assert recorded_endpoint(load).token != recorded_endpoint(session).token
    GenServer.stop(pid)
  end

  test "does not send a follow-up when MCP rebinding is unsupported or its reply stalls" do
    for failure <- [:unsupported, :stalled] do
      env =
        if failure == :unsupported,
          do: %{"MOCK_RESUME_SUPPORT" => "0", "MOCK_LOAD_SUPPORT" => "0"},
          else: %{"MOCK_STALL_SETUP" => "resume"}

      {dir, records, wrapper} =
        recorded_mock_acp(Map.merge(env, %{"MOCK_MCP_HTTP" => "1", "MOCK_RECORD_PROMPTS" => "1"}))

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          prompt_timeout_ms: 150,
          setup_timeout_ms: 300,
          idle_timeout_ms: if(failure == :unsupported, do: 200, else: 0)
        )

      port = :sys.get_state(pid).port
      port_monitor = :erlang.monitor(:port, port)
      hold_help_turn(pid, "timeout")
      assert_timeout_ended("timeout", "Antigravity stopped responding during the prompt.")

      if failure == :unsupported do
        assert_receive {:DOWN, ^port_monitor, :port, ^port, _reason}, 2_000
      end

      assert :ok = send_test_prompt(pid, "follow-up", "NEW_SESSION_ECHO")

      expected =
        if failure == :unsupported,
          do: "does not support reconnecting",
          else: "did not finish session setup"

      assert_refused("follow-up", expected)
      assert prompt_records(records) == [{"sess-1", "HOLD_HELP"}]
      assert Enum.count(read_records(records), &(&1["method"] == "session/new")) == 1

      GenServer.stop(pid)
    end
  end

  test "acknowledged Stop reaps the idle CLI and requires fresh IDE credentials on wake" do
    gate =
      Path.join(System.tmp_dir!(), "antigravity-stop-gate-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm(gate) end)

    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_MCP_HTTP" => "1",
        "MOCK_CANCEL_MODE" => "delayed",
        "MOCK_CANCEL_GATE" => gate,
        "MOCK_CANCEL_PROBE" => "1",
        "MOCK_RECORD_PROMPTS" => "1"
      })

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        mcp_backend: JobBackend,
        prompt_timeout_ms: 0,
        idle_timeout_ms: 400
      )

    port = :sys.get_state(pid).port
    port_monitor = :erlang.monitor(:port, port)
    [session] = wait_for_records(records, 1)
    old = recorded_endpoint(session)
    assert :ok = send_test_prompt(pid, "earlier", "Run")

    assert_receive {:agent_provider_event, "earlier",
                    %Event.ToolApproval{tool_call_id: id, reply_to: reply_to}},
                   2_000

    assert %{"result" => %{"content" => [%{"text" => _text}]}} =
             HTTPClient.tool(old, "named", "minga_start_job", %{
               "command" => "earlier",
               "name" => "preview"
             })

    assert_receive {:named_job, "preview"}
    send(reply_to, {:tool_approval_response, id, :approve})
    assert_receive {:agent_provider_event, "earlier", %Event.AgentEnd{}}, 2_000

    hold_help_turn(pid, "stop")
    assert_receive {:agent_provider_event, "stop", %Event.AgentStart{}}
    {:ok, delayed} = :gen_tcp.connect({127, 0, 0, 1}, old.port, [:binary, active: false])

    job =
      Task.async(fn ->
        HTTPClient.tool(old, "job", "minga_start_job", %{"command" => "in-flight"})
      end)

    assert_receive {:waiting_for_job, owner}, 2_000
    endpoint_monitor = Process.monitor(owner)
    assert :ok = Provider.abort(pid, "stop")
    File.touch!(gate)

    # The terminal acknowledgement does not let idle cleanup bypass the IDE tool drain.
    assert List.last(wait_for_records(records, 6))["method"] == "late_reply_processed"
    refute_receive {:DOWN, ^port_monitor, :port, ^port, _reason}, 450
    send(owner, :finish_job)
    _job_response = Task.await(job)

    assert_receive {:DOWN, ^endpoint_monitor, :process, ^owner, :normal}, 2_000
    assert_receive {:DOWN, ^port_monitor, :port, ^port, _reason}, 2_000
    refute_received {:job_cancelled, _job_id}
    refute_received {:agent_provider_event, "stop", _event}

    assert prompt_records(records) == [{"sess-1", "Run"}, {"sess-1", "HOLD_HELP"}]
    refute Enum.any?(read_records(records), &(&1["method"] in ["session/resume", "session/load"]))

    assert :ok = send_test_prompt(pid, "follow-up", "Run")

    assert_receive {:agent_provider_event, "follow-up",
                    %Event.ToolApproval{tool_call_id: new_id, reply_to: new_offer}},
                   2_000

    assert [rebind] = Enum.filter(read_records(records), &(&1["method"] == "session/resume"))
    assert rebind["params"]["sessionId"] == "sess-1"
    fresh = recorded_endpoint(rebind)
    assert fresh.token != old.token
    assert_delayed_call_refused(delayed, old, "minga_cancel_job", %{"job_id" => "earlier-job"})

    assert {401, _headers, "Unauthorized"} =
             HTTPClient.tool(%{fresh | token: old.token}, "stale", "minga_cancel_job", %{
               "job_id" => "earlier-job"
             })

    assert %{"result" => %{"content" => [%{"text" => _text}]}} =
             HTTPClient.tool(fresh, "fresh", "minga_start_job", %{
               "command" => "follow-up",
               "name" => "fresh-preview"
             })

    assert_receive {:named_job, "fresh-preview"}

    assert %{"result" => %{"content" => [%{"text" => "[]"}]}} =
             HTTPClient.tool(fresh, "list", "minga_list_jobs", %{})

    assert_receive {:listing_jobs, fresh_owner}
    fresh_monitor = Process.monitor(fresh_owner)
    restarted_port = :sys.get_state(pid).port
    restarted_monitor = :erlang.monitor(:port, restarted_port)

    send(new_offer, {:tool_approval_response, new_id, :approve})
    assert_receive {:agent_provider_event, "follow-up", %Event.AgentEnd{}}, 2_000
    assert_receive {:DOWN, ^fresh_monitor, :process, ^fresh_owner, :normal}, 2_000
    assert_receive {:DOWN, ^restarted_monitor, :port, ^restarted_port, _reason}, 2_000
    refute_received {:job_cancelled, _job_id}

    assert prompt_records(records) == [
             {"sess-1", "Run"},
             {"sess-1", "HOLD_HELP"},
             {"sess-1", "Run"}
           ]

    GenServer.stop(pid)
  end

  test "pauses for tool approval, rearms after approval, and does not report timeout after Stop" do
    {dir, records, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        prompt_timeout_ms: 150
      )

    assert :ok = send_test_prompt(pid, "approval", "APPROVAL_THEN_HOLD")
    assert_receive {:agent_provider_event, "approval", %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, "approval",
                    %Event.ToolApproval{tool_call_id: call_id, reply_to: reply_to}},
                   2_000

    refute_receive {:agent_provider_event, "approval", %Event.Error{}}, 250
    send(reply_to, {:tool_approval_response, call_id, :approve})
    assert_timeout_ended("approval", "Antigravity stopped responding during the prompt.")

    assert [
             %{"method" => "session/new"},
             %{
               "method" => "permission_response",
               "response" => %{"result" => %{"outcome" => %{"optionId" => "allow"}}}
             }
             | _
           ] = read_records(records)

    assert :ok = send_test_prompt(pid, "stop", "HOLD_TIMEOUT")
    assert_timeout_progress("stop")
    assert :ok = Provider.abort(pid, "stop")

    assert :ok = send_test_prompt(pid, "follow-up", "NEW_SESSION_ECHO")
    assert_receive {:agent_provider_event, "follow-up", %Event.TextDelta{delta: "sess-1"}}, 2_000
    assert_receive {:agent_provider_event, "follow-up", %Event.AgentEnd{}}, 2_000
    refute_receive {:agent_provider_event, "stop", _event}, 250

    GenServer.stop(pid)
  end

  test "keeps auth, quota, rate limits, tool failures, and cancellation separate from prompt timeouts" do
    {dir, wrapper} = setup_mock_acp()
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    for {text, kind} <- [
          {"AUTH_TIMEOUT_ERROR", :auth_failed},
          {"QUOTA_ERROR", :provider_error},
          {"RATE_ERROR", :provider_error},
          {"TOOL_TIMEOUT_ERROR", :provider_error}
        ] do
      assert :ok = send_test_prompt(pid, text, text)

      assert_receive {:agent_provider_event, ^text, %Event.Error{kind: ^kind, recovery: nil}},
                     2_000

      assert_receive {:agent_provider_event, ^text, %Event.AgentEnd{}}, 2_000
    end

    assert :ok = send_test_prompt(pid, "cancel", "RPC_CANCELLED")
    assert_receive {:agent_provider_event, "cancel", %Event.AgentEnd{}}, 2_000
    refute_received {:agent_provider_event, "cancel", %Event.Error{}}

    GenServer.stop(pid)
  end

  test "pauses for a question and times out if the CLI hangs after the answer" do
    {dir, records, wrapper} = recorded_mock_acp()

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        question_request_module: FakeQuestionRequest,
        prompt_timeout_ms: 150
      )

    assert :ok = send_test_prompt(pid, "question", "ELICIT_THEN_HOLD")
    assert_receive {:agent_provider_event, "question", %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, "question",
                    %FakeQuestionRequest{tool_call_id: call_id, reply_to: reply_to}},
                   2_000

    refute_receive {:agent_provider_event, "question", %Event.Error{}}, 250
    send(reply_to, {:question_response, call_id, :declined})

    assert_timeout_ended("question", "Antigravity stopped responding during the prompt.")

    assert [
             %{"method" => "session/new"},
             %{
               "method" => "elicitation_response",
               "response" => %{"result" => %{"action" => "decline"}}
             }
             | _
           ] = read_records(records)

    GenServer.stop(pid)
  end

  test "streaming progress extends the prompt deadline beyond the initial response window" do
    {dir, wrapper} = setup_mock_acp(%{"MOCK_CANCEL_MODE" => "progress"})
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        prompt_timeout_ms: 300
      )

    assert :ok = send_test_prompt(pid, "streaming", "HOLD_TIMEOUT")
    assert_timeout_progress("streaming")

    for level <- ["low", "medium", "high"] do
      refute_receive {:agent_provider_event, "streaming", %Event.Error{}}, 125
      assert :ok = Provider.set_thinking_level(pid, level)

      assert_receive {:agent_provider_event, "streaming",
                      %Event.TextDelta{delta: "Still responding"}},
                     2_000
    end

    assert_receive {:agent_provider_event, "streaming", %Event.ToolEnd{}}, 2_000
    assert_timeout_ended("streaming", "Antigravity stopped responding during the prompt.")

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

    # 4. A confirmed missing session is replaced and the new binding is saved.
    assert :ok =
             MingaAntigravity.SessionMap.put("missing-chat", "missing-sess",
               store_path: store_path
             )

    {:ok, pid3} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        session_id: "missing-chat",
        store_path: store_path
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
    assert MingaAntigravity.SessionMap.get("missing-chat", store_path: store_path) == "sess-1"
    GenServer.stop(pid3)
  end

  for {resume_support, method} <- [{"1", "session/resume"}, {"0", "session/load"}] do
    @tag :tmp_dir
    test "rejects a different session ID from startup #{method} without changing the saved binding",
         %{tmp_dir: tmp_dir} do
      method = unquote(method)
      gate = Path.join(tmp_dir, "resume-gate")

      {dir, records, wrapper} =
        recorded_mock_acp(%{
          "MOCK_RESUME_SUPPORT" => unquote(resume_support),
          "MOCK_REBIND_SESSION_ID" => "different-session",
          "MOCK_REBIND_GATE" => gate,
          "MOCK_RECORD_PROMPTS" => "1"
        })

      store_path = Path.join(dir, "session_map.json")

      assert :ok =
               MingaAntigravity.SessionMap.put("saved-chat", "original-session",
                 store_path: store_path
               )

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          session_id: "saved-chat",
          store_path: store_path
        )

      assert :ok = send_test_prompt(pid, "resume", "Continue this conversation")
      assert :ok = File.touch(gate)
      assert_refused("resume", "returned another session while resuming")

      assert [
               %{"method" => ^method, "params" => %{"sessionId" => "original-session"}},
               %{"method" => "late_reply_processed"}
             ] = wait_for_records(records, 2)

      assert MingaAntigravity.SessionMap.get("saved-chat", store_path: store_path) ==
               "original-session"

      GenServer.stop(pid)
    end
  end

  for {stage, resume_support, method, error, detail} <- [
        {:startup, "1", "session/resume",
         %{"code" => -32_603, "message" => "Upstream unavailable"}, "Upstream unavailable"},
        {:idle, "0", "session/load", %{"code" => -32_603, "message" => "Connection reset"},
         "Connection reset"},
        {:startup, "0", "session/load", %{"code" => 401, "message" => "Session not found"},
         "Run: agy"},
        {:startup, "0", "session/load",
         %{
           "code" => -32_603,
           "message" => "Session not found",
           "data" => %{"status" => "UNAUTHENTICATED"}
         }, "not signed in"},
        {:startup, "0", "session/load",
         %{
           "code" => -32_603,
           "message" => "Session not found",
           "data" => %{"status" => "NOT_FOUND", "code" => 401}
         }, "Antigravity CLI is not signed in"},
        {:startup, "1", "session/resume",
         %{
           "code" => -32_603,
           "message" => "Session not found",
           "data" => %{"status" => 401, "code" => "NOT_FOUND"}
         }, "not signed in"},
        {:startup, "1", "session/resume",
         %{
           "code" => -32_601,
           "message" => "Method not found",
           "data" => %{"status" => "UNIMPLEMENTED", "code" => 401}
         }, "Run: agy"},
        {:startup, "1", "session/resume",
         %{
           "code" => -32_601,
           "message" => "Method not found",
           "data" => %{"status" => 401, "code" => "UNIMPLEMENTED"}
         }, "Antigravity CLI is not signed in"},
        {:idle, "1", "session/resume", "exit", "exited with status 2"}
      ] do
    @tag :tmp_dir
    @tag restore_stage: stage
    test "refuses #{stage} #{method} failure (#{detail}) and retries the saved identity",
         %{tmp_dir: tmp_dir, restore_stage: stage} do
      method = unquote(method)
      failure = unquote(Macro.escape(error))
      gate = Path.join(tmp_dir, "restore-gate")
      failure_file = Path.join(tmp_dir, "restore-failure.json")
      File.write!(failure_file, JSON.encode!(%{method => failure}))

      {dir, records, wrapper} =
        recorded_mock_acp(%{
          "MOCK_RESTORE_FAILURE_GATE" => gate,
          "MOCK_RESTORE_FAILURE_FILE" => failure_file,
          "MOCK_RESUME_SUPPORT" => unquote(resume_support),
          "MOCK_RECORD_INIT" => "1",
          "MOCK_RECORD_PROMPTS" => "1"
        })

      store = [store_path: Path.join(tmp_dir, "session_map.json")]
      original = if stage == :startup, do: "original-session", else: "sess-1"

      if stage == :startup do
        assert :ok = MingaAntigravity.SessionMap.put("saved-chat", original, store)
      end

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          session_id: "saved-chat",
          store_path: store[:store_path],
          idle_timeout_ms: if(stage == :idle, do: 200, else: 0)
        )

      prior_requests =
        if stage == :idle do
          port = :sys.get_state(pid).port
          monitor = :erlang.monitor(:port, port)
          assert :ok = send_test_prompt(pid, "warm", "NEW_SESSION_ECHO")
          assert_receive {:agent_provider_event, "warm", %Event.AgentEnd{}}, 2_000
          assert_receive {:DOWN, ^monitor, :port, ^port, _reason}, 2_000
          3
        else
          0
        end

      assert :ok = send_test_prompt(pid, "refused", "do not send this prompt")
      File.touch!(gate)
      assert_refused("refused", unquote(detail))

      assert [
               %{"method" => "initialize"},
               %{"method" => ^method, "params" => %{"sessionId" => ^original}}
             ] = records |> read_records() |> Enum.drop(prior_requests)

      assert MingaAntigravity.SessionMap.get("saved-chat", store) == original

      File.rm!(failure_file)
      assert :ok = send_test_prompt(pid, "retry", "NEW_SESSION_ECHO")
      assert_receive {:agent_provider_event, "retry", %Event.TextDelta{delta: ^original}}, 2_000
      assert_receive {:agent_provider_event, "retry", %Event.AgentEnd{}}, 2_000

      assert [
               %{"method" => "initialize"},
               %{"method" => ^method, "params" => %{"sessionId" => ^original}},
               %{"method" => "initialize"},
               %{"method" => ^method, "params" => %{"sessionId" => ^original}},
               %{"method" => "session/prompt", "params" => %{"sessionId" => ^original}}
             ] = records |> read_records() |> Enum.drop(prior_requests)

      assert MingaAntigravity.SessionMap.get("saved-chat", store) == original

      GenServer.stop(pid)
    end
  end

  for {method, session, failure, detail} <- [
        {"session/resume", "resumed", "stall", "did not finish session setup"},
        {"session/resume", "resumed",
         %{
           "code" => -32_603,
           "message" => "Config deadline exceeded",
           "data" => %{"status" => "DEADLINE_EXCEEDED"}
         }, "Config deadline exceeded"},
        {"session/resume", "resumed",
         %{"code" => -32_603, "message" => "Antigravity config deadline exceeded"},
         "Antigravity config deadline exceeded"},
        {"session/load", "replacement", "stall", "did not finish session setup"}
      ] do
    @tag :tmp_dir
    @tag restore_stage: :config
    test "retries the saved chat when initial config for the #{session} session fails (#{detail})",
         %{tmp_dir: tmp_dir} do
      method = unquote(method)
      gate = Path.join(tmp_dir, "config-gate")
      failure_file = Path.join(tmp_dir, "config-failure.json")
      failures = %{"session/set_config_option" => unquote(Macro.escape(failure))}

      {failures, candidate, methods} =
        if method == "session/load" do
          missing = %{
            "code" => -32_603,
            "message" => "Session not found",
            "data" => %{"status" => "NOT_FOUND", "code" => 404}
          }

          {Map.put(failures, method, missing), "sess-1", [method, "session/new"]}
        else
          {failures, "original-session", [method]}
        end

      File.write!(failure_file, JSON.encode!(failures))

      {dir, records, wrapper} =
        recorded_mock_acp(%{
          "MOCK_RESTORE_FAILURE_GATE" => gate,
          "MOCK_RESTORE_FAILURE_FILE" => failure_file,
          "MOCK_RESUME_SUPPORT" => if(method == "session/resume", do: "1", else: "0"),
          "MOCK_RECORD_INIT" => "1",
          "MOCK_RECORD_PROMPTS" => "1"
        })

      store = [store_path: Path.join(tmp_dir, "session_map.json")]
      assert :ok = MingaAntigravity.SessionMap.put("saved-chat", "original-session", store)

      {:ok, pid} =
        Provider.start_link(
          subscriber: self(),
          workdir: dir,
          binary: wrapper,
          session_id: "saved-chat",
          store_path: store[:store_path],
          model: "gemini-4-carbon",
          setup_timeout_ms: 600
        )

      assert :ok = send_test_prompt(pid, "refused", "do not send this prompt")
      File.touch!(gate)
      assert_refused("refused", unquote(detail))
      assert MingaAntigravity.SessionMap.get("saved-chat", store) == "original-session"

      first_attempt = read_records(records)

      assert Enum.map(first_attempt, & &1["method"]) ==
               ["initialize" | methods] ++ ["session/set_config_option"]

      assert %{
               "params" => %{
                 "sessionId" => ^candidate,
                 "configId" => "model",
                 "value" => "gemini-4-carbon"
               }
             } = List.last(first_attempt)

      File.rm!(failure_file)
      assert :ok = send_test_prompt(pid, "retry", "NEW_SESSION_ECHO")

      assert_receive {:agent_provider_event, "retry",
                      %Event.TextDelta{delta: "original-session"}},
                     2_000

      assert_receive {:agent_provider_event, "retry", %Event.AgentEnd{}}, 2_000

      assert [
               %{"method" => "initialize"},
               %{"method" => ^method, "params" => %{"sessionId" => "original-session"}},
               %{
                 "method" => "session/set_config_option",
                 "params" => %{"sessionId" => "original-session", "value" => "gemini-4-carbon"}
               },
               %{"method" => "session/prompt", "params" => %{"sessionId" => "original-session"}}
             ] = records |> read_records() |> Enum.drop(length(first_attempt))

      GenServer.stop(pid)
    end
  end

  @tag restore_stage: :config
  test "an explicit initial config rejection allows choosing a different model on the saved chat" do
    {dir, records, wrapper} = recorded_mock_acp(%{"MOCK_RECORD_PROMPTS" => "1"})

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        resume_session_id: "original-session",
        model: "unknown-model"
      )

    assert :ok = send_test_prompt(pid, "rejected", "do not send this prompt")

    assert_receive {:agent_provider_event, "rejected",
                    %Event.Error{kind: :provider_error, message: message}},
                   2_000

    assert message =~ "Choose another model or thinking level."
    assert_receive {:agent_provider_event, "rejected", %Event.AgentEnd{}}, 2_000
    assert :ok = Provider.set_model(pid, "gemini-4-carbon")
    assert :ok = send_test_prompt(pid, "retry", "NEW_SESSION_ECHO")

    assert_receive {:agent_provider_event, "retry", %Event.TextDelta{delta: "original-session"}},
                   2_000

    assert_receive {:agent_provider_event, "retry", %Event.AgentEnd{}}, 2_000

    assert [
             %{"method" => "session/resume", "params" => %{"sessionId" => "original-session"}},
             %{
               "method" => "session/set_config_option",
               "params" => %{"value" => "unknown-model"}
             },
             %{
               "method" => "session/set_config_option",
               "params" => %{"value" => "gemini-4-carbon"}
             },
             %{"method" => "session/prompt", "params" => %{"sessionId" => "original-session"}}
           ] = read_records(records)

    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "loads the same saved session when the advertised resume method is not found",
       %{tmp_dir: tmp_dir} do
    failure_file = Path.join(tmp_dir, "resume-failure.json")

    File.write!(
      failure_file,
      JSON.encode!(%{"session/resume" => %{"code" => -32_601, "message" => "Method not found"}})
    )

    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_RESTORE_FAILURE_FILE" => failure_file,
        "MOCK_RECORD_PROMPTS" => "1"
      })

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        resume_session_id: "original-session"
      )

    assert :ok = send_test_prompt(pid, "downgraded", "NEW_SESSION_ECHO")

    assert_receive {:agent_provider_event, "downgraded",
                    %Event.TextDelta{delta: "original-session"}},
                   2_000

    assert_receive {:agent_provider_event, "downgraded", %Event.AgentEnd{}}, 2_000

    refute_received {:agent_provider_event, "downgraded",
                     %Event.TextDelta{delta: "REPLAYED_HISTORY"}}

    assert [
             %{"method" => "session/resume", "params" => %{"sessionId" => "original-session"}},
             %{"method" => "session/load", "params" => %{"sessionId" => "original-session"}},
             %{"method" => "session/prompt", "params" => %{"sessionId" => "original-session"}}
           ] = read_records(records)

    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "an empty replacement ID does not overwrite the saved chat or receive its prompt", %{
    tmp_dir: tmp_dir
  } do
    failure_file = Path.join(tmp_dir, "restore-failure.json")
    gate = Path.join(tmp_dir, "restore-gate")

    File.write!(
      failure_file,
      JSON.encode!(%{
        "session/load" => %{"code" => -32_603, "message" => "Session not found"},
        "session/new" => "empty"
      })
    )

    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_RESUME_SUPPORT" => "0",
        "MOCK_RESTORE_FAILURE_FILE" => failure_file,
        "MOCK_RESTORE_FAILURE_GATE" => gate,
        "MOCK_RECORD_PROMPTS" => "1"
      })

    store = [store_path: Path.join(tmp_dir, "session_map.json")]
    assert :ok = MingaAntigravity.SessionMap.put("saved-chat", "original-session", store)

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        session_id: "saved-chat",
        store_path: store[:store_path]
      )

    assert :ok = send_test_prompt(pid, "refused", "do not send this prompt")
    File.touch!(gate)
    assert_refused("refused", "did not return a replacement session ID")
    assert MingaAntigravity.SessionMap.get("saved-chat", store) == "original-session"

    File.rm!(failure_file)
    assert :ok = send_test_prompt(pid, "retry", "NEW_SESSION_ECHO")

    assert_receive {:agent_provider_event, "retry", %Event.TextDelta{delta: "original-session"}},
                   2_000

    assert_receive {:agent_provider_event, "retry", %Event.AgentEnd{}}, 2_000

    assert [
             %{"method" => "session/load", "params" => %{"sessionId" => "original-session"}},
             %{"method" => "session/new"},
             %{"method" => "session/load", "params" => %{"sessionId" => "original-session"}},
             %{"method" => "session/prompt", "params" => %{"sessionId" => "original-session"}}
           ] = read_records(records)

    GenServer.stop(pid)
  end

  @tag :tmp_dir
  test "refuses a saved chat when agy offers neither restore method", %{tmp_dir: tmp_dir} do
    {dir, records, wrapper} =
      recorded_mock_acp(%{
        "MOCK_RESUME_SUPPORT" => "0",
        "MOCK_LOAD_SUPPORT" => "0",
        "MOCK_RECORD_PROMPTS" => "1"
      })

    store = [store_path: Path.join(tmp_dir, "session_map.json")]
    assert :ok = MingaAntigravity.SessionMap.put("saved-chat", "original-session", store)

    {:ok, pid} =
      Provider.start_link(
        subscriber: self(),
        workdir: dir,
        binary: wrapper,
        session_id: "saved-chat",
        store_path: store[:store_path]
      )

    assert :ok = send_test_prompt(pid, "unsupported", "do not send this prompt")
    assert_refused("unsupported", "Update agy to a version that supports session resume or load")
    assert read_records(records) == []
    assert MingaAntigravity.SessionMap.get("saved-chat", store) == "original-session"

    GenServer.stop(pid)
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
    assert :ok = send_test_prompt(provider1, "settle", "NEW_SESSION_ECHO")
    assert_receive {:agent_provider_event, "settle", %Event.AgentEnd{}}, 2_000
    assert {:ok, "fork-2"} = Provider.fork_session(provider1)
    [_, _, _, fork] = wait_for_records(records1, 4)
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
    [_, _, rebound] = wait_for_records(records, 3)
    current_endpoint = recorded_endpoint(rebound)
    assert current_endpoint.token != endpoint.token

    {current, current_worker, _monitor} =
      pending_help(current_endpoint, host, "replacement-request")

    assert_receive {:DOWN, ^old_monitor, :process, ^old_worker, _reason}
    assert :ok = HelpHost.decide(host, old_worker, :approve)
    assert_retired_help(Task.await(aborted))

    assert :ok = HelpHost.decide(host, current_worker, :approve)

    assert %{"id" => "reused-rpc", "result" => %{"content" => [%{"text" => text}]}} =
             Task.await(current)

    assert JSON.decode!(text) == HelpHost.answers()[@command_query["query"]]

    {replaced, replaced_worker, replaced_monitor} =
      pending_help(current_endpoint, host, "replacement-request")

    assert :ok = Provider.new_session(provider)
    assert_receive {:DOWN, ^replaced_monitor, :process, ^replaced_worker, _reason}
    assert :ok = HelpHost.decide(host, replaced_worker, :approve)
    assert_retired_help(Task.await(replaced))

    [_, _, _, _, new_session] = wait_for_records(records, 5)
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

  test "pauses through all installed Help calls and rearms even if a worker exits" do
    {dir, records, wrapper} = recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1"})

    {provider, host} =
      start_help_provider(dir, wrapper, help_policy: :approval, prompt_timeout_ms: 200)

    [session] = wait_for_records(records, 1)
    endpoint = recorded_endpoint(session)

    hold_help_turn(provider, "help")
    {first, first_worker, _first_monitor} = pending_help(endpoint, host, "help")
    {second, second_worker, _second_monitor} = pending_help(endpoint, host, "help")

    refute_receive {:agent_provider_event, "help", %Event.Error{}}, 300
    assert :ok = HelpHost.decide(host, first_worker, :approve)
    assert %{"result" => %{"content" => [%{"text" => _text}]}} = Task.await(first)
    refute_receive {:agent_provider_event, "help", %Event.Error{}}, 300

    Process.exit(second_worker, :kill)

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => "lookup_interrupted"}]}} =
             Task.await(second)

    assert_timeout_ended("help", "Antigravity stopped responding during the prompt.")

    GenServer.stop(provider)
  end

  test "retiring the Help endpoint does not pause the next prompt" do
    {dir, records, wrapper} = recorded_mock_acp(%{"MOCK_MCP_HTTP" => "1"})

    {provider, host} =
      start_help_provider(dir, wrapper, help_policy: :approval, prompt_timeout_ms: 200)

    [session] = wait_for_records(records, 1)
    hold_help_turn(provider, "old")
    {old_lookup, _worker, _monitor} = pending_help(recorded_endpoint(session), host, "old")

    assert :ok = Provider.new_session(provider)
    assert_retired_help(Task.await(old_lookup))

    hold_help_turn(provider, "new")
    assert_timeout_ended("new", "Antigravity stopped responding during the prompt.")
    refute_received {:agent_provider_event, "old", %Event.Error{}}

    GenServer.stop(provider)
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
             %{"method" => "session/cancel", "params" => %{"sessionId" => "sess-1"}},
             %{"response" => %{"id" => "el-1", "result" => %{"action" => "cancel"}}},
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
      prompt_timer: nil,
      setup_timer: nil,
      blocked_reason: nil,
      reset_from: nil,
      retiring_endpoint: nil,
      rebind_session_id: nil,
      cancelling_prompt: nil,
      queued_prompt: nil,
      help_pending?: false,
      pending_permissions: %{},
      permission_ids: MapSet.new(),
      pending_questions: %{"q-tc-1" => {"el-1", %{}}},
      resume_session_id: nil,
      initial_pending: %{},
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

  defp send_test_prompt(pid, request_id, text) do
    Provider.send_prompt(pid, %{request_id: request_id, messages: [%{role: :user, content: text}]})
  end

  defp assert_timeout_progress(id) do
    assert_receive {:agent_provider_event, ^id, %Event.AgentStart{}}, 2_000
    assert_receive {:agent_provider_event, ^id, %Event.TextDelta{delta: "Partial answer"}}, 2_000
    assert_receive {:agent_provider_event, ^id, %Event.ToolStart{tool_call_id: "effect"}}, 2_000

    assert_receive {:agent_provider_event, ^id,
                    %Event.ToolUpdate{
                      tool_call_id: "effect",
                      partial_result: "partial tool output"
                    }},
                   2_000
  end

  defp assert_timeout_ended(id, message) do
    assert_receive {:agent_provider_event, ^id,
                    %Event.Error{
                      kind: :timeout,
                      message: ^message,
                      recovery: nil,
                      provider: "antigravity"
                    }},
                   2_000

    assert_receive {:agent_provider_event, ^id, %Event.AgentEnd{usage: nil}}, 2_000
  end

  defp assert_refused(id, prefix) do
    assert_receive {:agent_provider_event, ^id, %Event.AgentStart{}}, 2_000

    assert_receive {:agent_provider_event, ^id,
                    %Event.Error{kind: :request_admission_refused, recovery: nil, message: reason}},
                   2_000

    assert reason =~ prefix
    assert_receive {:agent_provider_event, ^id, %Event.AgentEnd{}}, 2_000
    refute_received {:agent_provider_event, ^id, %Event.TextDelta{}}
  end

  defp assert_delayed_call_refused(socket, endpoint, tool, args) do
    body =
      JSON.encode!(%{
        "jsonrpc" => "2.0",
        "id" => "delayed",
        "method" => "tools/call",
        "params" => %{"name" => tool, "arguments" => args}
      })

    request =
      "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:#{endpoint.port}\r\nAuthorization: Bearer #{endpoint.token}\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"

    outcome =
      with :ok <- :gen_tcp.send(socket, request),
           do: :gen_tcp.recv(socket, 0, 2_000)

    case outcome do
      {:error, reason} ->
        assert reason in [:closed, :econnreset]

      {:ok, response} ->
        assert response =~ "stale_invocation" or response =~ "session_unavailable"
    end

    :gen_tcp.close(socket)
  end

  defp prompt_records(path) do
    for %{
          "method" => "session/prompt",
          "params" => %{"sessionId" => sid, "prompt" => [%{"text" => text}]}
        } <- read_records(path),
        do: {sid, text}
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
