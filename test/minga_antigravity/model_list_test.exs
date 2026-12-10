defmodule MingaAntigravity.ModelListTest do
  use ExUnit.Case, async: true

  alias MingaAntigravity.ModelList

  # A runner the test controls: it says it started, then waits for the test's answer.
  defp controlled_runner(test) do
    fn binary ->
      send(test, {:runner_started, self(), binary})

      receive do
        {:answer, answer} -> answer
      end
    end
  end

  defp reporter(test), do: fn outcome -> send(test, {:reported, outcome}) end

  test "start_link returns while agy models is still running, and the models are reported when it answers" do
    test = self()

    {:ok, pid} =
      ModelList.start_link(
        binary: "agy",
        runner: controlled_runner(test),
        reporter: reporter(test)
      )

    # The command is running and has not answered, yet the process is up and answering calls.
    assert_receive {:runner_started, runner, "agy"}
    assert %{task: %Task{}} = :sys.get_state(pid)
    refute_received {:reported, _outcome}

    send(
      runner,
      {:answer,
       {:ok, "Fetching available models...\ngemini-4-carbon-high\tGemini 4 Carbon (High)\n"}}
    )

    assert_receive {:reported,
                    {:models, [%{id: "gemini-4-carbon-high", name: "Gemini 4 Carbon (High)"}]}}
  end

  test "a failing, empty or silent listing reports why instead of models" do
    test = self()

    for {answer, expected} <- [
          {{:error, "agy models exited with 1: not signed in"}, "not signed in"},
          {{:ok, "Fetching available models...\n"}, "listed none"}
        ] do
      {:ok, _pid} =
        ModelList.start_link(runner: controlled_runner(test), reporter: reporter(test))

      assert_receive {:runner_started, runner, _binary}
      send(runner, {:answer, answer})
      assert_receive {:reported, {:failed, reason}}
      assert reason =~ expected
    end

    # A runner that never answers is stopped when its time runs out.
    {:ok, _pid} =
      ModelList.start_link(
        runner: controlled_runner(test),
        reporter: reporter(test),
        timeout_ms: 1
      )

    assert_receive {:runner_started, runner, _binary}
    ref = Process.monitor(runner)
    assert_receive {:reported, {:failed, reason}}
    assert reason =~ "did not answer"
    assert_receive {:DOWN, ^ref, :process, ^runner, _reason}
  end

  test "the failure label keeps the provider's ready label and names the reason" do
    assert ModelList.failed_label("agy models timed out") ==
             "Antigravity CLI (ACP) · models not listed yet: agy models timed out"
  end
end
