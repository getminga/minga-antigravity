defmodule MingaAntigravity.ModelsTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.Models

  # `agy models` output as agy 2026-12 prints it, banner included.
  @listing """
  Fetching available models...
  gemini-4-neon-high\tGemini 4 Neon (High)
  gemini-4-neon-xhigh\tGemini 4 Neon (XHigh)
  gemini-4-neon-medium\tGemini 4 Neon (Medium)
  gemini-4-neon-low\tGemini 4 Neon (Low)
  gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
  gemini-4-carbon-high\tGemini 4 Carbon (High)
  gemini-4-carbon-low\tGemini 4 Carbon (Low)
  gemini-pro-orchestrator-neon\tOrchestrator (Neon)
  gemini-pro-orchestrator\tOrchestrator (Carbon)
  claude-opus-5-5-low\tClaude Opus 5.5 (Low)
  claude-opus-5-5-high\tClaude Opus 5.5 (High)
  """

  test "parse_listing reads id and name per line and skips the banner" do
    listed = Models.parse_listing(@listing)
    assert length(listed) == 11
    assert hd(listed) == %{id: "gemini-4-neon-high", name: "Gemini 4 Neon (High)"}
    assert Models.parse_listing("Fetching available models...\n") == []
  end

  test "collapse lists each model once with its levels lowest first" do
    assert Models.collapse(Models.parse_listing(@listing)) == [
             %{
               id: "gemini-4-neon",
               name: "Gemini 4 Neon",
               thinking_levels: ["low", "medium", "high", "xhigh"]
             },
             %{
               id: "gemini-4-carbon",
               name: "Gemini 4 Carbon",
               thinking_levels: ["low", "medium", "high"]
             },
             %{
               id: "gemini-pro-orchestrator-neon",
               name: "Orchestrator (Neon)",
               thinking_levels: []
             },
             %{id: "gemini-pro-orchestrator", name: "Orchestrator (Carbon)", thinking_levels: []},
             %{id: "claude-opus-5-5", name: "Claude Opus 5.5", thinking_levels: ["low", "high"]}
           ]
  end

  test "collapse reads ACP availableModels the same way" do
    acp = [
      %{"modelId" => "gemini-4-carbon-high", "name" => "Gemini 4 Carbon (High)"},
      %{"modelId" => "gemini-4-carbon-low", "name" => "Gemini 4 Carbon (Low)"}
    ]

    assert [%{id: "gemini-4-carbon", name: "Gemini 4 Carbon", thinking_levels: ["low", "high"]}] =
             acp |> Models.from_acp() |> Models.collapse()
  end

  test "a level must appear in both the id and the name" do
    assert [%{id: "odd-high", name: "Odd", thinking_levels: []}] =
             Models.collapse([%{id: "odd-high", name: "Odd"}])
  end

  test "split_id separates a level suffix" do
    assert Models.split_id("gemini-4-neon-xhigh") == {"gemini-4-neon", "xhigh"}

    assert Models.split_id("gemini-pro-orchestrator-neon") ==
             {"gemini-pro-orchestrator-neon", nil}

    assert Models.split_id("high") == {"high", nil}
  end
end
