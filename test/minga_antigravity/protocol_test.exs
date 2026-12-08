defmodule MingaAntigravity.ProtocolTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.Protocol

  test "encodes and decodes JSON-RPC requests and responses" do
    encoded =
      IO.iodata_to_binary(Protocol.encode_request(1, "initialize", Protocol.initialize_params()))

    assert String.ends_with?(encoded, "\n")

    assert {:request, 1, "initialize", %{"protocolVersion" => 1}} = Protocol.decode_line(encoded)
  end

  test "decodes agent_message_chunk, agent_thought_chunk, tool_call, and tool_call_update" do
    assert {:text_delta, "OK"} =
             Protocol.decode_session_update(%{
               "update" => %{
                 "sessionUpdate" => "agent_message_chunk",
                 "content" => %{"type" => "text", "text" => "OK"}
               }
             })

    assert {:thinking_delta, "step"} =
             Protocol.decode_session_update(%{
               "update" => %{
                 "sessionUpdate" => "agent_thought_chunk",
                 "content" => %{"type" => "text", "text" => "step"}
               }
             })

    assert {:tool_start, "c1", "run_command", %{"CommandLine" => "echo hi"}} =
             Protocol.decode_session_update(%{
               "update" => %{
                 "sessionUpdate" => "tool_call",
                 "toolCallId" => "c1",
                 "name" => "run_command",
                 "args" => %{"CommandLine" => "echo hi"}
               }
             })

    assert {:tool_end, "c1", "run_command", :complete, "hi", false} =
             Protocol.decode_session_update(%{
               "update" => %{
                 "sessionUpdate" => "tool_call_update",
                 "toolCallId" => "c1",
                 "name" => "run_command",
                 "status" => "completed",
                 "rawOutput" => %{"output" => "hi"}
               }
             })
  end

  test "picks permission option matching Minga approval decision" do
    options = [
      %{"optionId" => "allow", "kind" => "allow_once"},
      %{"optionId" => "allow_all", "kind" => "allow_always"},
      %{"optionId" => "deny", "kind" => "reject_once"}
    ]

    assert Protocol.pick_permission_option(options, :approve) == "allow"
    assert Protocol.pick_permission_option(options, :approve_session) == "allow_all"
    assert Protocol.pick_permission_option(options, :reject) == "deny"
  end
end
