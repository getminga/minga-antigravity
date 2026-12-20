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

      assert %{"action" => "accept", "content" => %{"deploy_mode" => "blue_green"}} =
               Protocol.encode_elicitation_outcome(
                 {:answered,
                  [%{header: "Deploy mode", status: :answered, choices: ["Blue/Green"], text: ""}]},
                 meta
               )

      assert %{"action" => "decline"} = Protocol.encode_elicitation_outcome(:declined, meta)
      assert %{"action" => "cancel"} = Protocol.encode_elicitation_outcome(:cancelled, meta)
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

      assert %{
               "action" => "accept",
               "content" => %{
                 "env_other" => "staging",
                 "confirm" => true,
                 "features" => ["auth", "billing", "search"]
               }
             } =
               Protocol.encode_elicitation_outcome(
                 {:answered,
                  [
                    %{header: "env", status: :answered, choices: [], text: "staging"},
                    %{header: "Confirm", status: :answered, choices: ["Yes"], text: ""},
                    %{
                      header: "Features",
                      status: :answered,
                      choices: ["Auth", "Billing"],
                      text: "search"
                    },
                    %{header: "Tags", status: :not_answered}
                  ]},
                 meta
               )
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
      assert [%{name: "color", other_field: "other"}] = meta.fields

      assert %{"action" => "accept", "content" => %{"other" => "green"}} =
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

      assert %{"action" => "accept", "content" => %{"replicas" => 3}} =
               Protocol.encode_elicitation_outcome({:answered, "3"}, meta)

      assert %{"action" => "cancel"} = Protocol.encode_elicitation_outcome(:cancelled, meta)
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

    test "handles legacy multi-select array, legacy companion other field, empty option fallback, and typed coercion" do
      assert {:ok, arr_meta} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "message" => "Pick tags",
                 "requestedSchema" => %{
                   "type" => "object",
                   "properties" => %{
                     "tags" => %{"type" => "array", "items" => %{"enum" => ["only"]}}
                   }
                 }
               })

      assert arr_meta.mode == :legacy

      assert %{"action" => "accept", "content" => %{"tags" => ["only"]}} =
               Protocol.encode_elicitation_outcome({:answered, "only"}, arr_meta)

      assert %{"action" => "accept", "content" => %{"tags" => ["custom"]}} =
               Protocol.encode_elicitation_outcome({:answered, "custom"}, arr_meta)

      assert {:ok, other_meta} =
               Protocol.decode_elicitation(%{
                 "mode" => "form",
                 "message" => "Pick mode",
                 "requestedSchema" => %{
                   "type" => "object",
                   "properties" => %{
                     "mode" => %{"type" => "string", "enum" => ["fast"]},
                     "mode_other" => %{"type" => "string"}
                   }
                 }
               })

      assert %{"action" => "accept", "content" => %{"mode_other" => "custom"}} =
               Protocol.encode_elicitation_outcome({:answered, "custom"}, other_meta)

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

      assert %{"action" => "accept", "content" => %{"retries" => 5, "enable" => true}} =
               Protocol.encode_elicitation_outcome(
                 {:answered,
                  [
                    %{header: "enable", status: :answered, choices: [], text: "yes"},
                    %{header: "retries", status: :answered, choices: [], text: "5"}
                  ]},
                 typed_meta
               )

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
                         %{"const" => %{"x" => 1}, "title" => "  "}
                       ]
                     }
                   }
                 }
               })

      assert %{"questions" => [%{"options" => [opt1, opt2]}]} = empty_meta.question_args
      assert opt1["label"] == "Option"
      assert opt2["label"] == "Option (2)"
    end
  end
end
