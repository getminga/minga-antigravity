defmodule MingaAntigravity.UsageTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.Usage

  @sample_json JSON.encode!(%{
                 "status" => "SUCCESS",
                 "command" => %{
                   "name" => "usage",
                   "data" => %{
                     "groups" => [
                       %{
                         "name" => "Gemini Models",
                         "buckets" => [
                           %{
                             "id" => "gemini-weekly",
                             "name" => "Weekly Limit Remaining",
                             "window" => "weekly",
                             "remaining_fraction" => 0.5803,
                             "reset_time" => "2026-12-15T02:53:58Z"
                           },
                           %{
                             "id" => "gemini-5h",
                             "name" => "Five Hour Limit Remaining",
                             "window" => "5h",
                             "remaining_fraction" => 0.96,
                             "reset_time" => "2026-12-09T04:45:59Z"
                           }
                         ]
                       },
                       %{
                         "name" => "Claude and GPT models",
                         "buckets" => [
                           %{
                             "id" => "3p-5h",
                             "name" => "Five Hour Limit Remaining",
                             "window" => "5h",
                             "remaining_fraction" => 1,
                             "reset_time" => "1970-01-01T00:00:00Z"
                           }
                         ]
                       }
                     ]
                   }
                 }
               })

  test "parses agy usage --json output and formats summary" do
    assert {:ok, [gemini, claude]} = Usage.parse(@sample_json)
    assert gemini.name == "Gemini Models"

    assert [
             %{id: "gemini-weekly", window: "weekly", remaining_percent: 58},
             %{id: "gemini-5h", window: "5h", remaining_percent: 96}
           ] = gemini.buckets

    assert claude.name == "Claude and GPT models"
    assert [%{id: "3p-5h", window: "5h", remaining_percent: 100}] = claude.buckets

    assert Usage.format_summary([gemini, claude]) ==
             "Antigravity quota: Gemini Models (weekly: 58%, 5h: 96%) | Claude and GPT models (5h: 100%)"
  end

  test "handles signed-out and malformed JSON payloads" do
    assert {:error, "Antigravity CLI is not signed in. Run: agy"} =
             Usage.parse(JSON.encode!(%{"status" => "ERROR", "error" => "Not logged in"}))

    assert {:error, "Could not parse agy usage JSON output."} = Usage.parse("not json")

    assert {:error, "Unexpected agy usage output: missing quota groups."} =
             Usage.parse(JSON.encode!(%{"status" => "SUCCESS", "command" => %{}}))
  end

  test "fetch/1 invokes configured binary and handles non-zero exit or missing executable" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-antigravity-usage-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    ok_bin = Path.join(dir, "mock-agy-ok")
    File.write!(ok_bin, "#!/bin/sh\necho '#{@sample_json}'\n")
    File.chmod!(ok_bin, 0o755)

    assert {:ok, [_, _]} = Usage.fetch(binary: ok_bin)

    fail_bin = Path.join(dir, "mock-agy-fail")
    File.write!(fail_bin, "#!/bin/sh\necho 'Authentication required'\nexit 1\n")
    File.chmod!(fail_bin, 0o755)

    assert {:error, "Antigravity CLI is not signed in. Run: agy"} = Usage.fetch(binary: fail_bin)

    assert {:error, "Antigravity CLI (definitely-nonexistent-agy-bin) was not found on PATH."} =
             Usage.fetch(binary: "definitely-nonexistent-agy-bin")
  end
end
