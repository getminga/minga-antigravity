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

      missing_new_text = %{
        "content" => [
          %{"type" => "diff", "path" => "lib/partial.ex", "oldText" => "keep me"}
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(missing_new_text) == ""

      invalid_new_text = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/partial.ex",
            "oldText" => "keep me",
            "newText" => nil
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(invalid_new_text) == ""

      explicit_deletion = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/deleted.ex",
            "oldText" => "gone",
            "newText" => ""
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(explicit_deletion) == "file: lib/deleted.ex\n-gone"
    end

    test "preserves trailing whitespace on changed lines and notes terminator-only edits" do
      added_newline = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/a.ex",
            "oldText" => "line_1",
            "newText" => "line_1\n"
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(added_newline) == "file: lib/a.ex\nFinal newline added"

      removed_newline = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/a.ex",
            "oldText" => "line_1\n",
            "newText" => "line_1"
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(removed_newline) ==
               "file: lib/a.ex\nFinal newline removed"

      trailing_spaces = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/ws.ex",
            "oldText" => "hello",
            "newText" => "hello   "
          }
        ],
        "rawOutput" => %{}
      }

      assert Protocol.extract_tool_output(trailing_spaces) == "file: lib/ws.ex\n-hello\n+hello   "
    end

    test "bounds long diff paths on both normal previews and over-budget notices without trimming diagnostics" do
      huge_path = "lib/" <> String.duplicate("segment/", 100) <> "file.ex"

      oversized = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => huge_path,
            "oldText" => String.duplicate("a", 40_000),
            "newText" => String.duplicate("b", 40_000)
          }
        ],
        "rawOutput" => %{"error" => "edit rejected: full diagnostic preserved"}
      }

      output = Protocol.extract_tool_output(oversized)
      assert String.starts_with?(output, "edit rejected: full diagnostic preserved\n\nfile: lib/")
      [_, "", header_line, notice_line] = String.split(output, "\n")
      assert byte_size(header_line) <= 262
      assert String.ends_with?(header_line, "...")
      assert notice_line == "Diff is too large to preview."

      many_unchanged =
        for i <- 1..80 do
          %{
            "type" => "diff",
            "path" => "lib/same_#{i}.ex",
            "oldText" => "same",
            "newText" => "same"
          }
        end

      assert Protocol.extract_tool_output(%{"content" => many_unchanged, "rawOutput" => %{}}) ==
               "Diff is too large to preview."
    end

    test "preserves meaningful rawOutput diagnostics alongside rendered diff blocks" do
      failed_with_diff = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/protocol.ex",
            "oldText" => "a",
            "newText" => "b"
          }
        ],
        "rawOutput" => %{"error" => "edit 2 failed: target not found"}
      }

      assert Protocol.extract_tool_output(failed_with_diff) ==
               "edit 2 failed: target not found\n\nfile: lib/protocol.ex\n-a\n+b"

      failed_with_oversized_diff = %{
        "content" => [
          %{
            "type" => "diff",
            "path" => "lib/huge.ex",
            "oldText" => String.duplicate("a", 40_000),
            "newText" => String.duplicate("b", 40_000)
          }
        ],
        "rawOutput" => "patch rejected"
      }

      assert Protocol.extract_tool_output(failed_with_oversized_diff) ==
               "patch rejected\n\nfile: lib/huge.ex\nDiff is too large to preview."
    end

    test "bounds large ACP diff blocks across the whole update by bytes, lines, and output count" do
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

      # Many medium blocks together exceed the shared 65_536-byte update budget.
      medium_blocks =
        for i <- 1..10 do
          %{
            "type" => "diff",
            "path" => "lib/file_#{i}.ex",
            "oldText" => String.duplicate("a", 5_000),
            "newText" => String.duplicate("b", 5_000)
          }
        end

      multi_output =
        Protocol.extract_tool_output(%{"content" => medium_blocks, "rawOutput" => %{}})

      assert multi_output =~ "file: lib/file_1.ex"
      assert multi_output =~ "remaining diff blocks are too large to preview"
      refute multi_output =~ "file: lib/file_10.ex"

      # Many small blocks together hit the shared 40-line output cap.
      small_blocks =
        for i <- 1..50 do
          %{
            "type" => "diff",
            "path" => "lib/small_#{i}.ex",
            "oldText" => "old_#{i}",
            "newText" => "new_#{i}"
          }
        end

      capped_output =
        Protocol.extract_tool_output(%{"content" => small_blocks, "rawOutput" => %{}})

      assert capped_output =~ "file: lib/small_1.ex"
      assert capped_output =~ "remaining diff blocks are not shown"
      refute capped_output =~ "file: lib/small_50.ex"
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

    test "normalizes multi-edit edit_file arguments and rejects incomplete entries without inventing deletions" do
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
                       %{"Target" => "deleted", "Replacement" => ""},
                       %{"Target" => "incomplete_nil", "Replacement" => nil},
                       %{"Target" => "incomplete_missing"}
                     ]
                   }
                 }
               })

      assert args["path"] == "lib/provider.ex"

      assert Enum.map(args["edits"], &Map.take(&1, ["old_text", "new_text"])) == [
               %{"old_text" => "a", "new_text" => "b"},
               %{"old_text" => "deleted", "new_text" => ""}
             ]

      incomplete_single =
        Protocol.normalize_tool_args("edit_file", %{
          "Path" => "lib/provider.ex",
          "Target" => "do_not_delete"
        })

      assert incomplete_single["path"] == "lib/provider.ex"
      refute Map.has_key?(incomplete_single, "edits")
    end

    test "leaves canonical edit_file entries (including extra fields) and non-edit tool args intact" do
      canonical = %{
        "path" => "lib/app.ex",
        "edits" => [%{"old_text" => "x", "new_text" => "y", "occurrence" => 2}]
      }

      assert Protocol.normalize_tool_args("edit_file", canonical) == canonical

      other = %{"CommandLine" => "mix test"}
      assert Protocol.normalize_tool_args("run_command", other) == other
    end
  end
end
