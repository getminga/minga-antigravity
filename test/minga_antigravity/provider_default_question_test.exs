defmodule MingaAntigravity.ProviderDefaultQuestionTest do
  use ExUnit.Case, async: false

  alias MingaAgent.Event
  alias MingaAntigravity.Provider

  @mock_acp """
  import json, os, sys

  record_file = os.environ["MOCK_RECORD_FILE"]

  def record_event(event):
      with open(record_file, "a") as f:
          f.write(json.dumps(event) + "\\n")

  for line in sys.stdin:
      line = line.strip()
      if not line:
          continue
      msg = json.loads(line)
      mid = msg.get("id")
      method = msg.get("method")
      if method == "initialize":
          record_event({"method": "initialize", "params": msg.get("params", {})})
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}}), flush=True)
      elif method == "session/new":
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "sess-1", "configOptions": []}}), flush=True)
      elif method == "session/prompt":
          sid = msg["params"]["sessionId"]
          params = {
              "sessionId": sid,
              "toolCallId": "q-default-1",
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
          print(json.dumps({"jsonrpc": "2.0", "id": "el-default", "method": "elicitation/create", "params": params}), flush=True)
          for rline in sys.stdin:
              rline = rline.strip()
              if not rline:
                  continue
              candidate = json.loads(rline)
              if candidate.get("id") == "el-default":
                  record_event({"method": "elicitation_response", "response": candidate})
                  break
          print(json.dumps({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}}), flush=True)
  """

  test "default initialization omits elicitation when host lacks MingaAgent.Event.QuestionRequest" do
    question_mod = Module.concat(MingaAgent.Event, QuestionRequest)
    refute Code.ensure_loaded?(question_mod)

    {dir, record_file, wrapper} = setup_mock_acp()

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-default-off",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-default-off", %Event.AgentEnd{}}, 2_000

    records = wait_for_records(record_file, 2)
    init = Enum.find(records, &(&1["method"] == "initialize"))
    assert init["params"]["clientCapabilities"] == %{}

    el_resp = Enum.find(records, &(&1["method"] == "elicitation_response"))
    assert el_resp["response"]["error"]["code"] == -32_601

    GenServer.stop(pid)
  end

  test "default initialization enables form elicitation and emits MingaAgent.Event.QuestionRequest when host loads it" do
    question_mod = Module.concat(MingaAgent.Event, QuestionRequest)
    refute Code.ensure_loaded?(question_mod)

    Code.compile_quoted(
      quote do
        defmodule unquote(question_mod) do
          @enforce_keys [:tool_call_id, :question, :reply_to]
          defstruct [:tool_call_id, :question, :reply_to]
        end
      end
    )

    on_exit(fn ->
      :code.purge(question_mod)
      :code.delete(question_mod)
    end)

    {dir, record_file, wrapper} = setup_mock_acp()

    {:ok, pid} = Provider.start_link(subscriber: self(), workdir: dir, binary: wrapper)

    assert :ok =
             Provider.send_prompt(pid, %{
               request_id: "req-default",
               messages: [%{role: :user, content: "ELICIT_QUESTION"}]
             })

    assert_receive {:agent_provider_event, "req-default",
                    %{
                      __struct__: ^question_mod,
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

    assert_receive {:agent_provider_event, "req-default", %Event.AgentEnd{}}, 2_000

    records = wait_for_records(record_file, 2)
    init = Enum.find(records, &(&1["method"] == "initialize"))
    assert init["params"]["clientCapabilities"] == %{"elicitation" => %{"form" => %{}}}

    el_resp = Enum.find(records, &(&1["method"] == "elicitation_response"))

    assert el_resp["response"]["result"] == %{
             "action" => "accept",
             "content" => %{"target" => "b"}
           }

    GenServer.stop(pid)
  end

  defp setup_mock_acp do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-antigravity-default-q-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    script = Path.join(dir, "mock_acp.py")
    record_file = Path.join(dir, "records.jsonl")
    wrapper = Path.join(dir, "mock_acp.sh")

    File.write!(script, @mock_acp)
    File.write!(record_file, "")

    File.write!(wrapper, """
    #!/bin/sh
    export MOCK_RECORD_FILE='#{record_file}'
    exec python3 '#{script}'
    """)

    File.chmod!(wrapper, 0o755)
    {dir, record_file, wrapper}
  end

  defp wait_for_records(
         record_file,
         count,
         deadline \\ System.monotonic_time(:millisecond) + 2_000
       ) do
    records =
      record_file
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    if length(records) >= count or System.monotonic_time(:millisecond) >= deadline do
      records
    else
      Process.sleep(10)
      wait_for_records(record_file, count, deadline)
    end
  end
end
