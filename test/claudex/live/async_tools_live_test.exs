defmodule Claudex.Live.AsyncToolsTest do
  @moduledoc """
  End-to-end coverage of async tools in `Claudex.ToolRunner`: a call that
  outlasts its grace period is answered `running`, and its outcome reaches
  Claude as a late result.
  """

  use Claudex.TestSupport.LiveCase, async: false

  alias Claudex.{Error, Message, ToolRunner}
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
  end

  defp params(model) do
    %{
      model: model,
      max_tokens: 1024,
      tools: CI,
      messages: [Message.user("Run the tests of the api package and tell me what failed.")]
    }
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

  test "a model without async tools refuses a run that has one", %{client: client} do
    assert {:error, %Error{status: 400} = error} =
             ToolRunner.run(client, params("claude-haiku-4-5"))

    assert error.message =~ "does not support async tools"
  end
end
