defmodule Claudex.ToolRunnerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Claudex.{Client, ContentBlock, Error, Message, Skill, ToolRunner}
  alias Claudex.Stream.{Event, Handle}
  alias Claudex.TestSupport.{Fixtures, MessageStream}
  alias Claudex.ToolRunner.Turn

  defmodule Calculator do
    use Claudex.Tool

    @doc "Adds two integers."
    @tool true
    @spec add(integer(), integer()) :: integer()
    def add(a, b), do: a + b

    @doc "Refuses anything negative."
    @tool true
    @spec halve(integer()) :: integer()
    def halve(n) when n < 0, do: raise(Claudex.Tool.Error, "negative numbers are not allowed")
    def halve(n), do: div(n, 2)

    @doc "Stands in for a tool with a bug in it."
    @tool true
    @spec explode() :: integer()
    def explode, do: raise(KeyError, key: :missing, term: %{})

    @doc "Returns structured data."
    @tool true
    @spec lookup(String.t()) :: map()
    def lookup(key), do: %{key => "value"}

    @doc "Returns something JSON can't encode."
    @tool true
    @spec unencodable() :: any()
    def unencodable, do: {:error, :not_found}
  end

  defmodule Revenue do
    use Claudex.Tool

    @doc "Returns the revenue in dollars for a customer id such as C1, C2 or C3."
    @tool true
    @spec revenue(String.t()) :: integer()
    def revenue(id), do: Map.get(%{"C1" => 100, "C2" => 250, "C3" => 75}, id, 0)
  end

  defmodule StallingTransport do
    @moduledoc """
    Serves the first event of a reply and then stalls, the way the API does
    while the model is still writing. A plug stub can't do this: Req collects a
    plug's response before handing it over, so nothing arrives until it returns.
    """

    @first_event """
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_1","role":"assistant","content":[],"usage":{"input_tokens":3,"output_tokens":1}}}

    """

    @stall :timer.seconds(5)

    @doc false
    def run(request) do
      {_action, acc} =
        request.into.({:data, @first_event}, {request, Req.Response.new(status: 200)})

      Process.sleep(@stall)

      acc
    end
  end

  defmodule Ledger do
    @moduledoc """
    Reports every time it runs. Under `run/3` a tool runs in the calling
    process, so the report lands in the test's own mailbox.
    """

    use Claudex.Tool

    @doc "Adds two integers."
    @tool true
    @spec add(integer(), integer()) :: integer()
    def add(a, b) do
      send(self(), {:ran, a, b})

      a + b
    end
  end

  defmodule Tattler do
    @moduledoc """
    Reports that it ran, for a test whose point is that it must not. The
    forwarder propagates `$callers`, so the test process is at the head of it.
    """

    use Claudex.Tool

    @doc "Adds two integers."
    @tool true
    @spec add(integer(), integer()) :: integer()
    def add(a, b) do
      [caller | _rest] = Process.get(:"$callers")
      send(caller, {:tool_ran, a, b})

      a + b
    end
  end

  defmodule Gate do
    @moduledoc """
    Holds its call open until the test lets it finish, so a cancel can land
    while a tool runs, between one request and the next.
    """

    use Claudex.Tool

    @doc "Adds two integers."
    @tool true
    @spec add(integer(), integer()) :: integer()
    def add(a, b) do
      [caller | _rest] = Process.get(:"$callers")
      send(caller, {:tool_started, self()})

      receive do
        :finish -> a + b
      end
    end
  end

  defmodule Latch do
    @moduledoc """
    Holds its call open until the test lets it finish, telling the test, not
    whichever process started it, so it works however deep the conversation
    runs below the caller.
    """

    use Claudex.Tool

    @doc "Adds two integers."
    @tool true
    @spec add(integer(), integer()) :: integer()
    def add(a, b) do
      send(List.last(Process.get(:"$callers")), {:tool_started, self()})

      receive do
        :finish -> a + b
      end
    end
  end

  defmodule CancelOn do
    @moduledoc """
    Sends a cancel from inside the process running the conversation the
    `nth` time a telemetry event fires there, which lands it at an exact
    point in the loop that no message from outside can reach reliably.
    """

    @doc false
    def handle(_event, _measurements, _metadata, config) do
      %{owner: owner, ref: ref, nth: nth, count: count} = config

      if owner in [self() | Process.get(:"$callers", [])] do
        :counters.add(count, 1, 1)

        if :counters.get(count, 1) == nth, do: send(self(), {:claudex_cancel, ref})
      end
    end
  end

  defmodule ToolThenStallTransport do
    @moduledoc """
    Emits a complete `tool_use` block, then stalls before `message_delta` and
    `message_stop` — the wire shape when a reply is cut off after Claude has
    finished asking for a tool but before the turn itself has finished.
    """

    @blocks ~S"""
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_1","role":"assistant","content":[],"usage":{"input_tokens":3,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"add","input":{}}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"a\":1,\"b\":2}"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    """

    @stall :timer.seconds(5)

    @doc false
    def blocks, do: @blocks

    @doc false
    def run(request) do
      {_action, acc} =
        request.into.({:data, @blocks}, {request, Req.Response.new(status: 200)})

      Process.sleep(@stall)

      acc
    end
  end

  defmodule ToolThenCloseTransport do
    @moduledoc """
    Emits a complete `tool_use` block, then ends the response without
    `message_delta` or `message_stop`, the way a dropped connection does.
    """

    @doc false
    def run(request) do
      {_action, acc} =
        request.into.(
          {:data, ToolThenStallTransport.blocks()},
          {request, Req.Response.new(status: 200)}
        )

      acc
    end
  end

  defmodule SilentTransport do
    @moduledoc """
    Stalls before sending anything at all, so a cancel arrives while the reply
    has not started.
    """

    @stall :timer.seconds(5)

    @doc false
    def run(request) do
      Process.sleep(@stall)

      {request, Req.Response.new(status: 200)}
    end
  end

  @params %{
    model: "claude-haiku-4-5",
    max_tokens: 64,
    tools: Calculator,
    messages: [%{role: "user", content: "What is 12 plus 30?"}]
  }

  defp client do
    Client.new(
      api_key: "sk-ant-test",
      max_retries: 0,
      req_options: [plug: {Req.Test, __MODULE__}]
    )
  end

  defp message(content, stop_reason) do
    %{
      "id" => "msg_#{System.unique_integer([:positive])}",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-haiku-4-5",
      "content" => content,
      "stop_reason" => stop_reason,
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
  end

  defp tool_use(name, input, id \\ "toolu_1") do
    %{"type" => "tool_use", "id" => id, "name" => name, "input" => input}
  end

  defp text(text), do: %{"type" => "text", "text" => text}

  # Lets the first `allowed` calls run, then halts on every one after.
  defp halt_after(allowed) do
    {:ok, agent} = Agent.start_link(fn -> allowed end)

    fn _call ->
      Agent.get_and_update(agent, fn
        0 -> {{:halt, :awaiting_approval}, 0}
        left -> {:ok, left - 1}
      end)
    end
  end

  defp server_tool_use(name, input) do
    %{"type" => "server_tool_use", "id" => "srvtoolu_1", "name" => name, "input" => input}
  end

  defp respond_with(replies) do
    {:ok, counter} = Agent.start_link(fn -> replies end)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      # The request runs in a process the test never sees, so report home.
      send(test_pid, {:sent, Jason.decode!(raw_body)})

      reply = Agent.get_and_update(counter, fn [head | tail] -> {head, tail} end)

      MessageStream.respond(conn, reply)
    end)
  end

  test "run/3 dispatches the tool and returns the final reply with the history" do
    respond_with([
      message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
      message([text("12 plus 30 is 42.")], "end_turn")
    ])

    assert {:ok, %Turn{stop: :completed} = turn} = ToolRunner.run(client(), @params)

    assert Message.text(turn.message) == "12 plus 30 is 42."
    assert length(turn.messages) == 4

    history = turn.messages

    # The history is plain data all the way through: the reply was converted on
    # the way in, so this can be stored and read back without changing shape.
    assert [
             %{role: "user", content: "What is 12 plus 30?"},
             %{role: "assistant", content: [%{type: "tool_use", name: "add"}]},
             %{role: "user", content: [%{type: "tool_result", content: "42", is_error: false}]},
             %{role: "assistant", content: [%{type: "text", text: "12 plus 30 is 42."}]}
           ] = history

    assert {:ok, _json} = Jason.encode(history)
  end

  test "the deprecated stream/3 still yields the turns stream!/3 does" do
    respond_with([
      message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
      message([text("42")], "end_turn")
    ])

    # apply/3, so the call compiles without the deprecation warning
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    turns = ToolRunner |> apply(:stream, [client(), @params]) |> Enum.to_list()

    assert [%Turn{stop: nil}, %Turn{stop: :completed}] = turns
  end

  test "stream!/3 yields a turn per reply, carrying the history so far" do
    respond_with([
      message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
      message([text("3")], "end_turn")
    ])

    assert [first, second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert %Turn{index: 1, stop: nil} = first
    assert Turn.tool_use?(first)
    assert [%{content: "3", is_error: false}] = first.tool_results
    assert length(first.messages) == 3

    assert %Turn{index: 2, tool_uses: [], tool_results: [], stop: :completed} = second
    refute Turn.tool_use?(second)
    assert length(second.messages) == 4
  end

  test "stream!/3 stops the conversation when the caller halts" do
    respond_with([
      message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
      message([text("3")], "end_turn")
    ])

    turn =
      client()
      |> ToolRunner.stream!(@params)
      |> Enum.reduce_while(nil, fn turn, _last -> {:halt, turn} end)

    assert %Turn{index: 1} = turn

    # One request went out; halting stopped the second from ever being sent.
    assert_received {:sent, _first}
    refute_received {:sent, _second}
  end

  defmodule Reader do
    use Claudex.Tool

    @doc "Reads a file and returns its bytes."
    @tool true
    @spec read(String.t()) :: binary()
    def read(_path), do: <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A>>
  end

  test "a tool returning bytes does not break the request that carries them back" do
    respond_with([
      message([tool_use("read", %{"path" => "logo.png"})], "tool_use"),
      message([text("done")], "end_turn")
    ])

    # The result goes into the next request's JSON body. Bytes a file gave
    # back are a binary, so they passed straight through and failed the
    # request rather than the tool, with the tool's own name nowhere in it.
    assert {:ok, %Turn{stop: :completed}} =
             ToolRunner.run(client(), %{@params | tools: Reader})

    assert_received {:sent, _first}
    assert_received {:sent, second}

    assert [_user, _assistant, %{"role" => "user", "content" => [result]}] = second["messages"]
    assert result["content"] =~ "137"
  end

  defmodule Blocks do
    use Claudex.Tool

    alias Claudex.ContentBlock.{Image, SearchResult, Text, ToolReference}

    @doc "Takes a picture."
    @tool true
    @spec picture() :: Image.t()
    def picture, do: Image.base64("iVBORw0KGgo=", "image/png")

    @doc "Searches the docs."
    @tool true
    @spec search() :: [SearchResult.t() | Text.t()]
    def search do
      [%Text{text: "One hit."}, SearchResult.new("https://docs.example/a", "A", "Alpha.")]
    end

    @doc "Finds tools."
    @tool true
    @spec find() :: {:content, [map() | ToolReference.t()]}
    def find,
      do: {:content, [%{type: "tool_reference", tool_name: "add"}, ToolReference.new("sub")]}

    @doc "Says done."
    @tool true
    @spec done() :: {:content, String.t()}
    def done, do: {:content, "done"}

    @doc "Lists users."
    @tool true
    @spec users() :: [map()]
    def users, do: [%{"type" => "user", "name" => "ann"}]

    @doc "Quotes a cited answer."
    @tool true
    @spec quote_answer() :: Text.t()
    def quote_answer do
      %Text{text: "Kyiv.", citations: [%{"type" => "char_location", "cited_text" => "Kyiv"}]}
    end

    @doc "Tags one block."
    @tool true
    @spec one_block() :: {:content, map()}
    def one_block, do: {:content, %{type: "text", text: "one"}}

    @doc "Tags bytes that aren't text."
    @tool true
    @spec bytes() :: {:content, binary()}
    def bytes, do: {:content, <<0xFF, 0xFE>>}

    @doc "Lists nothing."
    @tool true
    @spec nothing() :: []
    def nothing, do: []
  end

  defp sent_result(tool) do
    respond_with([
      message([tool_use(tool, %{})], "tool_use"),
      message([text("ok")], "end_turn")
    ])

    assert {:ok, %Turn{stop: :completed}} = ToolRunner.run(client(), %{@params | tools: Blocks})

    assert_received {:sent, _first}
    assert_received {:sent, second}
    assert [_user, _assistant, %{"content" => [result]}] = second["messages"]

    result["content"]
  end

  describe "a tool's return value" do
    test "is sent as content when it is a block struct" do
      assert [%{"type" => "image", "source" => %{"type" => "base64"}}] = sent_result("picture")
    end

    test "is sent as content when it is a list of block structs" do
      assert [
               %{"type" => "text", "text" => "One hit."},
               %{
                 "type" => "search_result",
                 "source" => "https://docs.example/a",
                 "title" => "A",
                 "content" => [%{"type" => "text", "text" => "Alpha."}]
               }
             ] = sent_result("search")
    end

    test "is sent as content when tagged {:content, blocks}, maps and structs alike" do
      assert sent_result("find") == [
               %{"type" => "tool_reference", "tool_name" => "add"},
               %{"type" => "tool_reference", "tool_name" => "sub"}
             ]
    end

    test "is sent as text when tagged {:content, text}" do
      assert sent_result("done") == "done"
    end

    test "that is a Text with citations is sent without them, which a tool result can't carry" do
      assert sent_result("quote_answer") == [%{"type" => "text", "text" => "Kyiv."}]
    end

    test "is sent as content when tagged {:content, block} with one block" do
      assert sent_result("one_block") == [%{"type" => "text", "text" => "one"}]
    end

    test "tagged {:content, bytes} that aren't valid UTF-8 is described instead" do
      assert sent_result("bytes") == ~s(<<255, 254>>)
    end

    test "that is a list of plain maps is data, sent as JSON" do
      assert sent_result("users") == ~s([{"name":"ann","type":"user"}])
    end

    test "that is an empty list is data, sent as JSON" do
      assert sent_result("nothing") == "[]"
    end
  end

  defmodule Thermometer do
    use Claudex.Tool

    @doc "Reads the temperature in a city."
    @tool true
    @spec get_temperature(String.t()) :: String.t()
    def get_temperature(city) do
      send(self(), {:called, city})
      "18"
    end
  end

  # The recorded call, cut before its last input fragment, so the JSON never closes.
  defp unclosed_tool_call do
    "tool_use_stream"
    |> Fixtures.sse!()
    |> String.split("\n\n")
    |> Enum.reject(&String.contains?(&1, ~s("partial_json":"\\"}")))
    |> Enum.join("\n\n")
  end

  test "a call whose input doesn't decode is answered as invalid, without running the tool" do
    {:ok, replies} = Agent.start_link(fn -> [:unclosed, :done] end)
    test_pid = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:claudex, :tool, :stop],
      fn _event, _measurements, metadata, _config ->
        send(test_pid, {:outcome, metadata.outcome})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:sent, Jason.decode!(raw_body)})

      case Agent.get_and_update(replies, fn [head | tail] -> {head, tail} end) do
        :unclosed -> Plug.Conn.send_resp(conn, 200, unclosed_tool_call())
        :done -> MessageStream.respond(conn, message([text("Sorry.")], "end_turn"))
      end
    end)

    assert {:ok, %Turn{stop: :completed}} =
             ToolRunner.run(client(), %{@params | tools: Thermometer})

    refute_received {:called, _city}
    assert_received {:outcome, :invalid_input}

    assert_received {:sent, _first}
    assert_received {:sent, second}
    assert [_user, _assistant, %{"content" => [result]}] = second["messages"]
    assert result["is_error"] == true
    assert Jason.decode!(result["content"]) == %{"INVALID_JSON" => ~s({"arg": "Paris)}
  end

  defp rome_and_unclosed_paris do
    events =
      [
        {"message_start",
         %{
           "type" => "message_start",
           "message" => %{
             "id" => "msg_1",
             "type" => "message",
             "role" => "assistant",
             "model" => "claude-haiku-4-5",
             "content" => [],
             "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
           }
         }}
      ] ++
        Enum.flat_map(
          [{0, "toolu_rome", ~s({"city": "Rome"})}, {1, "toolu_paris", ~s({"city": "Par)}],
          fn {index, id, json} ->
            [
              {"content_block_start",
               %{
                 "type" => "content_block_start",
                 "index" => index,
                 "content_block" => %{
                   "type" => "tool_use",
                   "id" => id,
                   "name" => "get_temperature",
                   "input" => %{}
                 }
               }},
              {"content_block_delta",
               %{
                 "type" => "content_block_delta",
                 "index" => index,
                 "delta" => %{"type" => "input_json_delta", "partial_json" => json}
               }},
              {"content_block_stop", %{"type" => "content_block_stop", "index" => index}}
            ]
          end
        ) ++
        [
          {"message_delta",
           %{
             "type" => "message_delta",
             "delta" => %{"stop_reason" => "tool_use"},
             "usage" => %{"output_tokens" => 5}
           }},
          {"message_stop", %{"type" => "message_stop"}}
        ]

    Enum.map_join(events, fn {name, data} ->
      "event: #{name}\ndata: #{Jason.encode!(data)}\n\n"
    end)
  end

  test "a halt before an invalid call still leaves it answered, so a resume never runs it" do
    {:ok, replies} = Agent.start_link(fn -> [:parallel, :done] end)
    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:sent, Jason.decode!(raw_body)})

      case Agent.get_and_update(replies, fn [head | tail] -> {head, tail} end) do
        :parallel -> Plug.Conn.send_resp(conn, 200, rome_and_unclosed_paris())
        :done -> MessageStream.respond(conn, message([text("18 in Rome.")], "end_turn"))
      end
    end)

    params = %{@params | tools: Thermometer}

    assert {:ok, halted} =
             ToolRunner.run(client(), params,
               before_call: fn _call -> {:halt, :awaiting_approval} end
             )

    assert halted.stop == :awaiting_approval
    assert [%{tool_use_id: "toolu_paris", is_error: true}] = halted.tool_results

    assert {:ok, %Turn{stop: :completed}} =
             ToolRunner.run(client(), %{params | messages: halted.messages},
               tool_results: halted.tool_results
             )

    assert_received {:called, "Rome"}
    refute_received {:called, _city}
  end

  defmodule Accounts do
    use Claudex.Tool

    @doc "Fetches an account by name."
    @tool true
    @spec fetch(String.t()) :: map()
    def fetch(name), do: %Claudex.TestSupport.Account{name: name, password_hash: "hash"}
  end

  test "a tool returning a struct sends only the fields its Jason encoder exposes" do
    respond_with([
      message([tool_use("fetch", %{"name" => "ann"})], "tool_use"),
      message([text("done")], "end_turn")
    ])

    assert [first, _second] =
             client() |> ToolRunner.stream!(%{@params | tools: Accounts}) |> Enum.to_list()

    assert [%{content: ~s({"name":"ann"}), is_error: false}] = first.tool_results
  end

  test "a tool raising Tool.Error becomes an error result Claude can read" do
    respond_with([
      message([tool_use("halve", %{"n" => -4})], "tool_use"),
      message([text("I can't halve a negative number.")], "end_turn")
    ])

    assert [first, _second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert [%{content: "negative numbers are not allowed", is_error: true}] = first.tool_results
  end

  test "an unexpected exception becomes an error result naming its type" do
    respond_with([
      message([tool_use("explode", %{})], "tool_use"),
      message([text("That tool is broken.")], "end_turn")
    ])

    assert [first, _second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert [%{content: content, is_error: true}] = first.tool_results
    assert content =~ "the tool failed:"
    assert content =~ "KeyError"
    assert content =~ "key :missing not found"
  end

  defmodule Verbose do
    use Claudex.Tool

    @doc "Fails with a very long message."
    @tool true
    @spec crash() :: integer()
    def crash, do: raise(String.duplicate("x", 10_000))

    @doc "Refuses with a very long message."
    @tool true
    @spec refuse() :: integer()
    def refuse, do: raise(Claudex.Tool.Error, String.duplicate("x", 10_000))
  end

  test "an unexpected failure reaches Claude cut to 4096 characters, but not in the log" do
    respond_with([
      message([tool_use("crash", %{})], "tool_use"),
      message([text("That tool is broken.")], "end_turn")
    ])

    log =
      capture_log(fn ->
        assert [first, _second] =
                 client() |> ToolRunner.stream!(%{@params | tools: Verbose}) |> Enum.to_list()

        assert [%{content: content, is_error: true}] = first.tool_results
        assert content =~ "the tool failed: RuntimeError"
        assert String.length(content) == 4096
      end)

    assert log =~ String.duplicate("x", 5_000)
  end

  test "a refusal reaches Claude whole, however long" do
    respond_with([
      message([tool_use("refuse", %{})], "tool_use"),
      message([text("Refused.")], "end_turn")
    ])

    assert [first, _second] =
             client() |> ToolRunner.stream!(%{@params | tools: Verbose}) |> Enum.to_list()

    assert [%{content: content, is_error: true}] = first.tool_results
    assert String.length(content) == 10_000
  end

  test "a tool_use naming an unknown tool becomes an error result, not a crash" do
    respond_with([
      message([tool_use("nope", %{})], "tool_use"),
      message([text("No such tool.")], "end_turn")
    ])

    assert [first, _second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert [%{content: "no tool named nope", is_error: true}] = first.tool_results
  end

  test "a tool returning something other than a binary is JSON-encoded" do
    respond_with([
      message([tool_use("lookup", %{"key" => "a"})], "tool_use"),
      message([text("done")], "end_turn")
    ])

    assert [first, _second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert [%{content: ~s({"a":"value"})}] = first.tool_results
  end

  test "every result for one reply goes back in a single message" do
    respond_with([
      message(
        [
          tool_use("add", %{"a" => 1, "b" => 2}, "toolu_1"),
          tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
        ],
        "tool_use"
      ),
      message([text("3 and 7")], "end_turn")
    ])

    assert {:ok, %Turn{} = turn} = ToolRunner.run(client(), @params)

    assert [_user, _assistant, %{role: "user", content: results}, _final] = turn.messages

    assert [%{tool_use_id: "toolu_1", content: "3"}, %{tool_use_id: "toolu_2", content: "7"}] =
             results
  end

  test "a refusal ends the conversation without running its tool calls" do
    respond_with([message([tool_use("add", %{"a" => 1, "b" => 2})], "refusal")])

    assert [turn] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert turn.stop == :refusal
    assert turn.message.stop_reason == "refusal"
    assert turn.tool_results == []
    assert turn.messages == @params.messages
  end

  test "a stop reason this version doesn't know is reported as such, calls or not" do
    respond_with([message([text("Something new.")], "a_future_reason")])

    assert [turn] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert turn.stop == :unknown
    assert length(turn.messages) == 2
  end

  test "a stop reason this version doesn't know ends the conversation without running its calls" do
    respond_with([
      message([tool_use("add", %{"a" => 1, "b" => 2})], "a_future_reason"),
      message([text("3")], "end_turn")
    ])

    assert [turn] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert turn.stop == :unknown
    assert turn.message.stop_reason == "a_future_reason"
    assert turn.tool_results == []
    assert turn.messages == @params.messages

    assert_received {:sent, _first}
    refute_received {:sent, _second}
  end

  test "max_turns stops a conversation that keeps asking for tools" do
    respond_with(List.duplicate(message([tool_use("add", %{"a" => 1, "b" => 1})], "tool_use"), 3))

    turns = client() |> ToolRunner.stream!(@params, max_turns: 3) |> Enum.to_list()

    assert length(turns) == 3
    assert Enum.all?(turns, &Turn.tool_use?/1)

    # The last turn says why it stopped, so "ran out of turns" is not mistaken
    # for "Claude finished", and its tool results are in the history to resume from.
    assert [%Turn{stop: nil}, %Turn{stop: nil}, %Turn{stop: :max_turns} = last] = turns
    assert last.tool_results != []
  end

  test "run/3 returns the error when a request fails" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "type" => "error",
        "error" => %{"type" => "invalid_request_error", "message" => "bad params"}
      })
    end)

    assert {:error, %Error{type: :bad_request, message: "bad params"}} =
             ToolRunner.run(client(), @params)
  end

  test "run/3 refuses messages under a string key instead of running without them" do
    params = @params |> Map.delete(:messages) |> Map.put("messages", @params.messages)

    assert {:error, %Error{type: :bad_request, message: message}} =
             ToolRunner.run(client(), params)

    assert message =~ ~s("messages")
  end

  test "run/3 reports a stream that ends without starting a message" do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, conn} =
        conn
        |> Plug.Conn.send_chunked(200)
        |> Plug.Conn.chunk(~s(event: message_stop\ndata: {"type":"message_stop"}\n\n))

      conn
    end)

    assert {:error, %Error{type: :stream}} = ToolRunner.run(client(), @params)
  end

  test "a tool returning something JSON can't encode is described, not fatal" do
    respond_with([
      message([tool_use("unencodable", %{})], "tool_use"),
      message([text("noted")], "end_turn")
    ])

    # PLAN.md's own example of data a tool may legitimately return.
    assert [first, _second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert [%{content: content, is_error: false}] = first.tool_results
    assert content =~ ":not_found"
  end

  describe ":before_call" do
    test "a denial skips the tool and sends the reason back as an error result" do
      test_pid = self()

      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("I could not add those.")], "end_turn")
      ])

      deny = fn %ContentBlock.ToolUse{} = call ->
        send(test_pid, {:asked, call.name, call.input})
        {:deny, "The user declined this tool call."}
      end

      assert [first, last] =
               client() |> ToolRunner.stream!(@params, before_call: deny) |> Enum.to_list()

      assert_received {:asked, "add", %{"a" => 12, "b" => 30}}

      assert [%{content: "The user declined this tool call.", is_error: true}] =
               first.tool_results

      assert last.stop == :completed
    end

    test "a halt ends the run, naming the turn's stop" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("unreachable")], "end_turn")
      ])

      halt = fn _call -> {:halt, :awaiting_approval} end

      assert {:ok, turn} = ToolRunner.run(client(), @params, before_call: halt)

      assert turn.stop == :awaiting_approval
      assert [%ContentBlock.ToolUse{name: "add"}] = turn.tool_uses
      assert turn.tool_results == []
      assert List.last(turn.messages).role == "assistant"
    end

    test "a halt keeps the results of the calls that ran before it" do
      respond_with([
        message(
          [tool_use("add", %{"a" => 1, "b" => 2}), tool_use("add", %{"a" => 3, "b" => 4})],
          "tool_use"
        ),
        message([text("unreachable")], "end_turn")
      ])

      {:ok, agent} = Agent.start_link(fn -> :first end)

      halt_second = fn _call ->
        Agent.get_and_update(agent, fn
          :first -> {:ok, :halt}
          :halt -> {{:halt, :awaiting_approval}, :halt}
        end)
      end

      assert {:ok, turn} = ToolRunner.run(client(), @params, before_call: halt_second)

      assert turn.stop == :awaiting_approval
      assert [%{content: "3"}] = turn.tool_results
      assert length(turn.tool_uses) == 2
    end

    test "a halted run resumes from the history and results it left behind" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42.")], "end_turn")
      ])

      halt = fn _call -> {:halt, :awaiting_approval} end

      assert {:ok, halted} = ToolRunner.run(client(), @params, before_call: halt)
      assert halted.stop == :awaiting_approval

      params = Map.put(@params, :messages, halted.messages)

      assert {:ok, resumed} = ToolRunner.run(client(), params, tool_results: halted.tool_results)

      assert resumed.stop == :completed
      assert Message.text(resumed.message) == "42."

      assert %{role: "user", content: [%{type: "tool_result", content: "42"}]} =
               Enum.at(resumed.messages, 2)
    end

    test "a halted run resumes from a history and results that went through storage" do
      respond_with([
        message(
          [
            tool_use("add", %{"a" => 1, "b" => 2}),
            tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
          ],
          "tool_use"
        ),
        message([text("3 and 7.")], "end_turn")
      ])

      assert {:ok, halted} =
               ToolRunner.run(client(), @params, before_call: halt_after(1))

      [stored_messages, stored_results] =
        [halted.messages, halted.tool_results] |> Jason.encode!() |> Jason.decode!()

      params = %{@params | tools: Ledger, messages: stored_messages}

      assert {:ok, resumed} = ToolRunner.run(client(), params, tool_results: stored_results)

      assert resumed.stop == :completed

      assert [
               %{"tool_use_id" => "toolu_1", "content" => "3"},
               %{tool_use_id: "toolu_2", content: "7"}
             ] =
               Enum.at(resumed.messages, 2).content

      assert_received {:ran, 3, 4}
      refute_received {:ran, 1, 2}
    end

    test "a resume runs only the calls that never ran, and asks only about those" do
      test_pid = self()

      respond_with([
        message(
          [
            tool_use("add", %{"a" => 1, "b" => 2}),
            tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
          ],
          "tool_use"
        ),
        message([text("3 and 7.")], "end_turn")
      ])

      params = %{@params | tools: Ledger}

      assert {:ok, halted} = ToolRunner.run(client(), params, before_call: halt_after(1))
      assert_received {:ran, 1, 2}

      ask = fn %ContentBlock.ToolUse{} = call ->
        send(test_pid, {:asked, call.id})
        :ok
      end

      assert {:ok, resumed} =
               ToolRunner.run(client(), %{params | messages: halted.messages},
                 tool_results: halted.tool_results,
                 before_call: ask
               )

      assert resumed.stop == :completed
      assert_received {:ran, 3, 4}
      refute_received {:ran, 1, 2}
      assert_received {:asked, "toolu_2"}
      refute_received {:asked, "toolu_1"}
    end

    test "a resume that halts again carries every result so far into the next one" do
      respond_with([
        message(
          [
            tool_use("add", %{"a" => 1, "b" => 2}),
            tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2"),
            tool_use("add", %{"a" => 5, "b" => 6}, "toolu_3")
          ],
          "tool_use"
        ),
        message([text("done")], "end_turn")
      ])

      params = %{@params | tools: Ledger}

      assert {:ok, first} = ToolRunner.run(client(), params, before_call: halt_after(1))

      assert {:ok, second} =
               ToolRunner.run(client(), %{params | messages: first.messages},
                 tool_results: first.tool_results,
                 before_call: halt_after(1)
               )

      assert second.stop == :awaiting_approval
      assert [%{tool_use_id: "toolu_1"}, %{tool_use_id: "toolu_2"}] = second.tool_results

      assert {:ok, third} =
               ToolRunner.run(client(), %{params | messages: second.messages},
                 tool_results: second.tool_results
               )

      assert third.stop == :completed

      for call <- [{1, 2}, {3, 4}, {5, 6}] do
        assert_received {:ran, _a, _b} = ran
        assert ran == Tuple.insert_at(call, 0, :ran)
      end

      refute_received {:ran, _a, _b}
    end

    test "a resumed turn reports zero usage, since it made no request" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42.")], "end_turn")
      ])

      halt = fn _call -> {:halt, :awaiting_approval} end
      assert {:ok, halted} = ToolRunner.run(client(), @params, before_call: halt)

      turns =
        client()
        |> ToolRunner.stream!(%{@params | messages: halted.messages},
          tool_results: halted.tool_results
        )
        |> Enum.to_list()

      assert [%Turn{message: %Message{usage: resumed_usage}}, %Turn{}] = turns
      assert resumed_usage.input_tokens == 0 and resumed_usage.output_tokens == 0
      refute Claudex.Usage.cached?(resumed_usage)

      total =
        Enum.reduce(
          turns,
          0,
          &(&2 + &1.message.usage.input_tokens + &1.message.usage.output_tokens)
        )

      assert total == 15
    end

    test "a run given :tool_results yields the resumed turn first, at index 1" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42.")], "end_turn")
      ])

      halt = fn _call -> {:halt, :awaiting_approval} end
      assert {:ok, halted} = ToolRunner.run(client(), @params, before_call: halt)

      turns =
        client()
        |> ToolRunner.stream!(%{@params | messages: halted.messages},
          tool_results: halted.tool_results
        )
        |> Enum.to_list()

      assert [%Turn{index: 1, message: %Message{id: nil}}, %Turn{index: 2, message: next}] = turns
      assert is_binary(next.id)
    end

    test "without :tool_results, a history ending in calls goes to the API as it is, running nothing" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("unreachable")], "end_turn")
      ])

      halt = fn _call -> {:halt, :awaiting_approval} end

      assert {:ok, halted} =
               ToolRunner.run(client(), %{@params | tools: Ledger}, before_call: halt)

      assert_received {:sent, _first}

      ToolRunner.run(client(), %{@params | tools: Ledger, messages: halted.messages})

      assert_received {:sent, %{"messages" => [_question, %{"role" => "assistant"}]}}
      refute_received {:ran, _a, _b}
    end

    test ":tool_results needs a history that ends in tool calls" do
      assert_raise ArgumentError, ~r/:tool_results/, fn ->
        ToolRunner.run(client(), @params, tool_results: [])
      end
    end

    test ":tool_results refuses a result for a call the reply did not make" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("unreachable")], "end_turn")
      ])

      halt = fn _call -> {:halt, :awaiting_approval} end
      assert {:ok, halted} = ToolRunner.run(client(), @params, before_call: halt)

      assert_raise ArgumentError, ~r/toolu_other/, fn ->
        ToolRunner.run(client(), %{@params | messages: halted.messages},
          tool_results: [Claudex.Tool.result("toolu_other", "1")]
        )
      end
    end

    test "a halt must name a stop of its own" do
      for stop <- [nil, :completed, :truncated, :refusal, :unknown, :max_turns, :cancelled] do
        respond_with([message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use")])

        assert_raise ArgumentError, ~r/:halt/, fn ->
          ToolRunner.run(client(), @params, before_call: fn _call -> {:halt, stop} end)
        end
      end
    end

    test "returning :ok runs the tool as usual" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42.")], "end_turn")
      ])

      allow = fn %ContentBlock.ToolUse{} -> :ok end

      assert [first, _last] =
               client() |> ToolRunner.stream!(@params, before_call: allow) |> Enum.to_list()

      assert [%{content: "42", is_error: false}] = first.tool_results
    end

    test "each call is offered separately" do
      test_pid = self()

      respond_with([
        message(
          [
            tool_use("add", %{"a" => 1, "b" => 2}, "toolu_1"),
            tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
          ],
          "tool_use"
        ),
        message([text("done")], "end_turn")
      ])

      gate = fn %ContentBlock.ToolUse{id: id} ->
        send(test_pid, {:asked, id})
        if id == "toolu_1", do: :ok, else: {:deny, "only the first"}
      end

      assert [first, _last] =
               client() |> ToolRunner.stream!(@params, before_call: gate) |> Enum.to_list()

      assert_received {:asked, "toolu_1"}
      assert_received {:asked, "toolu_2"}

      assert [%{content: "3", is_error: false}, %{content: "only the first", is_error: true}] =
               first.tool_results
    end

    test "an unexpected return value is a programmer error" do
      respond_with([message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use")])

      assert_raise ArgumentError,
                   ~r/:before_call must return :ok, \{:deny, reason\} or \{:halt, stop\}/,
                   fn ->
                     client()
                     |> ToolRunner.stream!(@params, before_call: fn _call -> :maybe end)
                     |> Enum.to_list()
                   end
    end
  end

  describe ":on_event" do
    test "every turn reports its events to the callback, in the process driving the loop" do
      test_pid = self()

      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42.")], "end_turn")
      ])

      watch = fn event -> send(test_pid, {:event, self(), event}) end

      assert {:ok, %Turn{stop: :completed}} = ToolRunner.run(client(), @params, on_event: watch)

      # The arguments of the first turn's tool call, and the text of the second:
      # both turns stream, not just the last one.
      assert_received {:event, ^test_pid, %Event.ContentBlockDelta{delta: {:input_json, _}}}
      assert_received {:event, ^test_pid, %Event.ContentBlockDelta{delta: {:text, "42."}}}
      assert_received {:event, ^test_pid, %Event.MessageStop{}}
    end

    test "the deltas spell out the reply the turn carries" do
      respond_with([message([text("12 plus 30 is 42.")], "end_turn")])

      {:ok, chunks} = Agent.start_link(fn -> [] end)

      watch = fn
        %Event.ContentBlockDelta{delta: {:text, chunk}} ->
          Agent.update(chunks, &[chunk | &1])

        _event ->
          :ok
      end

      assert {:ok, turn} = ToolRunner.run(client(), @params, on_event: watch)

      assert chunks |> Agent.get(&Enum.reverse/1) |> Enum.join() == Message.text(turn.message)
    end
  end

  describe "a paused turn" do
    test "resumes on the history as it stands, adding nothing to it" do
      respond_with([
        message([server_tool_use("web_search", %{"query" => "kyiv weather"})], "pause_turn"),
        message([text("It is 18°C in Kyiv.")], "end_turn")
      ])

      assert [first, second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

      assert first.stop == nil
      assert first.message.stop_reason == "pause_turn"
      assert first.tool_results == []
      assert second.stop == :completed

      assert_received {:sent, _first}
      assert_received {:sent, %{"messages" => messages}}

      # The paused reply goes back as it came, with no message of ours between
      # it and the request that resumes it.
      assert [%{"role" => "user"}, %{"role" => "assistant"}] = messages
    end

    test "still stops at the turn limit if the pauses keep coming" do
      paused = message([server_tool_use("web_search", %{"query" => "kyiv"})], "pause_turn")

      respond_with(List.duplicate(paused, 2))

      turns = client() |> ToolRunner.stream!(@params, max_turns: 2) |> Enum.to_list()

      assert [%Turn{stop: nil}, %Turn{stop: :max_turns}] = turns
    end
  end

  test "a turn paused after compaction resumes on its summary, adding nothing" do
    {:ok, replies} =
      Agent.start_link(fn ->
        [
          &Plug.Conn.send_resp(&1, 200, Fixtures.sse!("compaction_stream")),
          &MessageStream.respond(&1, message([text("Bay 35.")], "end_turn"))
        ]
      end)

    test_pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:sent, Jason.decode!(raw_body)})
      Agent.get_and_update(replies, fn [reply | rest] -> {reply, rest} end).(conn)
    end)

    assert [first, second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert first.stop == nil
    assert first.message.stop_reason == "compaction"
    assert second.stop == :completed

    assert_received {:sent, _first}
    assert_received {:sent, %{"messages" => [%{"role" => "user"}, resumed]}}

    assert %{
             "role" => "assistant",
             "content" => [%{"type" => "compaction", "content" => summary}]
           } =
             resumed

    assert is_binary(summary) and summary != ""
  end

  test "a compaction request can't run as a tool conversation" do
    respond_with([])

    assert_raise ArgumentError, ~r/`:compaction` can't be set on a tool runner/, fn ->
      ToolRunner.stream!(client(), Map.put(@params, :compaction, %{type: "summarize"}))
    end

    refute_received {:sent, _request}
  end

  test "a paused turn resumes carrying the server tool's arguments" do
    # The search the API is part-way through is what makes the paused reply
    # resumable; a history that replays it with an empty input starts it again.
    search = %{
      "type" => "server_tool_use",
      "id" => "srvtoolu_1",
      "name" => "web_search",
      "input" => %{"query" => "kyiv population"}
    }

    respond_with([
      message([search], "pause_turn"),
      message([text("Around 3 million.")], "end_turn")
    ])

    assert [_first, second] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

    assert second.stop == :completed

    assert_received {:sent, _first}
    assert_received {:sent, %{"messages" => [_user, %{"content" => [replayed]}]}}

    assert replayed["input"] == %{"query" => "kyiv population"}
  end

  test "runs a tool call that arrives whole in message_start" do
    {:ok, replies} =
      Agent.start_link(fn ->
        [
          &Plug.Conn.send_resp(&1, 200, Fixtures.sse!("programmatic_tool_call_stream")),
          &MessageStream.respond(&1, message([text("The total is 425.")], "end_turn"))
        ]
      end)

    Req.Test.stub(__MODULE__, fn conn ->
      Agent.get_and_update(replies, fn [reply | rest] -> {reply, rest} end).(conn)
    end)

    params = %{@params | tools: Revenue}

    assert [first, second] = client() |> ToolRunner.stream!(params) |> Enum.to_list()

    assert [%ContentBlock.ToolUse{name: "revenue"}] = first.tool_uses
    assert [%{content: "250", is_error: false}] = first.tool_results
    assert second.stop == :completed
  end

  test "the next request runs in the container the reply named" do
    respond_with([
      Map.put(message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"), "container", %{
        "id" => "container_1",
        "expires_at" => "2026-10-10T12:00:00Z"
      }),
      message([text("3")], "end_turn")
    ])

    assert {:ok, %Turn{stop: :completed}} = ToolRunner.run(client(), @params)

    assert_received {:sent, first}
    refute Map.has_key?(first, "container")
    assert_received {:sent, %{"container" => "container_1"}}
  end

  test "a run halted before any reply names a container carries its skill structs as maps" do
    respond_with([message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use")])

    params = Map.put(@params, :container, %{skills: [%Skill{id: "skill_1", source: "custom"}]})
    halt = fn _call -> {:halt, :awaiting_approval} end

    assert {:ok, %Turn{stop: :awaiting_approval} = halted} =
             ToolRunner.run(client(), params, before_call: halt)

    skills = [%{type: "custom", skill_id: "skill_1"}]
    assert halted.container == %{skills: skills}
  end

  test "a container given with skills and no id gains the reply's id and keeps its skills" do
    skills = [%{type: "anthropic", skill_id: "xlsx", version: "latest"}]

    respond_with([
      Map.put(message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"), "container", %{
        "id" => "container_1"
      }),
      message([text("3")], "end_turn")
    ])

    params = Map.put(@params, :container, %{skills: skills})

    assert {:ok, _turn} = ToolRunner.run(client(), params)

    assert_received {:sent, %{"container" => %{"skills" => [_skill]} = first}}
    refute Map.has_key?(first, "id")
    assert_received {:sent, %{"container" => %{"id" => "container_1", "skills" => [_skill]}}}
  end

  test "every later turn runs the skill versions the first reply resolved" do
    resolved = %{"type" => "anthropic", "skill_id" => "xlsx", "version" => "20261105"}

    container = %{
      "id" => "container_1",
      "expires_at" => "2026-11-06T13:40:47.667841Z",
      "skills" => [resolved]
    }

    respond_with([
      Map.put(
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        "container",
        container
      ),
      Map.put(
        message([tool_use("add", %{"a" => 3, "b" => 4})], "tool_use"),
        "container",
        container
      ),
      message([text("10")], "end_turn")
    ])

    skills = [%{type: "anthropic", skill_id: "xlsx", version: "latest"}]
    params = Map.put(@params, :container, %{skills: skills})

    assert {:ok, %Turn{stop: :completed}} = ToolRunner.run(client(), params)

    assert_received {:sent, %{"container" => %{"skills" => [%{"version" => "latest"}]}}}

    # `latest` resolves again on every request, so sending it again would mount
    # a version published mid-run in the same container.
    pinned = %{"id" => "container_1", "skills" => [resolved]}
    assert_received {:sent, %{"container" => ^pinned}}
    assert_received {:sent, %{"container" => ^pinned}}
  end

  test "a container given with an id is pinned to the reply's skill versions too" do
    resolved = %{"type" => "custom", "skill_id" => "skill_1", "version" => "skver_1"}

    respond_with([
      Map.put(message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"), "container", %{
        "id" => "container_1",
        "skills" => [resolved]
      }),
      message([text("3")], "end_turn")
    ])

    skills = [%{type: "custom", skill_id: "skill_1", version: "latest"}]
    params = Map.put(@params, :container, %{id: "container_1", skills: skills})

    assert {:ok, _turn} = ToolRunner.run(client(), params)

    assert_received {:sent, _first}
    assert_received {:sent, %{"container" => %{"id" => "container_1", "skills" => [^resolved]}}}
  end

  test "a halted turn carries the container its run is in, which resumes it there" do
    resolved = %{"type" => "anthropic", "skill_id" => "xlsx", "version" => "20261105"}
    pinned = %{"id" => "container_1", "skills" => [resolved]}

    # The halted reply only calls a client tool, and such a reply names no
    # container, although the run is still in one.
    respond_with([
      Map.put(
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        "container",
        Map.put(pinned, "expires_at", "2026-11-06T13:40:47.667841Z")
      ),
      message([tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")], "tool_use")
    ])

    skills = [%{type: "anthropic", skill_id: "xlsx", version: "latest"}]
    params = Map.put(@params, :container, %{skills: skills})

    assert {:ok, %Turn{stop: :awaiting_approval} = halted} =
             ToolRunner.run(client(), params, before_call: halt_after(1))

    assert halted.message.container == nil
    assert halted.container == pinned

    respond_with([message([text("10")], "end_turn")])

    assert {:ok, %Turn{stop: :completed}} =
             ToolRunner.run(
               client(),
               %{params | messages: halted.messages, container: halted.container},
               tool_results: halted.tool_results
             )

    assert_received {:sent, _first}
    assert_received {:sent, _second}
    assert_received {:sent, %{"container" => ^pinned}}
  end

  test "a toolset call goes back with its toolset_name, and so does its result" do
    respond_with([Fixtures.json!("toolset_tool_use"), message([text("Done.")], "end_turn")])

    assert {:ok, _turn} = ToolRunner.run(client(), @params)

    assert_received {:sent, _first}

    assert_received {:sent,
                     %{"messages" => [_user, %{"content" => [call]}, %{"content" => [result]}]}}

    assert %{"toolset_name" => "computer", "caller" => %{"type" => "direct"}} = call
    assert %{"tool_use_id" => id, "toolset_name" => "computer"} = result
    assert id == call["id"]
  end

  describe "a reply that ran out of room" do
    test "stops the loop rather than reading as finished" do
      respond_with([message([text("The answer is")], "max_tokens")])

      assert [turn] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

      assert turn.stop == :truncated
      assert turn.message.stop_reason == "max_tokens"
    end

    test "the model's own context window counts too" do
      respond_with([message([text("...")], "model_context_window_exceeded")])

      assert [%Turn{stop: :truncated}] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()
    end

    test "leaves the tool calls it was part-way through asking for unrun" do
      respond_with([message([tool_use("add", %{"a" => 12, "b" => 30})], "max_tokens")])

      assert [turn] = client() |> ToolRunner.stream!(@params) |> Enum.to_list()

      assert turn.stop == :truncated
      assert turn.tool_results == []

      # One request went out: the loop never sent results for a half-asked call.
      assert_received {:sent, _first}
      refute_received {:sent, _second}
    end

    test "a stream that ends part-way, with no cancel, counts too" do
      client =
        Client.new(
          api_key: "sk-ant-test",
          max_retries: 0,
          req_options: [adapter: ToolThenCloseTransport]
        )

      assert [turn] = client |> ToolRunner.stream!(%{@params | tools: Tattler}) |> Enum.to_list()

      assert turn.stop == :truncated
      assert turn.message.stop_reason == nil
      refute_received {:tool_ran, _a, _b}
    end

    test "leaves its calls unrun when its stored history is passed back" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "max_tokens"),
        message([text("42.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :truncated} = truncated} = ToolRunner.run(client(), @params)
      assert_received {:sent, _first}

      stored = truncated.messages |> Jason.encode!() |> Jason.decode!()

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), Map.put(@params, :messages, stored))

      refute_received {:sent,
                       %{"messages" => [_, _, %{"content" => [%{"type" => "tool_result"}]}]}}
    end
  end

  test "a cancel ref stops stream!/3, and the turn it interrupts is cancelled" do
    client =
      Client.new(
        api_key: "sk-ant-test",
        max_retries: 0,
        req_options: [adapter: ToolThenStallTransport]
      )

    cancel_ref = make_ref()
    parent = self()

    pid =
      spawn_link(fn ->
        # The forwarder does this for stream_to/3; a bare stream!/3 in a task
        # of your own carries whatever its caller set up.
        Process.put(:"$callers", [parent])

        turns =
          client
          |> ToolRunner.stream!(%{@params | tools: Tattler},
            cancel_ref: cancel_ref,
            on_event: &signal_block_stop(parent, &1)
          )
          |> Enum.to_list()

        send(parent, {:turns, turns})
      end)

    # Cancel once the tool_use block is whole, so the reply really does carry
    # a call the loop could have dispatched.
    assert_receive :block_stopped, 2_000
    send(pid, {:claudex_cancel, cancel_ref})

    assert_receive {:turns, [%Turn{stop: :cancelled} = turn]}, 2_000

    assert [%ContentBlock.ToolUse{name: "add"}] = turn.tool_uses
    assert turn.tool_results == []
    refute_received {:tool_ran, _a, _b}
  end

  describe "a cancel while a tool runs" do
    setup do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      %{cancel_ref: make_ref()}
    end

    defp cancel_during_tool(cancel_ref, run) do
      parent = self()

      spawn_link(fn ->
        Process.put(:"$callers", [parent])
        result = run.()
        {:messages, left} = Process.info(self(), :messages)
        send(parent, {:finished, result, left})
      end)

      assert_receive {:tool_started, runner}, 2_000
      send(runner, {:claudex_cancel, cancel_ref})
      send(runner, :finish)

      assert_receive {:finished, result, left}, 2_000
      {result, left}
    end

    test "run/3 returns the turn whose tools ran, cancelled", %{cancel_ref: cancel_ref} do
      {result, left} =
        cancel_during_tool(cancel_ref, fn ->
          ToolRunner.run(client(), %{@params | tools: Gate}, cancel_ref: cancel_ref)
        end)

      assert {:ok, %Turn{index: 1, stop: :cancelled} = turn} = result
      assert [%{tool_use_id: "toolu_1", content: "3"}] = turn.tool_results
      assert %{role: "user", content: [%{type: "tool_result"}]} = List.last(turn.messages)

      assert left == []
      assert_received {:sent, _first}
      refute_received {:sent, _second}
    end

    test "stream!/3 ends on the turn whose tools ran, cancelled", %{cancel_ref: cancel_ref} do
      {turns, left} =
        cancel_during_tool(cancel_ref, fn ->
          client()
          |> ToolRunner.stream!(%{@params | tools: Gate}, cancel_ref: cancel_ref)
          |> Enum.to_list()
        end)

      assert [%Turn{index: 1, stop: :cancelled}] = turns
      assert left == []
      refute_received {:sent, %{"messages" => [_, _, _]}}
    end

    test "stream_to/3 sends the turn the cancel ended, with its results, then :cancelled" do
      {:ok, %Handle{ref: ref} = handle} = ToolRunner.stream_to(client(), %{@params | tools: Gate})

      assert_receive {:tool_started, runner}, 2_000
      Claudex.Stream.cancel(handle)
      send(runner, :finish)

      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1, stop: :cancelled} = turn}}, 2_000
      assert [%{content: "3"}] = turn.tool_results
      assert_receive {:claudex, ^ref, :cancelled}, 2_000
      refute_received {:sent, %{"messages" => [_, _, _]}}
    end
  end

  describe "a cancel before or between a reply's calls" do
    setup do
      respond_with([
        message(
          [
            tool_use("add", %{"a" => 1, "b" => 2}, "toolu_1"),
            tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
          ],
          "tool_use"
        ),
        message([text("done")], "end_turn")
      ])

      %{cancel_ref: make_ref(), params: %{@params | tools: Ledger}}
    end

    test "one that lands as the reply finishes runs none of its calls",
         %{cancel_ref: cancel_ref, params: params} do
      count_requests()

      cancel = fn
        %Event.MessageDelta{} -> send(self(), {:claudex_cancel, cancel_ref})
        _event -> :ok
      end

      {result, left} =
        in_own_process(fn ->
          ToolRunner.run(client(), params, cancel_ref: cancel_ref, on_event: cancel)
        end)

      assert {:ok, %Turn{index: 1, stop: :cancelled, tool_results: []} = turn} = result
      assert %{role: "assistant"} = List.last(turn.messages)
      assert left == []
      assert requests_started() == 1
    end

    test "one that lands between two calls runs the first and stops before the second",
         %{cancel_ref: cancel_ref, params: params} do
      cancel_on([:claudex, :tool, :stop], 1, cancel_ref)
      count_requests()

      {result, left} =
        in_own_process(fn -> ToolRunner.run(client(), params, cancel_ref: cancel_ref) end)

      assert {:ok, %Turn{index: 1, stop: :cancelled} = turn} = result
      assert [%{tool_use_id: "toolu_1", content: "3"}] = turn.tool_results
      assert %{role: "assistant"} = List.last(turn.messages)
      assert left == [{:ran, 1, 2}]
      assert requests_started() == 1
    end

    test "a turn it stopped resumes with its tool_results, running only the call left",
         %{cancel_ref: cancel_ref, params: params} do
      cancel_on([:claudex, :tool, :stop], 1, cancel_ref)

      {{:ok, stopped}, _left} =
        in_own_process(fn -> ToolRunner.run(client(), params, cancel_ref: cancel_ref) end)

      {result, left} =
        in_own_process(fn ->
          ToolRunner.run(client(), %{params | messages: stopped.messages},
            tool_results: stopped.tool_results
          )
        end)

      assert {:ok, %Turn{stop: :completed}} = result
      assert left == [{:ran, 3, 4}]
    end

    test "one that lands while :before_call decides keeps that call from running",
         %{cancel_ref: cancel_ref, params: params} do
      gate = fn _call ->
        send(self(), {:claudex_cancel, cancel_ref})
        :ok
      end

      {result, left} =
        in_own_process(fn ->
          ToolRunner.run(client(), params, cancel_ref: cancel_ref, before_call: gate)
        end)

      assert {:ok, %Turn{stop: :cancelled, tool_results: []}} = result
      assert left == []
    end

    test "a resumed turn it stops keeps the answers it was given for later calls",
         %{cancel_ref: cancel_ref, params: params} do
      history =
        params.messages ++
          [
            %{
              role: "assistant",
              content: [
                tool_use("add", %{"a" => 1, "b" => 2}, "toolu_1"),
                tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
              ]
            }
          ]

      {result, left} =
        in_own_process(fn ->
          send(self(), {:claudex_cancel, cancel_ref})

          ToolRunner.run(client(), %{params | messages: history},
            cancel_ref: cancel_ref,
            tool_results: [Claudex.Tool.result("toolu_2", "7")]
          )
        end)

      assert {:ok, %Turn{stop: :cancelled} = turn} = result
      assert [%{tool_use_id: "toolu_2", content: "7"}] = turn.tool_results
      assert left == []
    end

    test "stream_to/3 sends the stopped turn, then :cancelled",
         %{cancel_ref: cancel_ref, params: params} do
      cancel_on([:claudex, :tool, :stop], 1, cancel_ref)

      {:ok, %Handle{ref: ^cancel_ref}} = ToolRunner.stream_to(client(), params, ref: cancel_ref)

      assert_receive {:claudex, ^cancel_ref, {:turn, %Turn{stop: :cancelled} = turn}}, 2_000
      assert [%{tool_use_id: "toolu_1"}] = turn.tool_results
      assert_receive {:claudex, ^cancel_ref, :cancelled}, 2_000
    end
  end

  describe "a cancel between turns" do
    setup do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([tool_use("add", %{"a" => 3, "b" => 4})], "tool_use"),
        message([text("done")], "end_turn")
      ])

      %{cancel_ref: make_ref()}
    end

    defp cancel_on(event, nth, ref) do
      id = {__MODULE__, make_ref()}
      config = %{owner: self(), ref: ref, nth: nth, count: :counters.new(1, [])}
      :ok = :telemetry.attach(id, event, &CancelOn.handle/4, config)
      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp in_own_process(run) do
      parent = self()

      spawn_link(fn ->
        Process.put(:"$callers", [parent])
        result = run.()
        {:messages, left} = Process.info(self(), :messages)
        send(parent, {:finished, result, left})
      end)

      assert_receive {:finished, result, left}, 2_000
      {result, left}
    end

    defp requests_sent do
      receive do
        {:sent, _body} -> 1 + requests_sent()
      after
        0 -> 0
      end
    end

    # Counts requests as they start, before anything reaches the server, so a
    # request cut off by the cancel still counts.
    defp count_requests do
      id = {__MODULE__, make_ref()}
      test = self()

      :telemetry.attach(
        id,
        [:claudex, :request, :start],
        fn _event, _measurements, _metadata, _config ->
          if test in Process.get(:"$callers", []), do: send(test, :request_started)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    defp requests_started do
      receive do
        :request_started -> 1 + requests_started()
      after
        0 -> 0
      end
    end

    test "run/3: a cancel after the turn is handed over ends on it, cancelled",
         %{cancel_ref: cancel_ref} do
      cancel_on([:claudex, :tool_runner, :turn], 1, cancel_ref)
      count_requests()

      {result, left} =
        in_own_process(fn -> ToolRunner.run(client(), @params, cancel_ref: cancel_ref) end)

      assert {:ok, %Turn{index: 1, stop: :cancelled} = turn} = result
      assert [%{content: "3"}] = turn.tool_results
      assert left == []
      assert requests_started() == 1
    end

    test "run/3: a cancel as the next request starts ends on the turn before, cancelled",
         %{cancel_ref: cancel_ref} do
      cancel_on([:claudex, :request, :start], 2, cancel_ref)

      {result, left} =
        in_own_process(fn -> ToolRunner.run(client(), @params, cancel_ref: cancel_ref) end)

      assert {:ok, %Turn{index: 1, stop: :cancelled} = turn} = result
      assert [%{content: "3"}] = turn.tool_results
      assert left == []
    end

    test "stream!/3: a cancel while the caller handles a turn ends the stream there",
         %{cancel_ref: cancel_ref} do
      count_requests()

      {turns, left} =
        in_own_process(fn ->
          client()
          |> ToolRunner.stream!(@params, cancel_ref: cancel_ref)
          |> Enum.map(fn turn ->
            send(self(), {:claudex_cancel, cancel_ref})
            {turn.index, turn.stop}
          end)
        end)

      assert turns == [{1, nil}]
      assert left == []
      assert requests_started() == 1
    end

    test "stream_to/3: a cancel as the next request starts reports :cancelled after the turn before" do
      ref = make_ref()
      cancel_on([:claudex, :request, :start], 2, ref)

      {:ok, %Handle{ref: ^ref}} = ToolRunner.stream_to(client(), @params, ref: ref)

      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1, stop: nil}}}, 2_000
      assert_receive {:claudex, ^ref, :cancelled}, 2_000
      refute_received {:claudex, ^ref, {:turn, _turn}}
      refute_received {:claudex, ^ref, :done}
    end

    test "a cancel in a later turn's tools ends on that turn", %{cancel_ref: cancel_ref} do
      {turns, left} =
        cancel_during_tool_in_turn(cancel_ref, 2, fn ->
          client()
          |> ToolRunner.stream!(%{@params | tools: Gate}, cancel_ref: cancel_ref)
          |> Enum.map(&{&1.index, &1.stop, Enum.map(&1.tool_results, fn r -> r.content end)})
        end)

      assert turns == [{1, nil, ["3"]}, {2, :cancelled, ["7"]}]
      assert left == []
      assert requests_sent() == 2
    end

    test "the call already running finishes, and the next one waits for a resume",
         %{cancel_ref: cancel_ref} do
      respond_with([
        message(
          [
            tool_use("add", %{"a" => 1, "b" => 2}),
            tool_use("add", %{"a" => 3, "b" => 4}, "toolu_2")
          ],
          "tool_use"
        ),
        message([text("done")], "end_turn")
      ])

      {result, left} =
        cancel_during_tool_in_turn(cancel_ref, 1, fn ->
          ToolRunner.run(client(), %{@params | tools: Gate}, cancel_ref: cancel_ref)
        end)

      assert {:ok, %Turn{index: 1, stop: :cancelled} = turn} = result
      assert Enum.map(turn.tool_results, & &1.content) == ["3"]
      assert %{role: "assistant"} = List.last(turn.messages)
      assert left == []
      assert requests_sent() == 1
    end

    test "a cancel on the last allowed turn ends it cancelled", %{cancel_ref: cancel_ref} do
      {result, left} =
        cancel_during_tool_in_turn(cancel_ref, 1, fn ->
          ToolRunner.run(client(), %{@params | tools: Gate},
            cancel_ref: cancel_ref,
            max_turns: 1
          )
        end)

      assert {:ok, %Turn{index: 1, stop: :cancelled}} = result
      assert left == []
    end

    test "the conversation's stop telemetry reports :cancelled", %{cancel_ref: cancel_ref} do
      id = {__MODULE__, make_ref()}
      parent = self()

      :telemetry.attach(
        id,
        [:claudex, :tool_runner, :stop],
        fn _event, _measurements, metadata, _config ->
          if parent in Process.get(:"$callers", []), do: send(parent, {:stopped, metadata.stop})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      cancel_on([:claudex, :tool_runner, :turn], 1, cancel_ref)

      in_own_process(fn -> ToolRunner.run(client(), @params, cancel_ref: cancel_ref) end)

      assert_received {:stopped, :cancelled}
    end

    # Lets every Gate call finish, sending a cancel to the runner just before
    # the `nth` one does.
    defp cancel_during_tool_in_turn(cancel_ref, nth, run) do
      parent = self()

      spawn_link(fn ->
        Process.put(:"$callers", [parent])
        result = run.()
        {:messages, left} = Process.info(self(), :messages)
        send(parent, {:finished, result, left})
      end)

      release_tools(cancel_ref, nth, 1)
    end

    defp release_tools(cancel_ref, nth, call) do
      receive do
        {:tool_started, runner} ->
          if call == nth, do: send(runner, {:claudex_cancel, cancel_ref})
          send(runner, :finish)
          release_tools(cancel_ref, nth, call + 1)

        {:finished, result, left} ->
          {result, left}
      after
        2_000 -> flunk("the conversation never finished")
      end
    end
  end

  test "a cancel mid-reply leaves nothing behind in the caller's mailbox" do
    client =
      Client.new(
        api_key: "sk-ant-test",
        max_retries: 0,
        req_options: [adapter: ToolThenStallTransport]
      )

    cancel_ref = make_ref()
    parent = self()

    pid =
      spawn_link(fn ->
        Process.put(:"$callers", [parent])

        result =
          ToolRunner.run(client, %{@params | tools: Tattler},
            cancel_ref: cancel_ref,
            on_event: &signal_block_stop(parent, &1)
          )

        {:messages, left} = Process.info(self(), :messages)
        send(parent, {:finished, result, left})
      end)

    assert_receive :block_stopped, 2_000
    send(pid, {:claudex_cancel, cancel_ref})

    assert_receive {:finished, {:ok, %Turn{stop: :cancelled}}, []}, 2_000
  end

  test "a cancel before the reply starts is an error that says so, and leaves nothing behind" do
    client =
      Client.new(api_key: "sk-ant-test", max_retries: 0, req_options: [adapter: SilentTransport])

    cancel_ref = make_ref()
    parent = self()

    pid =
      spawn_link(fn ->
        result = ToolRunner.run(client, @params, cancel_ref: cancel_ref)
        {:messages, left} = Process.info(self(), :messages)
        send(parent, {:finished, result, left})
      end)

    send(pid, {:claudex_cancel, cancel_ref})

    assert_receive {:finished, {:error, %Error{type: :stream, message: message}}, []}, 2_000
    assert message =~ "cancelled"
  end

  test "a cancel before the reply starts reports the conversation's stop as :cancelled" do
    id = {__MODULE__, make_ref()}
    parent = self()

    :telemetry.attach(
      id,
      [:claudex, :tool_runner, :stop],
      fn _event, measurements, metadata, _config ->
        if parent in Process.get(:"$callers", []),
          do: send(parent, {:stopped, measurements.turns, metadata.stop})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    client =
      Client.new(api_key: "sk-ant-test", max_retries: 0, req_options: [adapter: SilentTransport])

    cancel_ref = make_ref()

    pid =
      spawn_link(fn ->
        Process.put(:"$callers", [parent])
        send(parent, {:finished, ToolRunner.run(client, @params, cancel_ref: cancel_ref)})
      end)

    send(pid, {:claudex_cancel, cancel_ref})

    assert_receive {:finished, {:error, %Error{type: :stream}}}, 2_000
    assert_received {:stopped, 0, :cancelled}
  end

  defp signal_block_stop(parent, %Event.ContentBlockStop{}), do: send(parent, :block_stopped)
  defp signal_block_stop(_parent, _event), do: :ok

  describe "stream_to/3" do
    test "sends each event as it arrives, each turn as it completes, then :done" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42")], "end_turn")
      ])

      assert {:ok, %Handle{ref: ref, pid: pid}} = ToolRunner.stream_to(client(), @params)
      assert is_pid(pid)

      assert_receive {:claudex, ^ref, {:event, %Event.MessageStart{}}}, 2_000

      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1} = first}}, 2_000
      assert [%ContentBlock.ToolUse{name: "add"}] = first.tool_uses
      assert [%{content: "42", is_error: false}] = first.tool_results

      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 2, stop: :completed} = second}}, 2_000
      assert Message.text(second.message) == "42"

      assert_receive {:claudex, ^ref, :done}, 2_000
    end

    test "delivers to another process when told to" do
      respond_with([message([text("42")], "end_turn")])

      parent = self()
      target = start_supervised!({Task, fn -> relay(parent) end}, restart: :temporary)

      assert {:ok, %Handle{ref: ref}} = ToolRunner.stream_to(client(), @params, to: target)

      # Everything arrives by way of the target, so nothing proves the routing
      # except the target having seen it.
      assert_receive {:relayed, {:claudex, ^ref, {:turn, %Turn{}}}}, 2_000
      assert_receive {:relayed, {:claudex, ^ref, :done}}, 2_000

      refute_received {:claudex, ^ref, _direct}
    end

    test "carries on when the process it delivers to is gone" do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      assert {:ok, %Handle{pid: pid}} = ToolRunner.stream_to(client(), @params, to: dead_pid())

      assert_exits_normally(pid)

      # Only the caller is linked, so a destination that has gone away does not
      # end the conversation: both requests went out, and the caller decides
      # what a missing reader means.
      assert_received {:sent, _first}
      assert_received {:sent, _second}
    end

    test "monitor: true sends at most the first request when that process is gone" do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      dead = dead_pid()

      assert {:ok, %Handle{pid: pid}} =
               ToolRunner.stream_to(client(), @params, to: dead, monitor: true)

      assert_exits_normally(pid)

      # The cancel can land before or after the first request goes out.
      assert length(sent_requests()) <= 1
    end

    defp sent_requests do
      receive do
        {:sent, body} -> [body | sent_requests()]
      after
        0 -> []
      end
    end

    test "monitor: true delivers as usual while that process is alive" do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      assert {:ok, %Handle{ref: ref}} =
               ToolRunner.stream_to(client(), @params, to: self(), monitor: true)

      # Watching the destination changes nothing while it is there.
      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1}}}, 2_000
      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 2, stop: :completed}}}, 2_000
      assert_receive {:claudex, ^ref, :done}, 2_000
    end

    test "runs an :on_event of the caller's own as well as forwarding it" do
      respond_with([message([text("42")], "end_turn")])

      parent = self()

      assert {:ok, %Handle{ref: ref}} =
               ToolRunner.stream_to(client(), @params, on_event: &send(parent, {:mine, &1}))

      assert_receive {:mine, %Event.MessageStart{}}, 2_000
      assert_receive {:claudex, ^ref, {:event, %Event.MessageStart{}}}, 2_000
      assert_receive {:claudex, ^ref, :done}, 2_000
    end

    test "sends a failed request as an error rather than raising it at the caller" do
      Req.Test.stub(__MODULE__, fn conn -> Plug.Conn.send_resp(conn, 429, "") end)

      assert {:ok, %Handle{ref: ref}} = ToolRunner.stream_to(client(), @params)

      assert_receive {:claudex, ^ref, {:error, %Error{type: :rate_limit}}}, 2_000
      refute_receive {:claudex, ^ref, :done}, 200

      # The forwarder is linked, so a raise that escaped it would have taken
      # this process with it before the assertion above ran.
      assert Process.alive?(self())
    end

    test "sends a missing required parameter as an error too" do
      assert {:ok, %Handle{ref: ref}} =
               ToolRunner.stream_to(client(), Map.delete(@params, :max_tokens))

      assert_receive {:claudex, ^ref, {:error, %Error{type: :bad_request} = error}}, 2_000
      assert error.message =~ "max_tokens"
    end

    test "cancel/1 stops the request in flight, without waiting for the reply" do
      assert {:ok, %Handle{ref: ref} = handle} = ToolRunner.stream_to(stalling_client(), @params)

      assert_receive {:claudex, ^ref, {:event, %Event.MessageStart{}}}, 2_000

      assert Claudex.Stream.cancel(handle) == :ok

      # The stub is five seconds into a stall. A cancel the loop only notices
      # between turns cannot report inside this window.
      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1, stop: :cancelled}}}, 1_000
      assert_receive {:claudex, ^ref, :cancelled}, 1_000

      refute_receive {:claudex, ^ref, :done}, 100
    end

    test "a cancel landing before the reply starts reports as cancelled, not as an error" do
      client =
        Client.new(
          api_key: "sk-ant-test",
          max_retries: 0,
          req_options: [adapter: SilentTransport]
        )

      assert {:ok, %Handle{ref: ref} = handle} = ToolRunner.stream_to(client, @params)

      assert Claudex.Stream.cancel(handle) == :ok

      # Nothing accumulated, so the turn ends by raising rather than by running
      # out. That is the cancel arriving, and it must not read as a failure.
      assert_receive {:claudex, ^ref, :cancelled}, 1_000

      refute_receive {:claudex, ^ref, {:error, _error}}, 200
    end

    test "a cancelled reply does not run the tool calls it was part-way through asking for" do
      client =
        Client.new(
          api_key: "sk-ant-test",
          max_retries: 0,
          req_options: [adapter: ToolThenStallTransport]
        )

      assert {:ok, %Handle{ref: ref} = handle} =
               ToolRunner.stream_to(client, %{@params | tools: Tattler})

      # The block is complete, so the reply really does carry a tool_use. What
      # it never gets is a stop reason, because message_delta never arrives.
      assert_receive {:claudex, ^ref, {:event, %Event.ContentBlockStop{}}}, 2_000

      assert Claudex.Stream.cancel(handle) == :ok

      assert_receive {:claudex, ^ref, {:turn, %Turn{stop: :cancelled} = turn}}, 2_000
      assert [%ContentBlock.ToolUse{}] = turn.tool_uses
      assert turn.tool_results == []
      assert turn.messages == @params.messages
      assert_receive {:claudex, ^ref, :cancelled}, 2_000

      refute_receive {:tool_ran, _a, _b}, 500
    end

    test "stops when the caller exits normally, mid-request" do
      test = self()

      {:ok, _caller} =
        Task.start(fn ->
          {:ok, %Handle{pid: pid}} = ToolRunner.stream_to(stalling_client(), @params, to: test)
          send(test, {:forwarder, pid})
        end)

      assert_receive {:forwarder, pid}, 1_000
      finished = Process.monitor(pid)

      # The stub is five seconds into a stall, and the caller is already gone.
      assert_receive {:DOWN, ^finished, :process, ^pid, _reason}, 1_000
    end

    defp dead_pid do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 1_000

      pid
    end

    defp assert_exits_normally(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    end

    defp relay(parent) do
      receive do
        message ->
          send(parent, {:relayed, message})
          relay(parent)
      end
    end

    defp stalling_client do
      Client.new(
        api_key: "sk-ant-test",
        max_retries: 0,
        req_options: [adapter: StallingTransport]
      )
    end
  end

  describe "stream_to/3 with :every" do
    test "sends events in batches, each turn after the batch before it, then :done" do
      respond_with([
        message([tool_use("add", %{"a" => 12, "b" => 30})], "tool_use"),
        message([text("42")], "end_turn")
      ])

      assert {:ok, %Handle{ref: ref}} = ToolRunner.stream_to(client(), @params, every: 10_000)

      # The window outlasts the test, so only a turn or the end can send a batch.
      assert [
               {:events, [%Event.MessageStart{} | _] = first},
               {:turn, %Turn{index: 1}},
               {:events, [%Event.MessageStart{} | _] = second},
               {:turn, %Turn{index: 2, stop: :completed}},
               :done
             ] = mailbox(ref)

      assert %Event.MessageStop{} = List.last(first)
      assert %Event.MessageStop{} = List.last(second)
    end

    test "delivers the open batch when its window closes while a tool runs" do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      assert {:ok, %Handle{ref: ref}} =
               ToolRunner.stream_to(client(), %{@params | tools: Latch}, every: 50)

      assert_receive {:tool_started, tool}, 2_000

      # The tool is still holding the turn, so the window closing is the only
      # thing that can send the reply's events.
      assert_receive {:claudex, ^ref, {:events, events}}, 1_000
      assert %Event.MessageStop{} = List.last(events)
      refute_received {:claudex, ^ref, {:turn, _turn}}

      send(tool, :finish)

      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1}}}, 2_000
      assert_receive {:claudex, ^ref, :done}, 2_000
    end

    test "a cancel while a tool runs lets it finish, sends the open batch, then :cancelled" do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      assert {:ok, %Handle{ref: ref} = handle} =
               ToolRunner.stream_to(client(), %{@params | tools: Latch}, every: 10_000)

      assert_receive {:tool_started, tool}, 2_000
      Claudex.Stream.cancel(handle)
      send(tool, :finish)

      assert [
               {:events, [%Event.MessageStart{} | _]},
               {:turn, %Turn{index: 1, stop: :cancelled}},
               :cancelled
             ] = mailbox(ref)

      assert_received {:sent, _first}
      refute_received {:sent, _second}
    end

    test "monitor: true stops the conversation when that process is gone" do
      receiver = spawn(fn -> Process.sleep(:infinity) end)

      assert {:ok, %Handle{pid: pid}} =
               ToolRunner.stream_to(stalling_client(), @params,
                 to: receiver,
                 monitor: true,
                 every: 50
               )

      batcher = batcher(pid)
      finished = Process.monitor(pid)
      batching = Process.monitor(batcher)
      Process.exit(receiver, :kill)

      # The stub is five seconds into a stall.
      assert_receive {:DOWN, ^finished, :process, ^pid, _reason}, 1_000
      assert_receive {:DOWN, ^batching, :process, ^batcher, _reason}, 1_000
    end

    test "runs the tools in the handle's process, where a cancel lands" do
      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use"),
        message([text("3")], "end_turn")
      ])

      assert {:ok, %Handle{ref: ref, pid: pid}} =
               ToolRunner.stream_to(client(), %{@params | tools: Latch}, every: 10_000)

      assert_receive {:tool_started, ^pid}, 2_000
      send(pid, :finish)

      assert [{:events, _}, {:turn, _}, {:events, _}, {:turn, _}, :done] = mailbox(ref)
    end

    test "stops its batcher when the conversation ends" do
      assert {:ok, %Handle{ref: ref, pid: pid} = handle} =
               ToolRunner.stream_to(stalling_client(), @params, every: 50)

      batcher = batcher(pid)
      batching = Process.monitor(batcher)

      assert_receive {:claudex, ^ref, {:events, [%Event.MessageStart{}]}}, 1_000
      refute_received {:DOWN, ^batching, _, _, _}

      Claudex.Stream.cancel(handle)

      assert_receive {:claudex, ^ref, :cancelled}, 1_000
      assert_receive {:DOWN, ^batching, :process, ^batcher, :normal}, 1_000
    end

    test "runs an :on_event of the caller's own as well as forwarding it" do
      respond_with([message([text("42")], "end_turn")])

      parent = self()

      assert {:ok, %Handle{ref: ref}} =
               ToolRunner.stream_to(client(), @params,
                 every: 10_000,
                 on_event: &send(parent, {:mine, &1})
               )

      assert_receive {:mine, %Event.MessageStart{}}, 2_000
      assert [{:events, [%Event.MessageStart{} | _]}, {:turn, %Turn{}}, :done] = mailbox(ref)
    end

    test "sends a failed request as an error, after the batch before it" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Req.Test.stub(__MODULE__, fn conn ->
        case Agent.get_and_update(counter, &{&1, &1 + 1}) do
          0 ->
            MessageStream.respond(
              conn,
              message([tool_use("add", %{"a" => 1, "b" => 2})], "tool_use")
            )

          _second ->
            Plug.Conn.send_resp(conn, 429, "")
        end
      end)

      assert {:ok, %Handle{ref: ref}} = ToolRunner.stream_to(client(), @params, every: 10_000)

      assert_receive {:claudex, ^ref, {:events, [%Event.MessageStart{} | _]}}, 2_000
      assert_receive {:claudex, ^ref, {:turn, %Turn{index: 1}}}, 2_000
      assert_receive {:claudex, ^ref, {:error, %Error{type: :rate_limit}}}, 2_000
      refute_receive {:claudex, ^ref, :done}, 200
    end

    test "delivers the last batch and :done before the handle's pid exits" do
      respond_with([message([text("42")], "end_turn")])

      assert {:ok, %Handle{ref: ref, pid: pid}} =
               ToolRunner.stream_to(client(), @params, every: 10_000)

      assert [{:events, _events}, {:turn, %Turn{}}, :done] =
               until_down(ref, pid, Process.monitor(pid))
    end

    test "refuses an :every that is not a positive integer" do
      for every <- [0, -5, 2.5] do
        assert_raise ArgumentError, ~r/:every/, fn ->
          ToolRunner.stream_to(client(), @params, every: every)
        end
      end
    end

    # The forwarder starts its batcher, linked, after stream_to/3 has returned.
    defp batcher(forwarder, tries \\ 100) do
      {:links, links} = Process.info(forwarder, :links)

      case Enum.find(links, &batching?/1) do
        nil when tries > 0 ->
          Process.sleep(10)
          batcher(forwarder, tries - 1)

        nil ->
          flunk("the forwarder has no batcher")

        batcher ->
          batcher
      end
    end

    defp batching?(pid) do
      Process.info(pid, :current_function) ==
        {:current_function, {Claudex.Stream.Forwarder, :collect, 1}}
    end

    # What arrived before the pid's DOWN, read in arrival order.
    defp until_down(ref, pid, monitor) do
      receive do
        {:claudex, ^ref, message} -> [message | until_down(ref, pid, monitor)]
        {:DOWN, ^monitor, :process, ^pid, _reason} -> []
      after
        2_000 -> flunk("the forwarder never exited")
      end
    end

    # Everything the stream sends, in order, up to the message that ends it.
    defp mailbox(ref) do
      receive do
        {:claudex, ^ref, ending} when ending in [:done, :cancelled] -> [ending]
        {:claudex, ^ref, message} -> [message | mailbox(ref)]
      after
        2_000 -> flunk("the stream never ended")
      end
    end
  end

  describe "async tools" do
    defmodule SlowTools do
      use Claudex.Tool

      alias Claudex.ContentBlock.ToolReference

      @doc "Runs a job that takes the given number of milliseconds."
      @tool %{async: true}
      @spec slow(integer()) :: String.t()
      def slow(ms) do
        Process.sleep(ms)
        # An async call runs in a Task, whose $callers starts with the process
        # that started it; a synchronous one runs in that process itself.
        send(hd(Process.get(:"$callers", [self()])), {:slow_finished, ms})
        "done in #{ms} ms"
      end

      @doc "Runs a job whose process is killed after the given milliseconds."
      @tool %{async: true}
      @spec doomed(integer()) :: String.t()
      def doomed(ms) do
        Process.sleep(ms)
        Process.exit(self(), :kill)
      end

      @doc "Looks up a tool after the given milliseconds."
      @tool %{async: true}
      @spec lookup(integer()) :: ToolReference.t()
      def lookup(ms) do
        Process.sleep(ms)
        ToolReference.new("add")
      end

      @doc "Sends each text as progress, every_ms apart, then finishes after then_ms."
      @tool %{async: true}
      @spec reporting([String.t()], integer(), integer()) :: String.t()
      def reporting(texts, every_ms, then_ms) do
        Enum.each(texts, fn text ->
          Process.sleep(every_ms)
          Claudex.Tool.send_progress(text)
        end)

        Process.sleep(then_ms)
        "finished"
      end

      @doc "Reports a search, then finds a tool, after the given milliseconds."
      @tool %{async: true}
      @spec search(integer()) :: ToolReference.t()
      def search(ms) do
        Claudex.Tool.send_progress("searching the index")
        Process.sleep(ms)
        ToolReference.new("add")
      end

      @doc "Sends progress that isn't valid UTF-8, then finishes after the given milliseconds."
      @tool %{async: true}
      @spec garbled(integer()) :: String.t()
      def garbled(ms) do
        Claudex.Tool.send_progress(<<"bad ", 255>>)
        Process.sleep(ms)
        "finished"
      end

      @doc "Runs a conversation of its own, whose one tool reports progress."
      @tool %{async: true}
      @spec nesting() :: String.t()
      def nesting do
        client =
          Client.new(
            api_key: "sk-ant-test",
            max_retries: 0,
            req_options: [plug: {Req.Test, Claudex.ToolRunnerTest}]
          )

        params = %{
          model: "claude-haiku-4-5",
          max_tokens: 64,
          tools: Claudex.ToolRunnerTest.InnerTools,
          messages: [%{role: "user", content: "Be noisy."}]
        }

        {:ok, _turn} = ToolRunner.run(client, params)
        "inner run done"
      end

      @doc "Adds two integers."
      @tool true
      @spec add(integer(), integer()) :: integer()
      def add(a, b), do: a + b
    end

    defmodule InnerTools do
      use Claudex.Tool

      @doc "Reports progress."
      @tool true
      @spec noisy() :: String.t()
      def noisy do
        Claudex.Tool.send_progress("from an ordinary tool")
        "noisy done"
      end
    end

    @async_params %{@params | tools: SlowTools}
    @wait %{"type" => "wait_20261101", "name" => "wait", "max_wait_seconds" => 600}

    defp wait_call(id, input \\ %{}), do: tool_use("wait", input, id)

    defp last_content(%{"messages" => messages}), do: List.last(messages)["content"]

    test "a call that finishes within the grace period gets an ordinary result" do
      respond_with([
        message([tool_use("slow", %{"ms" => 0})], "tool_use"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 1_000])

      assert_received {:sent, %{"tools" => tools}}
      assert @wait in tools

      assert_received {:sent, second}

      assert [%{"tool_use_id" => "toolu_1", "content" => "done in 0 ms", "is_error" => false}] =
               last_content(second)
    end

    test "a slow call is answered running, and its outcome answers the wait with it" do
      respond_with([
        message([tool_use("slow", %{"ms" => 100})], "tool_use"),
        message([text("The job is running."), wait_call("toolu_2")], "tool_use"),
        message([text("It finished.")], "end_turn")
      ])

      turns =
        client() |> ToolRunner.stream!(@async_params, async: [grace_period: 10]) |> Enum.to_list()

      assert [%Turn{running: ["toolu_1"]}, %Turn{running: []}, %Turn{stop: :completed}] = turns

      assert_received {:sent, _first}
      assert_received {:sent, second}

      assert [%{"tool_use_id" => "toolu_1", "status" => "running"} = running] =
               last_content(second)

      refute Map.has_key?(running, "is_error")

      assert_received {:sent, third}

      assert [
               %{"tool_use_id" => "toolu_2", "content" => "A result arrived."},
               %{"tool_use_id" => "toolu_1", "content" => "done in 100 ms"} = late
             ] = last_content(third)

      refute Map.has_key?(late, "status")
    end

    defp reporting(texts, every_ms, then_ms, id \\ "toolu_1") do
      tool_use("reporting", %{"texts" => texts, "every_ms" => every_ms, "then_ms" => then_ms}, id)
    end

    test "progress ends a held wait once the interval passes, as one running late result" do
      respond_with([
        message([reporting(["step 1", "step 2"], 20, 1_000)], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([text("Still going.")], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 200]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, released}

      assert [
               %{"tool_use_id" => "toolu_2", "content" => "A result arrived."},
               %{
                 "tool_use_id" => "toolu_1",
                 "content" => "step 1\nstep 2",
                 "status" => "running"
               } = update
             ] = last_content(released)

      refute Map.has_key?(update, "is_error")

      assert_received {:sent, final}
      assert [%{"tool_use_id" => "toolu_1", "content" => "finished"}] = last_content(final)
    end

    test "progress within the interval rides along with the call's result rather than a request of its own" do
      respond_with([
        message([reporting(["a", "b", "c"], 30, 300)], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 5_000]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, late}

      assert [
               %{"tool_use_id" => "toolu_2", "content" => "A result arrived."},
               %{"tool_use_id" => "toolu_1", "content" => "a\nb\nc\nfinished"}
             ] = last_content(late)

      refute_received {:sent, _more}
    end

    test "after an update goes out, the call's next one waits a full interval again" do
      respond_with([
        message([reporting(["a", "b", "c"], 120, 2_000)], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([wait_call("toolu_3")], "tool_use"),
        message([text("Still going.")], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, _turn} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 200]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, first_update}
      assert_received {:sent, second_update}

      assert [_answer, %{"tool_use_id" => "toolu_1", "content" => "a"}] =
               last_content(first_update)

      # "b" arrives 30 ms after the first update and "c" 150 ms after it, so
      # only a fresh interval holds the update until both are in.
      assert [_answer, %{"tool_use_id" => "toolu_1", "content" => "b\nc"}] =
               last_content(second_update)
    end

    test "progress held back by the interval goes out when the wait runs out" do
      respond_with([
        message([reporting(["a"], 20, 3_000)], "tool_use"),
        message([wait_call("toolu_2", %{"timeout_seconds" => 1})], "tool_use"),
        message([text("Still going.")], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, _turn} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 60_000]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, ran_out}

      assert [
               %{"tool_use_id" => "toolu_2", "content" => "A result arrived."},
               %{"tool_use_id" => "toolu_1", "content" => "a", "status" => "running"}
             ] = last_content(ran_out)
    end

    test "a request that only delivers progress doesn't count toward max_turns" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw_body)
        send(test_pid, {:sent, body})
        n = length(body["messages"])

        reply =
          cond do
            n == 1 ->
              message([reporting(Enum.map(1..12, &"line #{&1}"), 50, 0)], "tool_use")

            Enum.any?(last_content(body), &(&1["content"] =~ "finished")) ->
              message([text("Done.")], "end_turn")

            true ->
              message([wait_call("toolu_w#{n}")], "tool_use")
          end

        MessageStream.respond(conn, reply)
      end)

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 50],
                 max_turns: 3
               )

      sent =
        for _ <- 1..30, reduce: 0, do: (n -> receive(do: ({:sent, _} -> n + 1), after: (0 -> n)))

      assert sent > 3
    end

    test "a request that also answers an ordinary tool counts toward max_turns beside progress" do
      assert turns_with_steady_progress(tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")) == 4
    end

    test "a wait that runs out counts toward max_turns, though progress goes with its answer" do
      assert turns_with_steady_progress(wait_call("toolu_2", %{"timeout_seconds" => 0})) == 4
    end

    test "on the last allowed turn, waiting progress doesn't buy another request" do
      respond_with([
        message([reporting(["a", "b", "c"], 0, 1_000)], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([text("unreached")], "end_turn")
      ])

      slow_consumer = fn turn ->
        Process.sleep(50)
        turn
      end

      turns =
        client()
        |> ToolRunner.stream!(@async_params, async: [grace_period: 0], max_turns: 2)
        |> Enum.map(slow_consumer)

      assert [%Turn{index: 1}, %Turn{index: 2, stop: :max_turns}] = turns
    end

    defp turns_with_steady_progress(call) do
      first = message([reporting(List.duplicate("line", 200), 5, 0)], "tool_use")
      respond_with([first | List.duplicate(message([call], "tool_use"), 30)])

      slow_gate = fn _call ->
        Process.sleep(20)
        :ok
      end

      turns =
        client()
        |> ToolRunner.stream!(@async_params,
          async: [grace_period: 20],
          before_call: slow_gate,
          max_turns: 4
        )
        |> Enum.map(fn turn ->
          Process.sleep(20)
          turn
        end)

      assert List.last(turns).stop == :max_turns
      length(turns)
    end

    test "progress from several calls ends a wait at most once per interval" do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw_body)
        n = length(body["messages"])
        send(test_pid, {:sent_at, n, System.monotonic_time(:millisecond)})

        reply =
          cond do
            n == 1 ->
              message(
                [
                  reporting(Enum.map(1..40, &"a#{&1}"), 20, 2_000, "toolu_1"),
                  reporting(Enum.map(1..40, &"b#{&1}"), 23, 2_000, "toolu_2")
                ],
                "tool_use"
              )

            n >= 9 ->
              message([text("Enough.")], "end_turn")

            true ->
              message([wait_call("toolu_w#{n}")], "tool_use")
          end

        MessageStream.respond(conn, reply)
      end)

      client()
      |> ToolRunner.stream!(@async_params, async: [grace_period: 10, progress_interval: 200])
      |> Enum.take(5)

      times =
        for _ <- 1..20, reduce: [] do
          acc -> receive(do: ({:sent_at, _n, at} -> acc ++ [at]), after: (0 -> acc))
        end

      # The first gap is the call's own reply; every wait after it is ended
      # by progress, which the interval spaces out across both calls.
      gaps =
        times
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.map(fn [a, b] -> b - a end)
        |> Enum.drop(1)

      assert length(gaps) >= 3
      assert Enum.all?(gaps, &(&1 >= 190)), "requests came #{inspect(gaps)} ms apart"
    end

    test "progress that isn't valid UTF-8 goes as its inspect form" do
      respond_with([
        message([tool_use("garbled", %{"ms" => 300})], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([wait_call("toolu_3")], "tool_use"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 0]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, update}

      assert [_answer, %{"tool_use_id" => "toolu_1", "content" => content}] = last_content(update)
      assert content == inspect(<<"bad ", 255>>)
    end

    test "an ordinary tool's progress in a run inside an async call reports on that call" do
      respond_with([
        message([tool_use("nesting", %{})], "tool_use"),
        message([tool_use("noisy", %{}, "toolu_inner")], "tool_use"),
        message([text("Noisy is done.")], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 2_000])

      assert_received {:sent, _outer}
      assert_received {:sent, _inner}
      assert_received {:sent, _inner_answered}
      assert_received {:sent, outer_answered}

      assert [
               %{"tool_use_id" => "toolu_1", "content" => "from an ordinary tool\ninner run done"}
             ] = last_content(outer_answered)
    end

    test "blank progress sends nothing" do
      respond_with([
        message([reporting(["", " ", "\n"], 10, 300)], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 50, progress_interval: 0]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, late}

      assert [_wait_answer, %{"tool_use_id" => "toolu_1", "content" => "finished"}] =
               last_content(late)
    end

    test "a result holding tool_reference blocks goes without the call's progress" do
      respond_with([
        message([tool_use("search", %{"ms" => 10})], "tool_use"),
        message([text("Found it.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 500])

      assert_received {:sent, _first}
      assert_received {:sent, answered}

      assert [%{"tool_use_id" => "toolu_1", "content" => [%{"type" => "tool_reference"}]}] =
               last_content(answered)
    end

    test "progress sent within the grace period comes first in the call's result" do
      respond_with([
        message([reporting(["step 1", "step 2"], 10, 10)], "tool_use"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 500])

      assert_received {:sent, _first}
      assert_received {:sent, answered}

      assert [%{"tool_use_id" => "toolu_1", "content" => "step 1\nstep 2\nfinished"} = result] =
               last_content(answered)

      refute Map.has_key?(result, "status")
    end

    test "progress that arrives between requests goes out as one update" do
      respond_with([
        message([reporting(["a", "b"], 20, 300)], "tool_use"),
        message([tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")], "tool_use"),
        message([text("Still going.")], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      slow_gate = fn _call ->
        Process.sleep(150)
        :ok
      end

      assert {:ok, _turn} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10],
                 before_call: slow_gate
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, both}

      assert [
               %{"tool_use_id" => "toolu_2", "content" => "3"},
               %{"tool_use_id" => "toolu_1", "content" => "a\nb", "status" => "running"}
             ] = last_content(both)
    end

    test "after an empty reply, progress waits for the call's result and joins it" do
      respond_with([
        message([reporting(["a"], 50, 300)], "tool_use"),
        message([], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 0]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, late}

      assert [%{"tool_use_id" => "toolu_1", "content" => "a\nfinished"} = result] =
               last_content(late)

      refute Map.has_key?(result, "status")
      refute_received {:sent, _more}
    end

    test "a result replacing a progress update after an empty reply keeps the update's output" do
      respond_with([
        message([reporting(["a"], 50, 300)], "tool_use"),
        message([wait_call("toolu_2")], "tool_use"),
        message([], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10, progress_interval: 0]
               )

      assert_received {:sent, _first}
      assert_received {:sent, _running}
      assert_received {:sent, _update}
      assert_received {:sent, late}

      assert [
               %{"tool_use_id" => "toolu_2", "content" => "A result arrived."},
               %{"tool_use_id" => "toolu_1", "content" => "a\nfinished"} = result
             ] = last_content(late)

      refute Map.has_key?(result, "status")
    end

    test "a call ended with progress it never sent carries it in its failed result" do
      respond_with([
        message([reporting(["step 1"], 0, 5_000)], "tool_use"),
        message([text("It's running.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :max_turns} = turn} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 50], max_turns: 2)

      assert %{content: [%{tool_use_id: "toolu_1", status: "failed", content: content}]} =
               List.last(turn.messages)

      assert content ==
               "step 1\nThis tool call was stopped before it finished. Its outcome is unknown."
    end

    test "progress a call sends after the run stops never reaches the caller" do
      respond_with([message([reporting(["a", "b", "c", "d"], 30, 0)], "tool_use")])

      client()
      |> ToolRunner.stream!(@async_params, async: [grace_period: 10])
      |> Stream.each(fn _turn -> Process.sleep(100) end)
      |> Enum.take(1)

      Process.sleep(200)
      refute_received {:claudex_progress, _tag, _text}
    end

    test "a turn Claude ends with a call running is handed over at once, and the late result goes back alone" do
      respond_with([
        message([tool_use("slow", %{"ms" => 200})], "tool_use"),
        message([text("I'll report back when it's done.")], "end_turn"),
        message([text("It finished.")], "end_turn")
      ])

      turns =
        client()
        |> ToolRunner.stream!(@async_params, async: [grace_period: 10])
        |> Stream.map(fn
          %Turn{index: 2} = turn ->
            refute_received {:slow_finished, 200}
            turn

          turn ->
            turn
        end)
        |> Enum.to_list()

      assert [_started, %Turn{stop: nil, running: ["toolu_1"], tool_results: []}, last] = turns
      assert %Turn{stop: :completed} = last

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, third}

      assert %{"role" => "user", "content" => [%{"tool_use_id" => "toolu_1"}]} =
               List.last(third["messages"])
    end

    test "an empty reply is left out, and the late result replaces the running one" do
      respond_with([
        message([tool_use("slow", %{"ms" => 100})], "tool_use"),
        message([], "end_turn"),
        message([text("It finished.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, %{"messages" => [_user, _call, last]}}

      assert %{"role" => "user", "content" => [%{"tool_use_id" => "toolu_1"} = result]} = last
      assert result["content"] == "done in 100 ms"
      refute Map.has_key?(result, "status")
    end

    test "a wait with no call running is answered at once" do
      respond_with([
        message([wait_call("toolu_2")], "tool_use"),
        message([text("Nothing to wait for.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params)

      assert_received {:sent, _first}
      assert_received {:sent, second}
      assert [%{"content" => "No call is running."}] = last_content(second)
    end

    test "a wait beside another call isn't held" do
      respond_with([
        message([tool_use("slow", %{"ms" => 300}), wait_call("toolu_2")], "tool_use"),
        message([text("Waiting.")], "end_turn"),
        message([text("It finished.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, second}

      assert [
               %{"tool_use_id" => "toolu_1", "status" => "running"},
               %{
                 "tool_use_id" => "toolu_2",
                 "content" => "No news. The wait ended after 0 seconds."
               }
             ] = last_content(second)
    end

    test "a held wait that runs out answers that there was no news" do
      respond_with([
        message([tool_use("slow", %{"ms" => 300})], "tool_use"),
        message([wait_call("toolu_2", %{"timeout_seconds" => 0})], "tool_use"),
        message([text("Still waiting.")], "end_turn"),
        message([text("It finished.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, third}

      assert [
               %{
                 "tool_use_id" => "toolu_2",
                 "content" => "No news. The wait ended after 0 seconds."
               }
             ] =
               last_content(third)
    end

    test "a run that stops with a call running ends it as failed and stops its task" do
      respond_with([message([tool_use("slow", %{"ms" => 200})], "tool_use")])

      assert {:ok, %Turn{stop: :max_turns, running: []} = turn} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10], max_turns: 1)

      assert %{role: "user", content: [%{tool_use_id: "toolu_1", status: "failed"} = ended]} =
               List.last(turn.messages)

      assert ended.content =~ "stopped before it finished"
      refute_receive {:slow_finished, 200}, 400
    end

    test "past the async timeout, the run closes with a turn of its own that makes no request" do
      respond_with([
        message([tool_use("slow", %{"ms" => 500})], "tool_use"),
        message([text("I'll wait.")], "end_turn")
      ])

      turns =
        client()
        |> ToolRunner.stream!(@async_params, async: [grace_period: 10, timeout: 20])
        |> Enum.to_list()

      assert [_started, %Turn{index: 2, stop: nil}, %Turn{index: 3, stop: :timeout} = last] =
               turns

      assert last.running == []
      assert last.message.content == []
      assert last.message.usage.input_tokens == 0
      assert Enum.sum(Enum.map(turns, & &1.message.usage.input_tokens)) == 20

      assert %{role: "user", content: [%{tool_use_id: "toolu_1", status: "failed"}]} =
               List.last(last.messages)
    end

    test "a cancel while waiting for a running call ends it, with the wait answered" do
      ref = make_ref()
      test_pid = self()

      respond_with([
        message([tool_use("slow", %{"ms" => 1_000})], "tool_use"),
        message([wait_call("toolu_2")], "tool_use")
      ])

      spawn(fn ->
        Process.sleep(150)
        send(test_pid, {:claudex_cancel, ref})
      end)

      assert {:ok, %Turn{stop: :cancelled, running: []} = turn} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10], cancel_ref: ref)

      assert %{
               content: [
                 %{tool_use_id: "toolu_2", content: "A result arrived."},
                 %{tool_use_id: "toolu_1", status: "failed"}
               ]
             } = List.last(turn.messages)

      assert [%{tool_use_id: "toolu_2", content: "A result arrived."}] = turn.tool_results
    end

    test "a cancel between turns closes the run with a turn of its own, its calls ended" do
      ref = make_ref()

      respond_with([
        message([tool_use("slow", %{"ms" => 1_000})], "tool_use"),
        message([text("unreached")], "end_turn")
      ])

      turns =
        client()
        |> ToolRunner.stream!(@async_params, async: [grace_period: 10], cancel_ref: ref)
        |> Stream.map(fn turn ->
          send(self(), {:claudex_cancel, ref})
          turn
        end)
        |> Enum.to_list()

      assert [%Turn{index: 1, running: ["toolu_1"]}, %Turn{index: 2, stop: :cancelled} = last] =
               turns

      assert last.running == []
      assert last.message.usage.input_tokens == 0

      assert %{content: [%{tool_use_id: "toolu_1", status: "failed"}]} = List.last(last.messages)
    end

    test "a halt leaves the async calls before it unstarted, and the resumed run starts them" do
      respond_with([
        message(
          [
            tool_use("slow", %{"ms" => 0}),
            wait_call("toolu_w"),
            tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")
          ],
          "tool_use"
        )
      ])

      assert {:ok, %Turn{stop: :awaiting_approval, tool_results: []} = halted} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 1_000],
                 before_call: halt_after(1)
               )

      refute_received {:slow_finished, _ms}

      respond_with([message([text("Done.")], "end_turn")])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), %{@async_params | messages: halted.messages},
                 tool_results: halted.tool_results,
                 async: [grace_period: 1_000]
               )

      assert_received {:sent, _first}
      assert_received {:sent, resumed}

      assert [
               %{"tool_use_id" => "toolu_1", "content" => "done in 0 ms"},
               %{"tool_use_id" => "toolu_w"},
               %{"tool_use_id" => "toolu_2", "content" => "3"}
             ] = last_content(resumed)
    end

    test "a cancel while a reply's last call is decided starts none of its async calls" do
      ref = make_ref()

      respond_with([
        message(
          [tool_use("slow", %{"ms" => 0}), tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")],
          "tool_use"
        )
      ])

      deny_and_cancel = fn
        %{name: "add"} ->
          send(self(), {:claudex_cancel, ref})
          {:deny, "no"}

        _call ->
          :ok
      end

      assert {:ok, %Turn{stop: :cancelled} = turn} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 1_000],
                 before_call: deny_and_cancel,
                 cancel_ref: ref
               )

      assert [%{tool_use_id: "toolu_2", content: "no"}] = turn.tool_results
      assert %{role: "assistant"} = List.last(turn.messages)
      refute_received {:slow_finished, _ms}
    end

    test "a cancel with only a wait left answers it, so the history can be sent again" do
      ref = make_ref()

      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2}), wait_call("toolu_w")], "tool_use")
      ])

      deny_and_cancel = fn _call ->
        send(self(), {:claudex_cancel, ref})
        {:deny, "no"}
      end

      assert {:ok, %Turn{stop: :cancelled} = turn} =
               ToolRunner.run(client(), @async_params,
                 before_call: deny_and_cancel,
                 cancel_ref: ref
               )

      assert %{role: "user", content: [%{tool_use_id: "toolu_1"}, %{tool_use_id: "toolu_w"}]} =
               List.last(turn.messages)
    end

    test "a cancel leaves a caller's own tool named wait unrun, like any other" do
      ref = make_ref()

      respond_with([
        message([tool_use("add", %{"a" => 1, "b" => 2}), wait_call("toolu_w")], "tool_use")
      ])

      deny_and_cancel = fn %{name: name} ->
        send(self(), {:asked, name})
        send(self(), {:claudex_cancel, ref})
        {:deny, "no"}
      end

      assert {:ok, %Turn{stop: :cancelled, tool_results: [%{tool_use_id: "toolu_1"}]}} =
               ToolRunner.run(client(), @params, before_call: deny_and_cancel, cancel_ref: ref)

      refute_received {:asked, "wait"}
    end

    test "a cancel before the reply to a late result starts keeps that result and the container" do
      ref = make_ref()
      test_pid = self()

      replies = [
        "tool_use"
        |> then(&message([tool_use("slow", %{"ms" => 50})], &1))
        |> Map.put("container", %{"id" => "container_1", "expires_at" => "2027-01-01T00:00:00Z"}),
        message([text("It's running.")], "end_turn")
      ]

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        asked = Enum.count(Jason.decode!(raw_body)["messages"], &(&1["role"] == "assistant"))

        case Enum.at(replies, asked) do
          nil ->
            send(test_pid, {:claudex_cancel, ref})

            conn
            |> Plug.Conn.put_resp_content_type("text/event-stream")
            |> Plug.Conn.send_resp(200, "")

          reply ->
            MessageStream.respond(conn, reply)
        end
      end)

      assert {:ok, %Turn{index: 3, stop: :cancelled, running: []} = turn} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10], cancel_ref: ref)

      assert %{content: [%{tool_use_id: "toolu_1", content: "done in 50 ms"}]} =
               List.last(turn.messages)

      assert turn.container == "container_1"
    end

    test "a call that finished before the run stopped keeps its real result" do
      respond_with([
        message([tool_use("slow", %{"ms" => 30})], "tool_use"),
        message([tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")], "tool_use")
      ])

      {:ok, calls} = Agent.start_link(fn -> 0 end)

      halt_late = fn _call ->
        case Agent.get_and_update(calls, &{&1, &1 + 1}) do
          0 ->
            :ok

          _later ->
            Process.sleep(100)
            {:halt, :awaiting_approval}
        end
      end

      assert {:ok, %Turn{stop: :awaiting_approval} = halted} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10],
                 before_call: halt_late
               )

      assert [%{tool_use_id: "toolu_1", content: "done in 30 ms"} = late] = halted.tool_results
      refute Map.has_key?(late, :status)
    end

    test "a run closed after a call finished keeps that call's real result" do
      ref = make_ref()

      respond_with([
        message([tool_use("slow", %{"ms" => 30})], "tool_use"),
        message([text("unreached")], "end_turn")
      ])

      turns =
        client()
        |> ToolRunner.stream!(@async_params, async: [grace_period: 10], cancel_ref: ref)
        |> Stream.map(fn turn ->
          Process.sleep(100)
          send(self(), {:claudex_cancel, ref})
          turn
        end)
        |> Enum.to_list()

      assert [_running, %Turn{stop: :cancelled} = last] = turns

      assert %{content: [%{tool_use_id: "toolu_1", content: "done in 30 ms"} = result]} =
               List.last(last.messages)

      refute Map.has_key?(result, :status)
    end

    test "on the last allowed turn a wait isn't held, and its answer says a result came" do
      respond_with([
        message([tool_use("slow", %{"ms" => 1_000})], "tool_use"),
        message([wait_call("toolu_2", %{"timeout_seconds" => 2})], "tool_use")
      ])

      started = System.monotonic_time(:millisecond)

      assert {:ok, %Turn{stop: :max_turns} = turn} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10], max_turns: 2)

      assert System.monotonic_time(:millisecond) - started < 1_000

      assert %{
               content: [
                 %{tool_use_id: "toolu_2", content: "A result arrived."},
                 %{tool_use_id: "toolu_1", status: "failed"}
               ]
             } = List.last(turn.messages)
    end

    test "a :before_call that raises leaves no :DOWN from a call the reply started" do
      respond_with([
        message(
          [tool_use("slow", %{"ms" => 300}), tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")],
          "tool_use"
        )
      ])

      raise_on_add = fn
        %{name: "add"} -> raise "no"
        _call -> :ok
      end

      assert_raise RuntimeError, fn ->
        ToolRunner.run(client(), @async_params,
          async: [grace_period: 10],
          before_call: raise_on_add
        )
      end

      refute_receive {:DOWN, _ref, :process, _pid, _reason}, 500
    end

    test "a resume ends a call the history left running that no result covers" do
      history = [
        Message.user("Run it, then add."),
        %{role: "assistant", content: [tool_use("slow", %{"ms" => 1}, "toolu_0")]},
        %{role: "user", content: [Claudex.Tool.result("toolu_0", "Started.", status: "running")]},
        %{role: "assistant", content: [tool_use("add", %{"a" => 1, "b" => 2})]}
      ]

      respond_with([message([text("3")], "end_turn")])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), %{@async_params | messages: history}, tool_results: [])

      assert_received {:sent, resumed}

      assert [
               %{"tool_use_id" => "toolu_1", "content" => "3"},
               %{"tool_use_id" => "toolu_0"} = ended
             ] =
               last_content(resumed)

      assert ended["status"] == "failed"
    end

    test "a resume refuses a carried result that says running, which no call would finish" do
      history = [
        Message.user("Run it, then add."),
        %{role: "assistant", content: [tool_use("slow", %{"ms" => 1}, "toolu_0")]},
        %{role: "user", content: [Claudex.Tool.result("toolu_0", "Started.", status: "running")]},
        %{role: "assistant", content: [tool_use("add", %{"a" => 1, "b" => 2})]}
      ]

      assert_raise ArgumentError, ~r/running/, fn ->
        ToolRunner.run(client(), %{@async_params | messages: history},
          tool_results: [Claudex.Tool.result("toolu_0", "Still going.", status: "running")]
        )
      end
    end

    test "a call whose process dies is a failed late result, and sends a trapping caller no :EXIT" do
      Process.flag(:trap_exit, true)

      respond_with([
        message([tool_use("doomed", %{"ms" => 100})], "tool_use"),
        message([text("Waiting.")], "end_turn"),
        message([text("It died.")], "end_turn")
      ])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, third}

      assert [%{"tool_use_id" => "toolu_1", "status" => "failed", "content" => content}] =
               last_content(third)

      assert content =~ "killed"
      refute_received {:EXIT, _pid, _reason}
    end

    test "a wait beside an unfinished server tool call isn't held" do
      respond_with([
        message([tool_use("slow", %{"ms" => 500})], "tool_use"),
        message(
          [server_tool_use("web_search", %{"query" => "x"}), wait_call("toolu_2")],
          "tool_use"
        ),
        message([text("Searching.")], "end_turn"),
        message([text("Done.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, third}

      assert [
               %{
                 "tool_use_id" => "toolu_2",
                 "content" => "No news. The wait ended after 0 seconds."
               }
             ] =
               last_content(third)
    end

    test "a late result leaves out the tool_reference blocks the API refuses in one" do
      respond_with([
        message([tool_use("lookup", %{"ms" => 100})], "tool_use"),
        message([text("Looking.")], "end_turn"),
        message([text("Found.")], "end_turn")
      ])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, third}

      assert [%{"tool_use_id" => "toolu_1", "content" => "The call finished."}] =
               last_content(third)
    end

    test "max_turns stops the run rather than waiting after Claude ends its turn" do
      respond_with([
        message([tool_use("slow", %{"ms" => 1_000})], "tool_use"),
        message([text("Waiting.")], "end_turn")
      ])

      started = System.monotonic_time(:millisecond)

      assert {:ok, %Turn{stop: :max_turns, running: []}} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10], max_turns: 2)

      assert System.monotonic_time(:millisecond) - started < 1_000
    end

    test "an empty reply cut off by max_tokens is left out of the history" do
      respond_with([
        message([tool_use("slow", %{"ms" => 1_000})], "tool_use"),
        message([], "max_tokens")
      ])

      assert {:ok, %Turn{stop: :truncated} = turn} =
               ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert [_user, _call, %{role: "user", content: [%{status: "failed"}]}] = turn.messages
    end

    test "a resume refuses a carried result for a call that isn't running" do
      history = [
        Message.user("Add."),
        %{role: "assistant", content: [tool_use("add", %{"a" => 1, "b" => 2}, "toolu_0")]},
        %{role: "user", content: [Claudex.Tool.result("toolu_0", "3")]},
        %{role: "assistant", content: [tool_use("add", %{"a" => 2, "b" => 2})]}
      ]

      assert_raise ArgumentError, ~r/neither a call in the reply/, fn ->
        ToolRunner.run(client(), %{@async_params | messages: history},
          tool_results: [Claudex.Tool.result("toolu_0", "late", status: "failed")]
        )
      end
    end

    test "max_wait_seconds outside 1 to 86400 raises" do
      for seconds <- [0, 86_401, "600"] do
        assert_raise ArgumentError, ~r/:max_wait_seconds/, fn ->
          ToolRunner.stream!(client(), @async_params, async: [max_wait_seconds: seconds])
        end
      end
    end

    test "a halt ends running calls in tool_results, which a resumed run sends" do
      respond_with([
        message([tool_use("slow", %{"ms" => 500})], "tool_use"),
        message([tool_use("add", %{"a" => 1, "b" => 2}, "toolu_2")], "tool_use")
      ])

      assert {:ok, %Turn{stop: :awaiting_approval} = halted} =
               ToolRunner.run(client(), @async_params,
                 async: [grace_period: 10],
                 before_call: halt_after(1)
               )

      assert [%{tool_use_id: "toolu_1", status: "failed"}] = halted.tool_results

      respond_with([message([text("3")], "end_turn")])

      assert {:ok, %Turn{stop: :completed}} =
               ToolRunner.run(client(), %{@async_params | messages: halted.messages},
                 tool_results: halted.tool_results
               )

      assert_received {:sent, _first}
      assert_received {:sent, _second}
      assert_received {:sent, resumed}

      assert [%{"tool_use_id" => "toolu_2", "content" => "3"}, %{"tool_use_id" => "toolu_1"}] =
               last_content(resumed)
    end

    test "a call made from code execution waits for its result" do
      call =
        Map.put(tool_use("slow", %{"ms" => 100}), "caller", %{"type" => "code_execution_20260120"})

      respond_with([message([call], "tool_use"), message([text("Done.")], "end_turn")])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [grace_period: 10])

      assert_received {:sent, _first}
      assert_received {:sent, second}
      assert [%{"content" => "done in 100 ms"} = result] = last_content(second)
      refute Map.has_key?(result, "status")
    end

    test "max_wait_seconds sets the wait tool's limit" do
      respond_with([message([text("Hi.")], "end_turn")])

      assert {:ok, _turn} = ToolRunner.run(client(), @async_params, async: [max_wait_seconds: 30])

      assert_received {:sent, %{"tools" => tools}}
      assert %{"max_wait_seconds" => 30} = Enum.find(tools, &(&1["name"] == "wait"))
    end

    test "a run with no async tool declares no wait tool" do
      respond_with([message([text("Hi.")], "end_turn")])

      assert {:ok, _turn} = ToolRunner.run(client(), @params)

      assert_received {:sent, %{"tools" => tools}}
      refute Enum.any?(tools, &(&1["name"] == "wait"))
    end

    test "end_calls/1 ends the calls a turn left running" do
      turn = %Turn{
        running: ["toolu_1"],
        messages: [
          Message.user("Run it."),
          %{role: "assistant", content: [tool_use("slow", %{"ms" => 1})]},
          %{
            role: "user",
            content: [Claudex.Tool.result("toolu_1", "Started.", status: "running")]
          }
        ]
      }

      assert %Turn{running: [], messages: messages} = ToolRunner.end_calls(turn)

      assert %{content: [%{tool_use_id: "toolu_1", status: "failed"}]} = List.last(messages)
      assert length(messages) == 3
    end
  end
end
