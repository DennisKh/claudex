defmodule Claudex.Live.AsyncToolsTest do
  @moduledoc """
  End-to-end coverage of async tools in `Claudex.ToolRunner`: a call that
  outlasts its grace period is answered `running`, and its outcome reaches
  Claude as a late result.
  """

  use Claudex.TestSupport.LiveCase, async: false

  alias Claudex.{Error, Message, Stream, ToolRunner}
  alias Claudex.ToolRunner.Turn

  @moduletag timeout: 300_000

  defmodule CI do
    @moduledoc false
    use Claudex.Tool

    @doc "Runs the test suite of one package. A run takes minutes."
    @tool %{async: true}
    @spec run_tests(String.t()) :: String.t()
    def run_tests(_package) do
      Process.sleep(3_000)
      "227 passed, 1 failed: test_login"
    end

    @doc "Builds one package. A build takes minutes, and reports how far it got."
    @tool %{async: true}
    @spec build(String.t()) :: String.t()
    def build(_package) do
      Process.sleep(1_000)
      Claudex.Tool.send_progress("Compiled 12 of 40 modules.")
      Process.sleep(3_000)
      "Build succeeded."
    end

    @doc "Runs the benchmark suite of one package. A run takes many minutes."
    @tool %{async: true}
    @spec run_benchmarks(String.t()) :: String.t()
    def run_benchmarks(_package) do
      send(Claudex.Live.AsyncToolsTest, {:benchmarks_started, self()})
      Process.sleep(:timer.minutes(2))
      "p99 latency 41 ms"
    end
  end

  defp params(model, prompt \\ "Run the tests of the api package and tell me what failed.") do
    %{model: model, max_tokens: 1024, tools: CI, messages: [Message.user(prompt)]}
  end

  defp turns_until_cancelled(ref, turns \\ []) do
    receive do
      {:claudex, ^ref, {:turn, turn}} -> turns_until_cancelled(ref, [turn | turns])
      {:claudex, ^ref, {:event, _event}} -> turns_until_cancelled(ref, turns)
      {:claudex, ^ref, :cancelled} -> Enum.reverse(turns)
    after
      60_000 -> flunk("no :cancelled after #{length(turns)} turns")
    end
  end

  test "a slow call goes async, and its outcome reaches Claude as a late result", %{
    client: client
  } do
    turns =
      client
      |> ToolRunner.stream!(params("claude-haiku-5-5"), async: [grace_period: 200])
      |> Enum.to_list()

    assert %Turn{stop: :completed, running: []} = last = List.last(turns)
    assert Enum.any?(turns, &(&1.running != []))

    results =
      for %{content: blocks} <- last.messages,
          is_list(blocks),
          %{type: "tool_result"} = block <- blocks,
          do: block

    [call_id] = for %Turn{running: [id]} <- turns, uniq: true, do: id

    assert [%{status: "running"} | later] = Enum.filter(results, &(&1.tool_use_id == call_id))
    assert [%{content: "227 passed, 1 failed: test_login"}] = later
    assert Message.text(last.message) =~ "test_login"
  end

  test "a call's progress reaches Claude before its outcome", %{client: client} do
    params = params("claude-haiku-5-5", "Build the api package and tell me how it went.")

    assert {:ok, %Turn{stop: :completed, running: []} = last} =
             ToolRunner.run(client, params, async: [grace_period: 200, progress_interval: 500])

    [call_id] =
      for %{role: "assistant", content: blocks} <- last.messages,
          is_list(blocks),
          %{name: "build", id: id} <- blocks,
          do: id

    assert [%{status: "running"} | later] =
             for(
               %{content: blocks} <- last.messages,
               is_list(blocks),
               %{type: "tool_result", tool_use_id: ^call_id} = result <- blocks,
               do: result
             )

    assert Enum.any?(
             later,
             &(&1[:status] == "running" and &1.content =~ "Compiled 12 of 40 modules.")
           ),
           "the progress went out only with the call's result: #{inspect(later)}"

    assert List.last(later).content =~ "Build succeeded."
    refute Map.get(List.last(later), :status) == "running"
  end

  test "a cancel while a call runs ends it as failed and stops its process", %{client: client} do
    Process.register(self(), __MODULE__)
    params = params("claude-haiku-5-5", "Run the benchmarks of the api package.")

    {:ok, handle} = ToolRunner.stream_to(client, params, async: [grace_period: 200])

    assert_receive {:benchmarks_started, call_pid}, 60_000
    monitor = Process.monitor(call_pid)

    # Past the grace period, so the call has gone async whatever Claude does next.
    Process.sleep(1_000)
    assert Stream.cancel(handle) == :ok

    assert %Turn{stop: :cancelled, running: []} =
             last = List.last(turns_until_cancelled(handle.ref))

    assert_receive {:DOWN, ^monitor, :process, ^call_pid, _reason}, 5_000

    [call_id] =
      for %{role: "assistant", content: blocks} <- last.messages,
          is_list(blocks),
          %{name: "run_benchmarks", id: id} <- blocks,
          do: id

    results =
      for %{content: blocks} <- last.messages,
          is_list(blocks),
          %{type: "tool_result", tool_use_id: ^call_id} = result <- blocks,
          do: result

    assert %{status: "failed"} = List.last(results)
  end

  test "a model without async tools refuses a run that has one", %{client: client} do
    assert {:error, %Error{status: 400} = error} =
             ToolRunner.run(client, params("claude-haiku-4-5"))

    assert error.message =~ "does not support async tools"
  end
end
