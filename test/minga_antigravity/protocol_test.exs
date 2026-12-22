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

  test "initialize_params advertises form elicitation only when requested" do
    assert %{"clientCapabilities" => %{}} = Protocol.initialize_params()
    assert %{"clientCapabilities" => %{}} = Protocol.initialize_params(elicitation?: false)

    assert %{"clientCapabilities" => %{"elicitation" => %{"form" => %{}}}} =
             Protocol.initialize_params(elicitation?: true)
  end

  test "encodes JSON-RPC error responses" do
    encoded =
      IO.iodata_to_binary(Protocol.encode_error_response("req-9", -32_601, "Method not found"))

    assert String.ends_with?(encoded, "\n")

    assert {:error_response, "req-9", %{"code" => -32_601, "message" => "Method not found"}} =
             Protocol.decode_line(encoded)
  end

  describe "decode_elicitation/1 and encode_elicitation_outcome/2" do
    test "decodes titled single-select oneOf and maps accepted answer back to const value" do
      params = %{
        "mode" => "form",
        "toolCallId" => "elicit-1",
        "message" => "Choose a deployment mode.",
        "requestedSchema" => %{
          "type" => "object",
          "required" => ["deploy_mode"],
          "properties" => %{
            "deploy_mode" => %{
              "type" => "string",
              "title" => "Deploy mode",
              "description" => "Which strategy should we use?",
              "oneOf" => [
                %{
                  "const" => "blue_green",
                  "title" => "(Recommended) Blue/Green",
                  "description" => "Zero downtime"
                },
                %{"const" => "rolling", "title" => "Rolling"}
              ]
            }
          }
        }
      }

      assert {:ok, meta} = Protocol.decode_elicitation(params)
      assert meta.tool_call_id == "elicit-1"
      assert meta.mode == :structured

      assert %{
               "questions" => [
                 %{
                   "header" => "Deploy mode",
                   "prompt" => "Which strategy should we use?",
                   "multi_select" => false,
                   "options" => [
                     %{
                       "label" => "Blue/Green",
                       "description" => "Zero downtime",
                       "recommended" => true
                     },
                     %{"label" => "Rolling", "description" => "", "recommended" => false}
                   ]
                 }
               ]
             } = meta.question_args

      assert {:ok, %{"action" => "accept", "content" => %{"deploy_mode" => "blue_green"}}} =
               Protocol.encode_elicitation_outcome(
                 {:answered,
                  [%{header: "Deploy mode", status: :answered, choices: ["Blue/Green"], text: ""}]},
                 meta
               )

      assert {:ok, %{"action" => "decline"}} =
               Protocol.encode_elicitation_outcome(:declined, meta)

      assert {:ok, %{"action" => "cancel"}} =
               Protocol.encode_elicitation_outcome(:cancelled, meta)
    end

    test "decodes enum, multi-select anyOf/enum, boolean, and folds companion other field" do
      params = %{
        "mode" => "form",
        "message" => "Pick options",
        "requestedSchema" => %{
          "type" => "object",
          "required" => ["env"],
          "properties" => %{
            "env" => %{
              "type" => "string",
              "enum" => ["dev", "prod"],
              "default" => "dev"
            },
            "env_other" => %{"type" => "string", "title" => "Other env"},
            "features" => %{
              "type" => "array",
              "title" => "Features",
              "items" => %{
                "anyOf" => [
                  %{"const" => "auth", "title" => "Auth"},
                  %{"const" => "billing", "title" => "Billing"}
                ]
              }
            },
            "tags" => %{
              "type" => "array",
              "title" => "Tags",
              "items" => %{"enum" => ["v1", "beta"]}
            },
            "confirm" => %{
              "type" => "boolean",
              "title" => "Confirm"
            }
          }
        }
      }

      assert {:ok, meta} = Protocol.decode_elicitation(params)
      assert meta.mode == :structured
      assert length(meta.fields) == 4
      assert Enum.map(meta.fields, & &1.name) == ["env", "confirm", "features", "tags"]

      assert %{"questions" => [env_q, confirm_q, features_q, tags_q]} = meta.question_args
      assert env_q["options"] |> Enum.find(&(&1["label"] == "dev")) |> Map.fetch!("recommended")
      assert Enum.map(confirm_q["options"], & &1["label"]) == ["Yes", "No"]
      assert features_q["multi_select"] == true
      assert Enum.map(tags_q["options"], & &1["label"]) == ["v1", "beta"]

      assert {:ok,
              %{
                "action" => "accept",
                "content" => %{
                  "env" => "dev",
                  "confirm" => true,
                  "features" => ["auth", "billing"]
                }
              }} =
               Protocol.encode_elicitation_outcome(
                 {:answered,
                  [
                    answered("env", ["dev"]),
                    answered("Confirm", ["Yes"]),
                    answered("Features", ["Auth", "Billing"]),
                    %{header: "Tags", status: :not_answered}
                  ]},
                 meta
               )

      for {answer, explanation} <- [
            {%{header: "env", status: :not_answered}, "required elicitation property env"},
            {answered("env", [], "staging"), "required elicitation property env"},
            {answered("env", ["staging"]), "unknown option label"}
          ] do
        assert {:error, reason} =
                 Protocol.encode_elicitation_outcome(
                   {:answered,
                    [
                      answer,
                      answered("Confirm", ["Yes"]),
                      answered("Features", ["Auth", "Billing"]),
                      %{header: "Tags", status: :not_answered}
                    ]},
                   meta
                 )

        assert reason =~ explanation
      end
    end

    test "folds single companion field named other" do
      params = %{
        "mode" => "form",
        "message" => "Pick color",
        "requestedSchema" => %{
          "type" => "object",
          "properties" => %{
            "color" => %{"type" => "string", "enum" => ["red", "blue"]},
            "other" => %{"type" => "string"}
          }
        }
      }

      assert {:ok, meta} = Protocol.decode_elicitation(params)

      assert {:ok, %{"action" => "accept", "content" => %{"other" => "green"}}} =
               Protocol.encode_elicitation_outcome(
                 {:answered, [%{header: "color", status: :answered, choices: [], text: "green"}]},
                 meta
               )
    end

    test "decodes single plain free-text integer/string as legacy and coerces integer" do
      params = %{
        "mode" => "form",
        "message" => "How many replicas?",
        "requestedSchema" => %{
          "type" => "object",
          "properties" => %{
            "replicas" => %{"type" => "integer", "title" => "Replicas"}
          }
        }
      }

      assert {:ok, meta} = Protocol.decode_elicitation(params)
      assert meta.mode == :legacy
      assert %{"prompt" => "How many replicas?", "choices" => []} = meta.question_args

      assert {:ok, %{"action" => "accept", "content" => %{"replicas" => 3}}} =
               Protocol.encode_elicitation_outcome({:answered, "3"}, meta)

      assert {:ok, %{"action" => "cancel"}} =
               Protocol.encode_elicitation_outcome(:cancelled, meta)
    end

    test "sanitizes control characters, newlines in single-line fields, duplicates, and byte limits" do
      long_title = String.duplicate("é", 200)

      params = %{
        "mode" => "form",
        "message" => "Hello\x00world",
        "requestedSchema" => %{
          "type" => "object",
          "properties" => %{
            "choice" => %{
              "type" => "string",
              "title" => "Line1\nLine2\t" <> String.duplicate("a", 100),
              "oneOf" => [
                %{"const" => "a", "title" => "(Recommended) Opt\nOne"},
                %{"const" => "b", "title" => "(Recommended) Opt\nOne"},
                %{"const" => "c", "title" => long_title}
              ]
            }
          }
        }
      }

      assert {:ok, meta} = Protocol.decode_elicitation(params)
      [step] = meta.question_args["questions"]
      assert byte_size(step["header"]) <= 64
      refute step["header"] =~ ~r/[\t\n]/
      refute step["prompt"] =~ "\x00"

      labels = Enum.map(step["options"], & &1["label"])
      assert Enum.uniq(labels) == labels
      assert Enum.all?(labels, &(byte_size(&1) <= 256 and String.valid?(&1)))
      assert Enum.count(step["options"], & &1["recommended"]) == 1
    end

    test "rejects url mode, >4 fields, >8 options, and multi-field forms with free-text property" do
      assert {:error, _} =
               Protocol.decode_elicitation(%{
                 "mode" => "url",
                 "requestedSchema" => %{"properties" => %{"a" => %{"type" => "string"}}}
               })

      five_props =
        Map.new(1..5, fn i -> {"q#{i}", %{"type" => "boolean"}} end)

      assert {:error, _} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "requestedSchema" => %{"properties" => five_props}
               })

      nine_opts = Enum.map(1..9, &"opt#{&1}")

      assert {:error, _} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "requestedSchema" => %{"properties" => %{"x" => %{"enum" => nine_opts}}}
               })

      assert {:error, _} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "requestedSchema" => %{
                   "properties" => %{
                     "a" => %{"type" => "boolean"},
                     "b" => %{"type" => "string"}
                   }
                 }
               })

      assert {:error, _} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "requestedSchema" => %{
                   "properties" => %{
                     "bad" => %{"enum" => [%{"nested" => true}, "ok"]}
                   }
                 }
               })
    end

    test "legacy scalar and array enums reject text outside their options" do
      for {schema, accepted} <- [
            {%{"type" => "string", "enum" => ["only"]}, "only"},
            {%{"type" => "array", "items" => %{"enum" => ["only"]}}, ["only"]}
          ] do
        assert {:ok, meta} = decode_form(%{"value" => schema})
        assert meta.mode == :legacy

        assert {:ok, %{"action" => "accept", "content" => %{"value" => ^accepted}}} =
                 Protocol.encode_elicitation_outcome({:answered, "only"}, meta)

        assert {:error, reason} = Protocol.encode_elicitation_outcome({:answered, "custom"}, meta)
        assert reason =~ "allowed option"
      end
    end

    test "legacy text can use an optional companion instead of an optional enum" do
      assert {:ok, meta} =
               decode_form(%{
                 "mode" => %{"type" => "string", "enum" => ["fast"]},
                 "mode_other" => %{"type" => "string"}
               })

      assert {:ok, %{"action" => "accept", "content" => %{"mode_other" => "custom"}}} =
               Protocol.encode_elicitation_outcome({:answered, "custom"}, meta)
    end

    test "typed text must coerce to a value allowed by the schema" do
      assert {:ok, typed_meta} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "message" => "Pick values",
                 "requestedSchema" => %{
                   "type" => "object",
                   "properties" => %{
                     "retries" => %{
                       "type" => "integer",
                       "oneOf" => [
                         %{"const" => 1, "title" => "One"},
                         %{"const" => 2, "title" => "Two"}
                       ]
                     },
                     "enable" => %{"type" => "boolean", "title" => "   "}
                   }
                 }
               })

      assert %{"questions" => [enable_q, _retries]} = typed_meta.question_args
      assert enable_q["header"] == "enable"

      assert {:ok, %{"action" => "accept", "content" => %{"retries" => 2, "enable" => true}}} =
               Protocol.encode_elicitation_outcome(
                 {:answered, [answered("enable", [], "yes"), answered("retries", [], "2")]},
                 typed_meta
               )

      for {enable, retries, explanation} <- [
            {"yes", "5", "not an allowed option"},
            {"yes", "2.5", "type integer"},
            {"maybe", "2", "type boolean"}
          ] do
        assert {:error, reason} =
                 Protocol.encode_elicitation_outcome(
                   {:answered,
                    [answered("enable", [], enable), answered("retries", [], retries)]},
                   typed_meta
                 )

        assert reason =~ explanation
      end
    end

    test "uses unique fallback labels for empty titled scalar choices" do
      assert {:ok, empty_meta} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "message" => "Pick one",
                 "requestedSchema" => %{
                   "type" => "object",
                   "properties" => %{
                     "choice" => %{
                       "oneOf" => [
                         %{"const" => "", "title" => ""},
                         %{"const" => " ", "title" => "  "}
                       ]
                     }
                   }
                 }
               })

      assert %{"questions" => [%{"options" => [opt1, opt2]}]} = empty_meta.question_args
      assert opt1["label"] == "Option"
      assert opt2["label"] == "Option (2)"
    end

    test "validates matching numeric and string bounds after legacy text coercion" do
      for {schema, cases} <- [
            {%{"type" => "string", "minLength" => 2, "maxLength" => 3},
             [{"e\u0301", {:ok, "e\u0301"}}, {"é", "minLength"}, {"éééé", "maxLength"}]},
            {%{"type" => "integer", "minimum" => 1, "maximum" => 3},
             [
               {"1", {:ok, 1}},
               {"3", {:ok, 3}},
               {"0", "minimum"},
               {"4", "maximum"},
               {"3x", "integer"}
             ]},
            {%{"type" => "number", "minimum" => 0.5, "maximum" => 1.5},
             [{"1.5", {:ok, 1.5}}, {"0.4", "minimum"}, {"1.6", "maximum"}, {"1.5x", "number"}]}
          ] do
        assert {:ok, meta} = decode_form(%{"value" => schema})

        for {text, expected} <- cases do
          result = Protocol.encode_elicitation_outcome({:answered, text}, meta)

          case expected do
            {:ok, value} ->
              assert {:ok, %{"content" => %{"value" => ^value}}} = result

            keyword ->
              assert {:error, reason} = result
              assert reason =~ keyword
          end
        end
      end
    end

    test "validates structured array bounds, item constraints, and actual option values" do
      assert {:ok, meta} =
               decode_form(%{
                 "features" => %{
                   "type" => "array",
                   "minItems" => 2,
                   "maxItems" => 2,
                   "uniqueItems" => true,
                   "items" => %{
                     "type" => "string",
                     "minLength" => 2,
                     "anyOf" => [
                       %{"const" => "auth", "title" => "Auth"},
                       %{"const" => "auth", "title" => "Auth alias"},
                       %{"const" => "billing", "title" => "Billing"},
                       %{"const" => "x", "title" => "Short"}
                     ]
                   }
                 }
               })

      assert {:ok, %{"content" => %{"features" => ["auth", "billing"]}}} =
               Protocol.encode_elicitation_outcome(
                 {:answered, [answered("features", ["Auth", "Billing"])]},
                 meta
               )

      for {choices, text, explanation} <- [
            {["Auth"], "", "minItems"},
            {["Auth", "Auth alias", "Billing"], "", "maxItems"},
            {["Auth", "Auth alias"], "", "uniqueItems"},
            {["Auth", "Short"], "", "array item value violates minLength"},
            {["Auth"], "search", "array item value is not an allowed option"},
            {["Auth", "billing"], "", "unknown option label"}
          ] do
        assert {:error, reason} =
                 Protocol.encode_elicitation_outcome(
                   {:answered, [answered("features", choices, text)]},
                   meta
                 )

        assert reason =~ explanation
      end
    end

    test "validates both the required array and the folded companion when supplied together" do
      assert {:ok, meta} =
               decode_form(
                 %{
                   "features" => %{
                     "type" => "array",
                     "items" => %{"enum" => ["auth", "billing"]}
                   },
                   "features_other" => %{"type" => "string", "minLength" => 2, "maxLength" => 6}
                 },
                 %{"required" => ["features"], "additionalProperties" => false}
               )

      assert {:ok, %{"content" => %{"features" => ["auth"], "features_other" => "search"}}} =
               Protocol.encode_elicitation_outcome(
                 {:answered, [answered("features", ["auth"], "search")]},
                 meta
               )

      for {choices, text, explanation} <- [
            {[], "search", "required elicitation property features"},
            {["auth"], "s", "features_other: value violates minLength"},
            {["auth"], "searching", "features_other: value violates maxLength"}
          ] do
        assert {:error, reason} =
                 Protocol.encode_elicitation_outcome(
                   {:answered, [answered("features", choices, text)]},
                   meta
                 )

        assert reason =~ explanation
      end

      assert {:error, "Invalid Minga elicitation outcome"} =
               Protocol.encode_elicitation_outcome({:answered, []}, meta)
    end

    test "rejects malformed and unsupported validation rather than dropping it" do
      for {schema, property, explanation} <- [
            {%{"type" => "array"}, %{"type" => "boolean"}, "type must be object"},
            {%{"required" => ["unknown"]}, %{"type" => "boolean"}, "required"},
            {%{"required" => "value"}, %{"type" => "boolean"}, "required"},
            {%{"minProperties" => 1}, %{"type" => "boolean"},
             ~s(unsupported schema keyword "minProperties")},
            {%{}, %{"type" => "string", "format" => "email"},
             ~s(unsupported schema keyword "format")},
            {%{}, %{"type" => "string", "pattern" => "^a"},
             ~s(unsupported schema keyword "pattern")},
            {%{}, %{"type" => "string", "minLength" => -1}, "invalid minLength"},
            {%{}, %{"type" => "integer", "minimum" => 5, "maximum" => 1},
             "minimum cannot exceed maximum"},
            {%{}, %{"type" => "string", "enum" => []}, "enum must be a non-empty list"},
            {%{}, %{"type" => "boolean", "enum" => "not a list"},
             "enum must be a non-empty list"},
            {%{}, %{"type" => "array", "items" => %{"type" => "string"}},
             "items must define enum or anyOf"},
            {%{}, %{"type" => "array", "items" => %{"enum" => ["x"], "pattern" => "^x"}},
             ~s(unsupported schema keyword "pattern")},
            {%{}, %{"oneOf" => [%{"const" => "x", "title" => "X", "not" => %{"const" => "x"}}]},
             ~s(unsupported schema keyword "not")},
            {%{}, %{"oneOf" => [%{"const" => %{"x" => 1}, "title" => "X"}]}, "non-scalar"},
            {%{},
             %{"type" => "array", "items" => %{"anyOf" => [%{"const" => ["x"], "title" => "X"}]}},
             "non-scalar"}
          ] do
        assert {:error, reason} = decode_form(%{"value" => property}, schema)
        assert reason =~ explanation
      end
    end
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

    test "decodes cancelled and canceled tool_call_update statuses as terminal tool_end events" do
      for status <- ["cancelled", "canceled"] do
        assert {:tool_end, "c-cancel", "run_command", :cancelled, "aborted", true} =
                 Protocol.decode_session_update(%{
                   "update" => %{
                     "sessionUpdate" => "tool_call_update",
                     "toolCallId" => "c-cancel",
                     "name" => "run_command",
                     "status" => status,
                     "rawOutput" => %{"output" => "aborted"}
                   }
                 })
      end
    end
  end

  defp decode_form(properties, schema_overrides \\ %{}) do
    schema = Map.merge(%{"type" => "object", "properties" => properties}, schema_overrides)
    Protocol.decode_elicitation(%{"requestedSchema" => schema})
  end

  defp answered(header, choices, text \\ ""),
    do: %{header: header, status: :answered, choices: choices, text: text}
end
