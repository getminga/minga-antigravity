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

  test "encodes text/image content blocks and session resume/load/fork params" do
    assert Protocol.text_block("hi") == %{"type" => "text", "text" => "hi"}

    assert Protocol.image_block("image/png", <<1, 2, 3>>) == %{
             "type" => "image",
             "mimeType" => "image/png",
             "data" => Base.encode64(<<1, 2, 3>>)
           }

    assert Protocol.session_prompt_blocks_params("s1", [
             Protocol.text_block("check"),
             Protocol.image_block("image/png", <<4, 5>>)
           ]) == %{
             "sessionId" => "s1",
             "prompt" => [
               %{"type" => "text", "text" => "check"},
               %{
                 "type" => "image",
                 "mimeType" => "image/png",
                 "data" => Base.encode64(<<4, 5>>)
               }
             ]
           }

    assert Protocol.session_resume_params("s1", "/proj") == %{
             "sessionId" => "s1",
             "cwd" => "/proj",
             "mcpServers" => []
           }

    assert Protocol.session_load_params("s1", "/proj") == %{
             "sessionId" => "s1",
             "cwd" => "/proj",
             "mcpServers" => []
           }

    assert Protocol.session_fork_params("s1", "/proj") == %{
             "sessionId" => "s1",
             "cwd" => "/proj",
             "mcpServers" => []
           }
  end

  describe "extract_tool_output/1" do
    test "returns empty string for empty map or empty list rawOutput" do
      assert Protocol.extract_tool_output(%{"rawOutput" => %{}}) == ""
      assert Protocol.extract_tool_output(%{"rawOutput" => []}) == ""
      assert Protocol.extract_tool_output(%{"content" => [], "rawOutput" => %{}}) == ""
    end

    test "preserves non-empty rawOutput strings, output maps, and structured values" do
      assert Protocol.extract_tool_output(%{"rawOutput" => "done"}) == "done"
      assert Protocol.extract_tool_output(%{"rawOutput" => %{"output" => "ok"}}) == "ok"

      assert Protocol.extract_tool_output(%{"rawOutput" => %{"exitCode" => 1}}) ==
               ~s(%{"exitCode" => 1})
    end

    test "extracts readable diffs from ACP diff content blocks" do
      update = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/protocol.ex",
            "oldText" => "line_a\nold_line\nline_c\n",
            "newText" => "line_a\nnew_line\nline_c\n"
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(update) ==
               "file: lib/protocol.ex\n-old_line\n+new_line"
    end

    test "handles ACP diff blocks for new files and unchanged text" do
      created = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/new.ex",
            "oldText" => nil,
            "newText" => "defmodule New do\nend\n"
          }
        ]
      }

      assert Protocol.extract_tool_output(created) ==
               "file: lib/new.ex\n+defmodule New do\n+end"

      unchanged = %{
        "content" => [
          %{"type" => "diff", "path" => "lib/same.ex", "oldText" => "same", "newText" => "same"}
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(unchanged) == ""
    end

    test "bounds large ACP diff blocks by byte budget and output line count" do
      oversized = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/huge.ex",
            "oldText" => String.duplicate("a", 40_000),
            "newText" => String.duplicate("b", 40_000)
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(oversized) ==
               "file: lib/huge.ex\nDiff is too large to preview."

      many_lines = Enum.map_join(1..60, "\n", &"line_#{&1}")

      truncated = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/many.ex",
            "oldText" => nil,
            "newText" => many_lines
          }
        ],
        "rawOutput" => %{}
      }

      output_lines = Protocol.extract_tool_output(truncated) |> String.split("\n")
      assert hd(output_lines) == "file: lib/many.ex"
      assert List.last(output_lines) == "… 20 more changed lines are not shown"
      # header + 40 shown lines + 1 truncation note
      assert length(output_lines) == 42
    end
  end

  describe "normalize_tool_args/2 and tool_call decoding" do
    test "normalizes single-edit edit_file arguments from Antigravity keys" do
      assert {:tool_start, "c-edit-1", "edit_file", args} =
               Protocol.decode_session_update(%{
                 "update" => %{
                   "sessionUpdate" => "tool_call",
                   "toolCallId" => "c-edit-1",
                   "name" => "edit_file",
                   "rawInput" => %{
                     "Path" => "lib/protocol.ex",
                     "Target" => "old",
                     "Replacement" => "new"
                   }
                 }
               })

      assert args["path"] == "lib/protocol.ex"
      assert args["edits"] == [%{"old_text" => "old", "new_text" => "new"}]
    end

    test "normalizes multi-edit edit_file arguments from Edits list" do
      assert {:tool_start, "c-edit-2", "edit_file", args} =
               Protocol.decode_session_update(%{
                 "update" => %{
                   "sessionUpdate" => "tool_call",
                   "toolCallId" => "c-edit-2",
                   "name" => "edit_file",
                   "rawInput" => %{
                     "Path" => "lib/provider.ex",
                     "Edits" => [
                       %{"Target" => "a", "Replacement" => "b"},
                       %{"Target" => "c", "Replacement" => nil}
                     ]
                   }
                 }
               })

      assert args["path"] == "lib/provider.ex"

      assert args["edits"] == [
               %{"old_text" => "a", "new_text" => "b"},
               %{"old_text" => "c", "new_text" => ""}
             ]
    end

    test "leaves canonical edit_file and non-edit tool args unchanged" do
      canonical = %{
        "path" => "lib/app.ex",
        "edits" => [%{"old_text" => "x", "new_text" => "y"}]
      }

      assert Protocol.normalize_tool_args("edit_file", canonical) == canonical

      other = %{"CommandLine" => "mix test"}
      assert Protocol.normalize_tool_args("run_command", other) == other
    end
  end
end
