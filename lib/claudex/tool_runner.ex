defmodule Claudex.ToolRunner do
  @default_max_turns 20
  @async_defaults [
    grace_period: 5_000,
    max_wait_seconds: 600,
    timeout: :timer.minutes(30),
    progress_interval: 10_000
  ]
  @failure_text_max 4096

  @result_blocks [
    Claudex.ContentBlock.Text,
    Claudex.ContentBlock.Image,
    Claudex.ContentBlock.Document,
    Claudex.ContentBlock.SearchResult,
    Claudex.ContentBlock.ToolReference
  ]
  @reserved_stops [
    nil,
    true,
    false,
    :completed,
    :truncated,
    :refusal,
    :unknown,
    :max_turns,
    :cancelled,
    :timeout
  ]

  @moduledoc """
  Runs a tool conversation: send, run whatever Claude asks for, send the
  results back, repeat until it stops asking.

      {:ok, turn} =
        Claudex.ToolRunner.run(client, %{
          model: "claude-opus-5",
          max_tokens: 1024,
          tools: MyApp.Tools,
          messages: [Claudex.Message.user("What is 12 plus 30?")]
        })

      Claudex.Message.text(turn.message)  # the final reply
      turn.messages                       # the whole conversation
      turn.stop                           # :completed | :truncated | :refusal | :max_turns | :cancelled | :timeout

  `params` takes exactly what `Claudex.Messages.create/2` takes, so `:system`,
  `:thinking`, `:tool_choice` and the rest go in the same map. The options
  below are Claudex's own and go in the keyword list after it.

  > #### Tip {: .tip}
  >
  > `tool_choice: %{type: "any"}` makes Claude call a tool every turn, so a reply never ends
  > with `end_turn`. A `finish` tool the caller halts on ends the conversation, as the
  > [arithmetix example](https://github.com/DennisKh/claudex/tree/main/examples/arithmetix) does.
  >
  > Some models reject `"any"` and `"tool"` with a 400, Claude Opus 5.5 among them, and no model
  > takes either with `thinking: %{type: "enabled"}`. The docs'
  > [Forcing tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/define-tools#forcing-tool-use)
  > table lists which. With `"auto"`, the default, Claude decides each turn whether to call a
  > tool, the system prompt steers which, and `@tool %{strict: true}` keeps its inputs to the
  > schema sent. `Claudex.OutputFormat` fixes the shape of a final answer instead. A forced
  > call skips thinking: the reply opens with the tool call.

  A turn the API pauses part-way through a server-side tool loop
  (`stop_reason: "pause_turn"`), or after compacting the conversation
  (`stop_reason: "compaction"`), resumes on its own. The history goes back
  unchanged and the conversation carries on, so a pause costs a turn but does
  not end anything.

  Each request after the first runs in the container the last reply named, so
  code execution keeps its files between turns and a tool called from code
  gets its answer in the run that called it. A `:container` in `params` that
  has no id gets that one. Once a reply lists the container's skills, every
  later request sends the versions it resolved them to, so a skill with no
  version pinned stays on one version for the whole run, and a version
  deleted mid-run fails the request after.

  `stream!/3` hands you one turn at a time instead, so you can watch the
  conversation, log it, or stop it:

      client
      |> Claudex.ToolRunner.stream!(params)
      |> Enum.reduce_while(nil, fn turn, _last ->
        if interesting?(turn), do: {:cont, turn}, else: {:halt, turn}
      end)

  ## Tools decide what they will and won't do

  A tool is the first place to decide that, ahead of any `:before_call` gate.
  A tool that refuses raises `Claudex.Tool.Error`, and Claude sees the
  reason as an error result and adapts — it's an ordinary `@tool` function that
  happens to guard itself:

      @doc "Reads a file from the workspace."
      @tool true
      @spec read_file(String.t()) :: String.t()
      def read_file(path) do
        if not allowed?(path), do: raise(Claudex.Tool.Error, "path is outside the workspace")

        File.read!(path)
      end

  Any other exception becomes an error result too, with the exception type in
  the content, cut to #{@failure_text_max} characters, and the whole message in
  a warning in your logs — a bug in a tool shouldn't read to
  Claude like a policy decision, and shouldn't end the conversation either.

  Whatever a tool returns is the result. Text is sent as-is. A content block
  struct, or a list made only of them, is sent as content, so a tool can hand
  Claude a picture, a PDF, or passages to cite: `Claudex.ContentBlock.Text`,
  `Image`, `Document`, `SearchResult` and `ToolReference`. A list that mixes
  them with anything else is data. `{:content, blocks}` sends `blocks` as
  content, one block or a list, structs or maps alike, and `{:content, text}`
  sends the text. Anything else is encoded with `Jason`, and anything Jason
  can't encode is described instead. A struct sends the fields its
  `Jason.Encoder` exposes. Returning is success; raising is failure. A tool's return value is your own data, so
  it can't double as an error channel.

  `:tools` takes several modules as a list, and their tool names must be
  unique, as `Claudex.Tool.list/1` says.

  ## Async tools

  An async tool is one whose calls Claude doesn't wait for. A slow call is
  answered straight away with a `running` result, and its real result follows
  in a later message, when the call finishes. Meanwhile Claude keeps working:
  it can call other tools and tell the user what's happening. A message from
  the user waits for the run to end. These are the API's
  [async tools](https://platform.claude.com/docs/en/agents-and-tools/tool-use/async-tools).

  They suit a tool whose calls take minutes, such as one that starts a job on
  another system and waits for it to finish. With an ordinary tool, Claude
  gets nothing until the slow call returns, not even the results of quicker
  tools it called at the same time. A tool that returns in seconds is simpler
  left ordinary, since a result sent later costs another request.

      @doc "Exports a customer's orders to a CSV file and returns its URL. An export takes minutes."
      @tool %{async: true}
      @spec export_orders(String.t()) :: String.t()
      def export_orders(customer_id), do: MyApp.Exports.run(customer_id)

  The runner starts each call to it in a process of its own and waits the
  `:async` option's `:grace_period` for it. A call that finishes in that time
  is answered like any other. One still running gets a `running` result, and
  its real result goes out as a late result when it finishes.

  ```mermaid
  sequenceDiagram
      participant Claude
      participant Runner as ToolRunner
      participant Call as Call process
      Claude->>Runner: tool_use
      Runner->>Call: start the call
      Note over Runner,Call: the grace period passes
      Runner->>Claude: tool_result, status "running"
      Claude->>Runner: other tool calls, text, or wait
      Call-->>Runner: the call's outcome
      Runner->>Claude: late tool_result for the same call
      Claude->>Runner: the answer
  ```

  Async tools need a model that has them:
  `Claudex.Model.supports?(model, "async_tools")`. On one without them, every
  request of a run with an async tool is a 400, since each declares the `wait`
  tool, whether or not a call goes async.

  With an async tool, every request also declares the API's `wait` tool, so a
  tool of your own named `wait` raises `ArgumentError`. Claude calls `wait`
  when it has nothing to do until a result arrives. If that's the reply's only
  call and a call is running, the runner holds it until a call finishes or the
  wait's limit passes: the smaller of the `:async` option's `:max_wait_seconds`
  and what Claude asked for. Otherwise it answers at once. The turn's `tool_results` holds the
  answer and any late results.

  Claude can also end its turn while calls run. That turn is handed over at
  once, with the calls in `running`. The runner then waits up to the `:async`
  option's `:timeout` and sends the late results with the next request. If
  none arrives, or the run is cancelled, the run ends with a turn that makes
  no request: its `message` is empty, with no usage, `messages` ends the
  calls, and `stop` is `:timeout` or `:cancelled`.

  A call can report on its work while it runs with
  `Claudex.Tool.send_progress/1`, which the runner sends as `running` late
  results.

  Whenever a run ends calls still running, one that has finished by then
  keeps its real result, and only the rest are stopped.

  A call made from code execution waits for its answer in Claude's code, so it
  runs to the end as before. A call whose process dies, killed or brought down
  by a link, is answered `failed` with the reason. A late result can't carry
  `Claudex.ContentBlock.ToolReference` blocks, so the runner leaves them out of
  one.

  A run that stops while calls are running, by a `:before_call` halt, a
  cancel, `:max_turns`, `:timeout` or a refusal, stops their processes and
  ends each call with a `failed` result, so the history it returns can be
  sent again. On a halted turn those results are in `tool_results`, and
  otherwise in `messages`. A stream stopped early stops the processes too, and
  its last turn can still list calls in `running`, which `end_calls/1` ends.

  A stopped call's process is killed at once, so its tool gets no chance to
  clean up. A program it started, with `System.cmd/3` for example, can keep
  running after the call is reported stopped.

  Calls to async tools start once every call of their reply has been decided
  and its ordinary tools have run. A halt or a cancel before then starts none
  of them, and leaves them out of `tool_results`, so the resumed run asks
  `:before_call` about them again and starts them. A `wait` beside them that had
  nothing to report is left out too, and the resumed run answers it.

  Once a call has been answered `running`, every later request with that
  history needs a model that has async tools, the async tool's own definition
  and the `wait` tool, even after the call has ended. A run with the same
  `:tools` declares `wait` itself. `Claudex.Messages.create/2` needs its entry
  in `:tools`:

      tools: [MyApp.Tools, %{type: "wait_20261101", name: "wait"}]

  A late result can arrive long after its call, beside other tools' output,
  and Claude sometimes takes text in that output for the result. A step that
  needs an approval checks for it in the tool's own code, as
  [Handle async tool output safely](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-async-tool-output-safely)
  describes.

  ## Options

    * `:max_turns` - how many turns the conversation may take before giving
      up, defaulting to #{@default_max_turns}. Tool rounds and resumed pauses
      both count, and so does the resumed turn of a run given `:tool_results`,
      though it makes no request. A request made only because progress from an
      async tool ended a wait doesn't count. The last turn then carries
      `stop: :max_turns`.
    * `:before_call` - a function run on each `Claudex.ContentBlock.ToolUse`
      before the tool does, returning `:ok`, `{:deny, reason}` or
      `{:halt, stop}`. A call whose input didn't parse is answered as an
      error without it, as `Claudex.ContentBlock.ToolUse` describes
    * `:tool_results` - the `tool_results` of a halted turn, to carry on from
      the history it left. See "Approving a tool call".
    * `:on_event` - a function run on each `Claudex.Stream.Event` as it
      arrives, for showing a reply while it is still being written
    * `:cancel_ref` - tags every request the loop makes, so a
      `Claudex.Stream.Handle` carrying the same reference stops the
      conversation: the request in flight, or the next one when it arrives
      between requests. `stream_to/3` sets it itself.
    * `:async` - settings for async tools, used only by a run with an
      `async: true` tool. See "Async tools".
      * `:grace_period` - how long, in milliseconds, a call gets to finish
        before it's answered `running`. Defaults to #{@async_defaults[:grace_period]}.
      * `:max_wait_seconds` - the longest one `wait` can be held, which
        Claude is told in the `wait` tool. It takes 1 to 86400, and defaults
        to #{@async_defaults[:max_wait_seconds]}.
      * `:timeout` - how long, in milliseconds, the runner waits for a result
        after Claude ends its turn with calls running. Past it, the calls are
        ended and the run stops with `:timeout`. Defaults to
        #{@async_defaults[:timeout]}, 30 minutes.
      * `:progress_interval` - how long, in milliseconds, a wait of the
        runner's lasts at least before progress ends it, so progress costs a
        request at most that often, however many calls send it. Progress that
        arrives sooner goes out once the interval passes, or with a request
        that happens anyway. Defaults to #{@async_defaults[:progress_interval]}.
    * `:session` - names the conversation for tracing, as `session.id` on its
      span. Without one the trace stands alone, which is right for a conversation
      that belongs to nothing larger. See `Claudex.Tracing`.

  ## Approving a tool call

  `:before_call` is where a call gets gated — a confirmation prompt, an
  allowlist, a human clicking approve. It runs per call, before dispatch:

      Claudex.ToolRunner.run(client, params,
        before_call: fn %Claudex.ContentBlock.ToolUse{name: name, input: input} ->
          if MyApp.Approvals.granted?(name, input) do
            :ok
          else
            {:deny, "The user declined this tool call."}
          end
        end
      )

  A denial sends `reason` back as a `tool_result` with `is_error: true` and the
  conversation carries on, so Claude can explain itself or try another way. The
  tool is never called, so nothing it would have done happens.

  `{:halt, stop}` ends the run instead, with `stop` as the turn's `stop`, an
  atom of your own. The tool is not called, nor is any call after it, nor a
  call to an async tool before it. The results of the other calls before it
  are in `tool_results`, along with the answer to any call whose input didn't
  parse. They stay off
  `messages`, which ends with Claude's reply, because the API answers every
  call of a reply in one message and a partial one cannot be sent. That is how
  an approval outlives the process holding the run:

      {:ok, turn} =
        Claudex.ToolRunner.run(client, params,
          before_call: fn tool_use ->
            case MyApp.Approvals.decision(tool_use) do
              :granted -> :ok
              :pending -> {:halt, :awaiting_approval}
            end
          end
        )

      # store turn.messages, turn.tool_results and turn.container;
      # later, once a human has approved:
      params = Map.merge(params, %{messages: messages, container: container})

      {:ok, turn} =
        Claudex.ToolRunner.run(client, params,
          tool_results: tool_results,
          before_call: &MyApp.Approvals.check/1
        )

  In a run with async tools, the unanswered calls of a halted or cancelled turn
  can include a `wait`. It never needs a decision: the runner doesn't ask
  `:before_call` about it, and the resumed run answers it.

  `:tool_results` answers the calls at the end of the history. A call with a
  result in it is answered with that result and does not run again, and
  `:before_call` is not asked about it. Every other call goes through
  `:before_call` and runs as usual, including a call to an async tool approved
  before the halt, so an approval has to hold until its call has a result. A
  run can halt again, and its
  `tool_results` then hold every call answered so far. It raises
  `ArgumentError` for a history that does not end in tool calls, or for a
  result whose call is not in that reply.

  The container the run was in is not part of the history, so a run that used
  code execution goes on in it only when `:container` names it again, as the
  halted turn's `container`. Without it, the resumed run starts in a new
  container, without the files it wrote or the code that was waiting on the
  halted call. `turn.container` carries the skills on the versions the halted
  run resolved, so the resumed one runs the same.

  Without `:tool_results`, a history is only ever sent to the API, and a
  history ending in calls nobody answered is refused there. A `:refusal`,
  `:truncated` or `:unknown` reply that asked for tools, or one that asked for
  tools before a cancel cut it off, is left off `messages`, so passing that
  history back asks Claude again.

  A run given `:tool_results` yields the resumed turn first, at `index: 1`,
  and every turn after it made a request. The resumed turn makes none, so its
  `message` carries no id, model or `stop_reason`, its usage is all zeros, and
  `:on_event` sees nothing for it. `:max_turns` counts from one again, starting
  with it.

  The function is called in the process enumerating the stream, so it can block
  — waiting on a `GenServer.call` for a decision from a UI, say.

  ## Watching a reply arrive

  Every request the loop makes is a streaming one, so `:on_event` sees each
  `Claudex.Stream.Event` as it lands, on every turn:

      Claudex.ToolRunner.run(client, params,
        on_event: fn
          %Claudex.Stream.Event.ContentBlockDelta{delta: {:text, chunk}} ->
            IO.write(chunk)

          _event ->
            :ok
        end
      )

  It runs in the process driving the loop, one event at a time, and the next
  event is only read once it returns. A callback that forwards deltas to a web
  page streams tokens there, but the turn still ends if the process driving the
  loop stops.

  ## Running the loop somewhere else

  The loop blocks the process it runs in, so a LiveView or a GenServer hands it
  to `stream_to/3`, which runs it in a linked process and sends back each event
  as it arrives and each turn as it completes:

      {:ok, handle} =
        Claudex.ToolRunner.stream_to(client, %{
          model: "claude-opus-5",
          max_tokens: 1024,
          tools: MyApp.Tools,
          messages: [Claudex.Message.user("What is 12 plus 30?")]
        })

      def handle_info({:claudex, ref, {:event, event}}, %{assigns: %{ref: ref}} = socket)
      def handle_info({:claudex, ref, {:turn, turn}}, %{assigns: %{ref: ref}} = socket)
      def handle_info({:claudex, _stale, _message}, socket), do: {:noreply, socket}

  Matching the handle's `ref` keeps a reply from a conversation the user has
  left out of the one on screen, and `Claudex.Stream.cancel/1` on that handle
  stops the request in flight.

  The conversation ends with that process, so `:before_call` fits a decision
  the user makes now. One that arrives in a later request needs storing, and
  the loop re-entered from there.
  """

  require Logger

  alias Claudex.{Client, ContentBlock, Error, Message, Messages, Tool, Tracing, Usage}
  alias Claudex.ContentBlock.ToolUse
  alias Claudex.Stream.{Accumulator, Event, Forwarder, Handle}
  alias Claudex.Tool.CallError
  alias Claudex.ToolRunner.{Async, Turn}
  alias Claudex.Tracing.Attributes

  @typedoc """
  An option for `run/3`, `stream!/3` and `stream_to/3`, each described under
  "Options" in `Claudex.ToolRunner`.
  """
  @type option ::
          {:max_turns, pos_integer()}
          | {:before_call, (ToolUse.t() -> :ok | {:deny, String.t()} | {:halt, atom()})}
          | {:on_event, (Event.t() -> any())}
          | {:tool_results, [map()]}
          | {:async, [async_option()]}
          | Tracing.session_option()

  @typedoc "A setting of the `:async` option, described under \"Options\"."
  @type async_option ::
          {:grace_period, non_neg_integer()}
          | {:max_wait_seconds, 1..86_400}
          | {:timeout, timeout()}
          | {:progress_interval, non_neg_integer()}

  @typedoc """
  An option for `run/3` and `stream!/3`: any `t:option/0`, plus the reference
  that cancels the request in flight.
  """
  @type loop_option :: option() | {:cancel_ref, reference()}

  @typedoc """
  An option for `stream_to/3`: any `t:option/0`, plus the ones that say where
  its messages go. It sets its own `:cancel_ref` from the handle it returns.
  """
  @type stream_to_option ::
          option()
          | {:to, pid()}
          | {:ref, reference()}
          | {:monitor, boolean()}
          | {:every, pos_integer()}

  @doc """
  Runs the conversation until Claude stops asking for tools, returning the last
  turn.

      {:ok, %Turn{message: message, messages: history, stop: :completed}} =
        Claudex.ToolRunner.run(client, params)

  `params` takes exactly what `Claudex.Messages.create/2` takes; `opts` are
  the runner's own, listed in `Claudex.ToolRunner`.

  It returns a `Claudex.ToolRunner.Turn`, the same thing `stream!/3` yields.
  `message` is the last reply, `messages` the whole conversation, and `stop`
  says why it ended, as `Claudex.ToolRunner.Turn` lists.
  A conversation that ran out of turns is `{:ok, turn}` like any other, and
  reads as a finished one everywhere except `stop`.

  A conversation that ran tools or paused says part of what it has to say
  before each of those, so `message` carries the last stretch of the reply
  rather than all of it. `messages` holds the rest.

  Returns `{:error, %Claudex.Error{}}` if a request fails.
  """
  @spec run(Client.t(), map() | keyword()) :: {:ok, Turn.t()} | {:error, Error.t()}
  @spec run(Client.t(), map() | keyword(), [loop_option()]) ::
          {:ok, Turn.t()} | {:error, Error.t()}
  def run(%Client{} = client, params, opts \\ []) do
    client
    |> stream!(params, opts)
    |> Enum.reduce(nil, fn turn, _last -> turn end)
    |> case do
      %Turn{stop: nil} = turn -> {:ok, %{turn | stop: :cancelled}}
      %Turn{} = turn -> {:ok, turn}
      nil -> {:error, %Error{type: :bad_request, message: "no turns ran"}}
    end
  rescue
    error in Error -> {:error, error}
  end

  @doc """
  Returns a lazy stream of `Claudex.ToolRunner.Turn` structs, one per reply.

  `params` takes exactly what `Claudex.Messages.create/2` takes, except
  `:compaction`, which raises `ArgumentError`: a compaction request returns a
  summary instead of an answer, so every request in the loop would compact
  again. `opts` are the runner's own, listed in `Claudex.ToolRunner`.

  Nothing happens until you enumerate it. Whatever tools a turn runs have run
  by the time you see that turn, so halting stops the conversation rather than
  cancelling work — a tool that shouldn't run guards itself instead. A call to
  an async tool can still be running when its turn arrives, and halting stops
  that one.

  Each turn carries the usage of its own request, so a run's token counts are
  the sum over the stream:

      client
      |> Claudex.ToolRunner.stream!(params)
      |> Enum.reduce(%{input: 0, output: 0}, fn turn, total ->
        %{
          input: total.input + turn.message.usage.input_tokens,
          output: total.output + turn.message.usage.output_tokens
        }
      end)

  Those are the requested model's counts. A compaction or advisor step is left
  out of them and listed in the turn's `usage.iterations`.

  `Claudex.Usage.merge/2` is not that sum. It folds the two halves of one
  streamed reply and replaces field by field, so reducing turns with it reports
  the last request's counts as if they were the total.

  `Enum.reduce_while/3` drives a state machine, and stopping the reduce stops
  the conversation:

      client
      |> Claudex.ToolRunner.stream!(params, before_call: &MyApp.Session.approve/1)
      |> Enum.reduce_while(MyApp.Session.new(), fn turn, session ->
        case MyApp.Session.apply_turn(session, turn) do
          {:continue, session} -> {:cont, session}
          {:finished, session} -> {:halt, session}
        end
      end)

  `run/3` is this reduce keeping only the last turn, so anything a run has to
  add up belongs here instead.

  A cancel sent with `:cancel_ref` stops the request in flight. The turn it
  interrupts arrives with `stop: :cancelled` and its tool calls unrun, and the
  stream ends there. A cancel that arrives after the reply lets the tool
  already running finish and starts no other, and the turn arrives with
  `stop: :cancelled`, as `Claudex.ToolRunner.Turn` describes. One that
  arrives after a turn was handed over ends the stream on that turn as it was,
  or, when that turn left calls to async tools running, with one more turn
  that has an empty `message` and ends them.
  Either way no request follows. A cancel before the first reply has started
  raises, unless the run resumes with `:tool_results`, whose first turn needs
  no reply.

  Enumerating raises `Claudex.Error` if a request fails.
  """
  @spec stream!(Client.t(), map() | keyword()) :: Enumerable.t()
  @spec stream!(Client.t(), map() | keyword(), [loop_option()]) :: Enumerable.t()
  def stream!(%Client{} = client, params, opts \\ []) do
    params = params |> Map.new() |> Messages.normalize_container()
    reject_compaction!(params)
    registry = Tool.registry(params[:tools])
    async = Tool.async_tool_names(params[:tools])
    async_options = async_options!(opts)

    config = %{
      client: client,
      params: with_wait_tool(params, async, registry, async_options[:max_wait_seconds]),
      registry: registry,
      async: async,
      waits: MapSet.size(async) > 0,
      grace_period: async_options[:grace_period],
      max_wait_seconds: async_options[:max_wait_seconds],
      async_timeout: async_options[:timeout],
      progress_interval: async_options[:progress_interval],
      max_turns: Keyword.get(opts, :max_turns, @default_max_turns),
      progress_rounds: 0,
      before_call: Keyword.get(opts, :before_call),
      on_event: Keyword.get(opts, :on_event, &ignore/1),
      cancel_ref: Keyword.get_lazy(opts, :cancel_ref, &make_ref/0),
      forwarded: Keyword.get(opts, :forwarded, false),
      session: Keyword.get(opts, :session),
      task_supervisor: nil
    }

    history = Message.append([], params[:messages] || [])

    Stream.resource(
      fn ->
        {with_task_supervisor(config), first_turn(history, Keyword.get(opts, :tool_results))}
      end,
      fn
        {_config, :done} = done ->
          {:halt, done}

        {config, state} ->
          {turn, next} = next_turn(config, state)
          {[turn], next}
      end,
      &stop_running/1
    )
    |> Stream.map(&emit_turn/1)
    |> traced(config)
  end

  @doc """
  Ends the calls to async tools a turn left running. Returns the turn with a
  `failed` result for each in `messages`, and `running` empty. A turn with no
  calls running comes back unchanged.

  A run ends its own calls whenever it stops. A turn from a stream you stopped
  early can still list calls in `running`, whose processes the stop shut
  down, and its history needs them ended before it goes back to the API. See
  "Async tools".
  """
  @spec end_calls(Turn.t()) :: Turn.t()
  def end_calls(%Turn{running: []} = turn), do: turn

  def end_calls(%Turn{running: running} = turn) do
    %{turn | messages: Async.stop(turn.messages, running), running: []}
  end

  @doc false
  @deprecated "Use stream!/3 instead"
  @spec stream(Client.t(), map() | keyword()) :: Enumerable.t()
  @spec stream(Client.t(), map() | keyword(), [loop_option()]) :: Enumerable.t()
  def stream(%Client{} = client, params, opts \\ []), do: stream!(client, params, opts)

  @doc """
  Runs the conversation in its own process and returns straight away,
  delivering each turn to a mailbox.

      {:ok, handle} =
        Claudex.ToolRunner.stream_to(client, %{
          model: "claude-opus-5",
          max_tokens: 1024,
          tools: MyApp.Tools,
          messages: [Claudex.Message.user("What is 12 plus 30?")]
        })

      def handle_info({:claudex, ref, {:event, event}}, %{assigns: %{ref: ref}} = socket)
      def handle_info({:claudex, ref, {:turn, turn}}, %{assigns: %{ref: ref}} = socket)

  `:monitor` says whether the conversation belongs to the reader or to you:

      # independent of whoever is reading: a reader that restarts picks it up
      {:ok, handle} = Claudex.ToolRunner.stream_to(client, params, to: reader)

      # run on the reader's behalf: no reader - nothing to finish
      {:ok, handle} = Claudex.ToolRunner.stream_to(client, params, to: reader, monitor: true)

  `params` takes exactly what `Claudex.Messages.create/2` takes, so `:system`,
  `:thinking` and the rest go in that same map; `opts` are the runner's own,
  listed in `Claudex.ToolRunner`.

  Returns `{:ok, handle}`, a `Claudex.Stream.Handle` carrying the `ref` every
  message is tagged with, and then sends:

    * `{:claudex, ref, {:event, event}}` for each `Claudex.Stream.Event`, on
      every turn, or `{:claudex, ref, {:events, [event]}}` when `:every` is set
    * `{:claudex, ref, {:turn, turn}}` as each `Claudex.ToolRunner.Turn`
      completes, with the tools it ran
    * `{:claudex, ref, :done}` when the conversation ends
    * `{:claudex, ref, {:error, %Claudex.Error{}}}` if a request fails
    * `{:claudex, ref, :cancelled}` after `Claudex.Stream.cancel/1`, in place
      of `:done`

  A failed request arrives as an `{:error, error}` message, a missing `:model`
  or `:max_tokens` included, so there is nothing to match on the return. An
  `:every` that is not a positive integer raises `ArgumentError`.

  `:to`, `:ref`, `:monitor` and `:every` work as they do on
  `Claudex.Messages.stream_to/3`: where the messages go, what tags them,
  whether the conversation ends with them, and how long to batch events over.
  A turn is never batched: it goes out after the events before it, which a
  window still open sends first. Every other option is the runner's own,
  listed in `Claudex.ToolRunner`, and an `:on_event` of your own still runs
  with the event forwarded either way.

  The forwarding process stops when the caller exits, normally or not, and it
  is also where `:before_call` runs. A gate that asks another process for a
  decision blocks the forwarder rather than the caller, which is the point;
  send that process a message and wait for its answer rather than calling into
  one that is waiting on you.

  The process being delivered to is not linked, so the conversation carries on
  when it goes away, and you decide what that means: keep the handle and call
  `Claudex.Stream.cancel/1` when the run is no longer wanted. That suits a
  reader whose disappearance says nothing about the work, a view that
  reconnects or a consumer its supervisor restarts.

  `monitor: true` stops the conversation as soon as that process goes away,
  cancelling the request in flight the way `Claudex.Stream.cancel/1` does, so
  a run nobody is left to read stops costing tokens. It stops silently: the
  process the messages were for is the one that has gone. A caller that needs
  to know monitors the handle's `pid`.

  `Claudex.Stream.cancel/1` stops the request in flight, so a reply being
  written stops part-way and the tool calls it had got as far as asking for
  are not run. A tool already running is not interrupted, and the calls after
  it don't start. Either way the turn arrives with `stop: :cancelled`, as
  `stream!/3` yields it, and then `:cancelled`. A cancel that lands before the
  reply's first event sends only `:cancelled`, unless the turn before it left
  calls to async tools running: a turn that ends them then comes first. One
  that lands after the last turn finished leaves that turn's `stop` as it was.
  """
  @spec stream_to(Client.t(), map() | keyword()) :: {:ok, Handle.t()}
  @spec stream_to(Client.t(), map() | keyword(), [stream_to_option()]) :: {:ok, Handle.t()}
  def stream_to(%Client{} = client, params, opts \\ []) do
    {forwarder_opts, runner_opts} = Keyword.split(opts, [:to, :ref, :monitor, :every])

    Forwarder.start(forwarder_opts, fn sink ->
      client
      |> stream!(params, forwarding(runner_opts, sink))
      |> Enum.each(&Forwarder.deliver(sink, {:turn, &1}))

      :running
    end)
  end

  # One span around the whole conversation, so every turn, request and tool
  # call of a run lands in a single trace.
  defp traced(turns, config) do
    start = fn ->
      span =
        Tracing.start_conversation(config.params,
          max_turns: config.max_turns,
          session: config.session
        )

      {span, nil}
    end

    Stream.transform(
      turns,
      start,
      fn
        {:cancelled, _turns}, {span, nil} ->
          {[], {span, :cancelled}}

        {:cancelled, _turns}, {span, last} ->
          {[], {span, %{last | stop: :cancelled}}}

        turn, {span, _previous} ->
          {[turn], {span, turn}}
      end,
      &started!/1,
      fn {span, last} -> finish_conversation(span, last) end
    )
  end

  defp started!({_span, :cancelled}) do
    raise Error.stream_error("the request was cancelled before the reply started")
  end

  defp started!(state), do: {[], state}

  defp finish_conversation(span, :cancelled), do: Tracing.end_conversation(span, nil, :cancelled)

  defp finish_conversation(span, %Turn{message: message, stop: stop}) when is_atom(stop) do
    Tracing.end_conversation(span, message, stop)
  end

  defp finish_conversation(span, nil) do
    Tracing.set_error(span, "the conversation ended before a turn finished it")
    Tracing.end_conversation(span)
  end

  defp forwarding(opts, sink) do
    on_event = Keyword.get(opts, :on_event, &ignore/1)

    opts
    |> Keyword.put(:cancel_ref, sink.ref)
    |> Keyword.put(:forwarded, true)
    |> Keyword.put(:on_event, fn event ->
      on_event.(event)
      Forwarder.deliver(sink, {:event, event})
    end)
  end

  defp emit_turn(%Turn{} = turn) do
    :telemetry.execute(
      [:claudex, :tool_runner, :turn],
      %{tool_calls: length(turn.tool_uses)},
      %{index: turn.index}
    )

    if turn.stop do
      :telemetry.execute([:claudex, :tool_runner, :stop], %{turns: turn.index}, %{stop: turn.stop})
    end

    turn
  end

  defp emit_turn({:cancelled, turns} = cancelled) do
    :telemetry.execute([:claudex, :tool_runner, :stop], %{turns: turns}, %{stop: :cancelled})

    cancelled
  end

  defp first_turn(history, nil), do: {history, 1, %{}}
  defp first_turn(history, results), do: {:resume, history, results}

  defp stop_running({config, state}) do
    state |> running_in() |> Async.shutdown()
    Async.stop_supervisor(config.task_supervisor)
  end

  defp running_in({_history, index, running}) when is_integer(index), do: running
  defp running_in({:await, _turn, running}), do: running
  defp running_in(_state), do: %{}

  defp with_task_supervisor(%{waits: true} = config),
    do: %{config | task_supervisor: Async.start_supervisor()}

  defp with_task_supervisor(config), do: config

  defp async_options!(opts) do
    opts
    |> Keyword.get(:async, [])
    |> Keyword.validate!(@async_defaults)
    |> check_max_wait_seconds!()
  end

  defp check_max_wait_seconds!(async_options) do
    case async_options[:max_wait_seconds] do
      seconds when is_integer(seconds) and seconds in 1..86_400 ->
        async_options

      other ->
        raise ArgumentError,
              "the :async option's :max_wait_seconds must be an integer from 1 to 86400, " <>
                "got: #{inspect(other)}"
    end
  end

  defp with_wait_tool(params, async, registry, max_wait_seconds) do
    cond do
      MapSet.size(async) == 0 ->
        params

      Map.has_key?(registry, "wait") ->
        raise ArgumentError,
              "a tool named \"wait\" can't sit beside an async tool: the runner declares the " <>
                "API's wait tool, which takes that name"

      true ->
        Map.update!(params, :tools, &(List.wrap(&1) ++ [Async.wait_tool(max_wait_seconds)]))
    end
  end

  defp next_turn(config, {:resume, _history, _results} = state) do
    config |> take_turn(state) |> continue(config, 1)
  end

  defp next_turn(config, {:await, turn, running}) do
    sendable = Async.sendable(turn.messages, running)

    case Async.await(
           running,
           config.async_timeout,
           config.cancel_ref,
           sendable,
           config.progress_interval
         ) do
      {:results, late, running} ->
        config = if progress_only?(late), do: progress_round(config), else: config
        send_late(config, Async.place(turn.messages, late), turn.index + 1, running)

      {:timeout, running} ->
        close(config, turn.messages, turn.index + 1, :timeout, running)

      {:cancelled, running} ->
        take_cancel(config)
        close(config, turn.messages, turn.index + 1, :cancelled, running)
    end
  end

  defp next_turn(config, {history, index, running} = state) do
    if index > 1 and take_cancel(config),
      do: cancelled_after(config, index, history, running),
      else: config |> take_turn(state) |> continue(config, index)
  end

  # No turn has been handed over with these late results in it, so a cancel
  # before the reply needs a closing turn even when no call is left running.
  defp send_late(config, history, index, running) do
    case take_turn(config, {history, index, running}) do
      {:cancelled, history, running} -> close(config, history, index, :cancelled, running)
      taken -> continue(taken, config, index)
    end
  end

  defp continue({:cancelled, history, running}, config, index),
    do: cancelled_after(config, index, history, running)

  defp continue({turn, {:progress_round, next}}, config, index),
    do: continue({turn, next}, progress_round(config), index)

  defp continue({turn, next}, config, _index) do
    config = in_container(config, turn.message)

    {%{turn | container: config.params[:container]}, {config, next}}
  end

  defp cancelled_after(config, index, _history, running) when map_size(running) == 0,
    do: {{:cancelled, index - 1}, {config, :done}}

  defp cancelled_after(config, index, history, running),
    do: close(config, history, index, :cancelled, running)

  # A turn of its own, since handing the waiting turn over again would count
  # its usage twice.
  defp close(config, messages, index, stop, running) do
    turn = %Turn{
      message: rebuild([]),
      index: index,
      stop: stop,
      container: config.params[:container],
      messages: end_running(messages, running)
    }

    {turn, {config, :done}}
  end

  defp take_turn(config, {:resume, history, results}) do
    Tracing.span(fn -> Attributes.turn(1) end, fn _span ->
      resume_turn(config, history, results)
    end)
  end

  defp take_turn(config, {history, index, running}) do
    Tracing.span(fn -> Attributes.turn(index) end, fn _span ->
      run_turn(config, history, index, running)
    end)
  end

  defp in_container(config, %Message{container: %{"id" => id} = container}) do
    %{
      config
      | params: Map.update(config.params, :container, id, &next_container(&1, container))
    }
  end

  defp in_container(config, _message), do: config

  defp next_container(_given, %{"skills" => [_skill | _rest]} = container) do
    Map.take(container, ["id", "skills"])
  end

  defp next_container(nil, %{"id" => id}), do: id

  defp next_container(%{id: pinned} = given, _container) when is_binary(pinned), do: given
  defp next_container(%{"id" => pinned} = given, _container) when is_binary(pinned), do: given
  defp next_container(%{} = given, %{"id" => id}), do: Map.put(given, :id, id)
  defp next_container(pinned, _container), do: pinned

  defp run_turn(config, history, index, running) do
    case request(config, history) do
      {:ok, message} ->
        resolve_turn(
          config,
          %Turn{message: message, index: index, tool_uses: Message.tool_uses(message)},
          history,
          running
        )

      :cancelled ->
        {:cancelled, history, running}
    end
  end

  # A stream cut off before message_delta, cancelled or not, carries no stop_reason
  defp resolve_turn(config, %Turn{message: %Message{stop_reason: nil}} = turn, history, running) do
    stop = if take_cancel(config), do: :cancelled, else: :truncated
    stop_without_running(turn, history, stop, running)
  end

  defp resolve_turn(config, %Turn{} = turn, history, running) do
    case Message.stop(turn.message) do
      stop when stop in [:refusal, :truncated, :unknown] ->
        stop_without_running(turn, history, stop, running)

      stop when stop in [:paused, :compacted] and turn.tool_uses == [] ->
        advance(config, with_reply(turn, history), running)

      _other when turn.tool_uses != [] ->
        answer(config, with_reply(turn, history), %{}, running)

      _other when map_size(running) > 0 ->
        hand_over(config, keeping_reply(turn, history), running)

      _other ->
        {%{with_reply(turn, history) | stop: :completed}, :done}
    end
  end

  defp with_reply(turn, history), do: %{turn | messages: Message.append(history, turn.message)}

  # The async tools docs leave an empty reply out of the history, since the API
  # otherwise lets Claude call wait without reporting the result that follows.
  defp keeping_reply(%Turn{message: %Message{content: []}} = turn, history),
    do: %{turn | messages: history}

  defp keeping_reply(turn, history), do: with_reply(turn, history)

  defp stop_without_running(%Turn{tool_uses: []} = turn, history, stop, running)
       when map_size(running) > 0 do
    finish(%{keeping_reply(turn, history) | stop: stop}, running)
  end

  defp stop_without_running(%Turn{tool_uses: []} = turn, history, stop, running) do
    finish(%{with_reply(turn, history) | stop: stop}, running)
  end

  defp stop_without_running(turn, history, stop, running) do
    finish(%{turn | stop: stop, messages: history}, running)
  end

  # Handed over before the wait, since what Claude said is often for the user.
  defp hand_over(config, turn, running) do
    cond do
      take_cancel(config) -> finish(%{turn | stop: :cancelled}, running)
      out_of_turns?(config, turn.index) -> finish(%{turn | stop: :max_turns}, running)
      true -> {%{turn | running: running_ids(running)}, {:await, turn, running}}
    end
  end

  defp finish(turn, running) when map_size(running) == 0,
    do: {%{turn | running: []}, :done}

  defp finish(turn, running) do
    waits = for %ToolUse{name: "wait", id: id} <- turn.tool_uses, do: id
    messages = turn.messages |> end_running(running) |> Async.result_arrived(waits)

    {%{turn | messages: messages, running: []}, :done}
  end

  defp end_running(messages, running) do
    {late, left} = Async.ready(running)

    Async.place(messages, late ++ Async.end_calls(left))
  end

  defp running_ids(running), do: running |> Map.keys() |> Enum.sort()

  defp resume_turn(config, history, results) do
    message = trailing_reply!(history)
    tool_uses = Message.tool_uses(message)
    {answered, carried} = answered!(results, tool_uses, history)

    answer(
      config,
      %Turn{message: message, index: 1, tool_uses: tool_uses, messages: history},
      answered,
      %{},
      carried
    )
  end

  defp reject_compaction!(%{compaction: compaction}) when not is_nil(compaction) do
    raise ArgumentError,
          "`:compaction` can't be set on a tool runner: a compaction request returns a summary " <>
            "instead of an answer, so every request in the loop would compact again"
  end

  defp reject_compaction!(_params), do: :ok

  defp trailing_reply!(history) do
    with %{} = last <- List.last(history),
         "assistant" <- field(last, :role),
         content when is_list(content) <- field(last, :content),
         message = rebuild(content),
         [_call | _rest] <- Message.tool_uses(message) do
      message
    else
      _no_calls ->
        raise ArgumentError,
              ":tool_results needs a history that ends in Claude's reply asking for the tools it answers"
    end
  end

  # A resumed turn makes no request, so it has no id or model and used no tokens.
  defp rebuild(content) do
    %Message{
      role: "assistant",
      content: Enum.map(content, &block/1),
      usage: %Usage{
        raw: %{},
        input_tokens: 0,
        output_tokens: 0,
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 0
      }
    }
  end

  defp block(%{"type" => _type} = raw), do: ContentBlock.decode(raw)

  defp block(%{} = raw) do
    raw |> Map.new(fn {key, value} -> {to_string(key), value} end) |> ContentBlock.decode()
  end

  # A halted turn's `tool_results` can also end async calls made before its
  # reply.
  defp answered!(results, tool_uses, history) do
    ids = MapSet.new(tool_uses, & &1.id)
    open = Async.open(history)

    {answers, carried} = Enum.split_with(results, &MapSet.member?(ids, field(&1, :tool_use_id)))

    for result <- carried, not MapSet.member?(open, field(result, :tool_use_id)) do
      raise ArgumentError,
            ":tool_results holds a result for #{inspect(field(result, :tool_use_id))}, which is " <>
              "neither a call in the reply it resumes nor a call still running"
    end

    for result <- carried, field(result, :status) == "running" do
      raise ArgumentError,
            ":tool_results holds a running result for #{inspect(field(result, :tool_use_id))}, " <>
              "which no call of this run would finish"
    end

    covered = MapSet.new(carried, &field(&1, :tool_use_id))
    uncovered = open |> MapSet.difference(covered) |> Enum.sort()

    {Map.new(answers, &{field(&1, :tool_use_id), &1}),
     carried ++ Enum.map(uncovered, &Async.stopped_result/1)}
  end

  # A stored history or result comes back from JSON with string keys.
  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  # Async calls start once every call of the reply has been decided, so a
  # `:before_call` that raises leaves none of them running, and a halt or a
  # cancel starts none only to stop it.
  defp answer(config, turn, answered, running, carried \\ []) do
    with {:ok, outcomes} <- run_tools(turn.tool_uses, answered, config),
         {:ok, outcomes} <- start_unless_cancelled(outcomes, config) do
      answered_turn(config, turn, outcomes, running, carried)
    else
      {:halted, stop, outcomes} -> halted_turn(turn, stop, outcomes, running, carried)
    end
  end

  defp start_unless_cancelled(outcomes, config) do
    if Enum.any?(outcomes, &match?({:pending, _, _}, &1)) and take_cancel(config),
      do: {:halted, :cancelled, outcomes},
      else: {:ok, start_pending(outcomes, config)}
  end

  defp start_pending(outcomes, config) do
    Enum.map(outcomes, fn
      {:pending, tool_use, build_result} ->
        {:started, Async.start(config.task_supervisor, tool_use, build_result)}

      outcome ->
        outcome
    end)
  end

  defp answered_turn(config, turn, outcomes, running, carried) do
    {first, started} = Async.settle(started(outcomes), config.grace_period)

    wait =
      Enum.find_value(outcomes, fn outcome -> match?({:wait, _}, outcome) && elem(outcome, 1) end)

    {late, running, seconds, ended} =
      if not out_of_turns?(config, turn.index) and holdable?(outcomes, turn.message, running),
        do: hold(config, turn, wait, running),
        else: answer_now(turn, running)

    running = Map.merge(running, started)

    results =
      Enum.map(outcomes, fn
        {:result, result} -> result
        {:started, {tool_use, _call}} -> Map.fetch!(first, tool_use.id)
        {:wait, tool_use} when ended == :cancelled -> Async.wait_ended(tool_use)
        {:wait, tool_use} -> Async.wait_answer(tool_use, late, running, seconds)
      end)

    sent = results ++ carried ++ late

    turn = %{
      turn
      | tool_results: sent,
        messages: Message.append(turn.messages, Message.tool_results(sent))
    }

    cond do
      ended == :cancelled -> finish(%{turn | stop: :cancelled}, running)
      ended == :news and progress_only?(late) -> progress_round(config, turn, running)
      true -> advance(config, turn, running)
    end
  end

  # The async tools docs hold a wait only when it's the reply's one call and a
  # call is running.
  defp holdable?([{:wait, _wait}], message, running),
    do: map_size(running) > 0 and not unfinished_server_call?(message)

  defp holdable?(_outcomes, _message, _running), do: false

  defp unfinished_server_call?(%Message{content: content}) do
    answered = for %{tool_use_id: id} <- content, into: MapSet.new(), do: id

    Enum.any?(content, fn
      %ContentBlock.ServerToolUse{id: id} -> not MapSet.member?(answered, id)
      %ContentBlock.MCPToolUse{id: id} -> not MapSet.member?(answered, id)
      _block -> false
    end)
  end

  defp answer_now(turn, running) do
    {late, running} = Async.collect(running, Async.sendable(turn.messages, running))

    {late, running, 0, :not_held}
  end

  # Says how the hold ended, since only progress that ended a wait makes a
  # request Claude didn't ask for.
  defp hold(config, turn, wait, running) do
    started_at = System.monotonic_time(:millisecond)
    timeout = Async.hold_timeout(wait, config.max_wait_seconds)
    held = fn -> div(System.monotonic_time(:millisecond) - started_at, 1000) end
    sendable = Async.sendable(turn.messages, running)

    case Async.await(running, timeout, config.cancel_ref, sendable, config.progress_interval) do
      {:results, late, running} ->
        {late, running, held.(), :news}

      {:timeout, running} ->
        {late, running} = Async.collect(running, sendable)
        {late, running, held.(), :ran_out}

      {:cancelled, running} ->
        take_cancel(config)
        {[], running, 0, :cancelled}
    end
  end

  # Calls to async tools not started yet are left for a resumed run, and so is
  # a wait with nothing to report, which may be waiting for one of them.
  defp halted_turn(turn, stop, outcomes, running, carried) do
    {late, left} = Async.ready(running)
    stopped = late ++ Async.end_calls(left)

    results =
      Enum.flat_map(outcomes, fn
        {:result, result} -> [result]
        {:pending, _tool_use, _build_result} -> []
        {:wait, _tool_use} when stopped == [] -> []
        {:wait, tool_use} -> [Async.wait_answer(tool_use, stopped, %{}, 0)]
      end)

    {%{turn | stop: stop, tool_results: results ++ carried ++ stopped, running: []}, :done}
  end

  defp started(outcomes), do: for({:started, started} <- outcomes, do: started)

  defp run_tools(tool_uses, answered, config) do
    invalid = invalid_answers(tool_uses, answered)
    answered = Map.merge(invalid, answered)

    tool_uses
    |> Enum.reduce_while({:ok, []}, fn tool_use, {:ok, outcomes} ->
      case answer_call(tool_use, answered, config) do
        {:ok, outcome} ->
          {:cont, {:ok, [outcome | outcomes]}}

        {:halt, stop} ->
          outcomes = Enum.reverse(outcomes)
          {:halt, {:halted, stop, outcomes ++ unreached(tool_uses, answered, outcomes)}}
      end
    end)
    |> case do
      {:ok, outcomes} -> {:ok, Enum.reverse(outcomes)}
      halted -> halted
    end
  end

  defp invalid_answers(tool_uses, answered) do
    for %ToolUse{id: id, invalid_input: json} = tool_use <- tool_uses,
        is_binary(json) and not is_map_key(answered, id),
        into: %{},
        do: {id, invalid(tool_use, json)}
  end

  defp unreached(tool_uses, answered, outcomes) do
    reached = MapSet.new(outcomes, &outcome_id/1)

    for %ToolUse{id: id} <- tool_uses,
        is_map_key(answered, id) and not MapSet.member?(reached, id),
        do: {:result, Map.fetch!(answered, id)}
  end

  defp outcome_id({:result, result}), do: field(result, :tool_use_id)
  defp outcome_id({:started, {tool_use, _call}}), do: tool_use.id
  defp outcome_id({:pending, tool_use, _build_result}), do: tool_use.id
  defp outcome_id({:wait, tool_use}), do: tool_use.id

  defp answer_call(%ToolUse{id: id} = tool_use, answered, config) do
    case Map.fetch(answered, id) do
      {:ok, result} -> {:ok, {:result, result}}
      :error -> run_unless_cancelled(tool_use, config)
    end
  end

  # The runner answers a wait itself, so a cancel doesn't leave one open.
  defp run_unless_cancelled(%ToolUse{name: "wait"} = tool_use, %{waits: true}),
    do: {:ok, {:wait, tool_use}}

  defp run_unless_cancelled(tool_use, config) do
    if take_cancel(config), do: {:halt, :cancelled}, else: run_tool(tool_use, config)
  end

  defp dispatch_unless_cancelled(tool_use, config) do
    if take_cancel(config), do: {:halt, :cancelled}, else: {:ok, dispatch(tool_use, config)}
  end

  defp advance(config, %Turn{index: index, messages: messages} = turn, running) do
    cond do
      take_cancel(config) -> finish(%{turn | stop: :cancelled}, running)
      out_of_turns?(config, index) -> finish(%{turn | stop: :max_turns}, running)
      true -> {%{turn | running: running_ids(running)}, {messages, index + 1, running}}
    end
  end

  # Progress that ends a wait of the runner's isn't Claude asking for more, so
  # the turn its request makes doesn't count toward :max_turns.
  defp progress_round(config, %Turn{index: index, messages: messages} = turn, running) do
    if take_cancel(config),
      do: finish(%{turn | stop: :cancelled}, running),
      else:
        {%{turn | running: running_ids(running)},
         {:progress_round, {messages, index + 1, running}}}
  end

  defp progress_round(config), do: %{config | progress_rounds: config.progress_rounds + 1}

  defp progress_only?([_late | _rest] = late), do: Enum.all?(late, &(&1[:status] == "running"))
  defp progress_only?([]), do: false

  defp out_of_turns?(config, index), do: index - config.progress_rounds >= config.max_turns

  defp take_cancel(%{cancel_ref: ref, forwarded: forwarded}) do
    receive do
      {:claudex_cancel, ^ref} = cancel ->
        if forwarded, do: send(self(), cancel)
        true
    after
      0 -> false
    end
  end

  defp request(config, messages) do
    config.client
    |> Messages.stream!(Map.put(config.params, :messages, messages),
      cancel_ref: config.cancel_ref,
      session: config.session
    )
    |> Enum.reduce(Accumulator.new(), fn event, accumulator ->
      config.on_event.(event)
      Accumulator.add(accumulator, event)
    end)
    |> Accumulator.message()
    |> case do
      nil -> no_message(config)
      message -> {:ok, message}
    end
  end

  defp no_message(config) do
    if take_cancel(config),
      do: :cancelled,
      else: raise(Error.stream_error("the stream ended without starting a message"))
  end

  defp ignore(_event), do: :ok

  defp run_tool(%ToolUse{} = tool_use, config) do
    case decide(config.before_call, tool_use) do
      :ok -> dispatch_unless_cancelled(tool_use, config)
      {:deny, reason} -> {:ok, {:result, denied(tool_use, reason)}}
      {:halt, stop} -> {:halt, stop}
    end
  end

  defp decide(nil, _tool_use), do: :ok

  defp decide(before_call, tool_use) when is_function(before_call, 1) do
    case before_call.(tool_use) do
      :ok ->
        :ok

      {:deny, reason} when is_binary(reason) ->
        {:deny, reason}

      {:halt, stop} when is_atom(stop) and stop not in @reserved_stops ->
        {:halt, stop}

      other ->
        raise ArgumentError,
              ":before_call must return :ok, {:deny, reason} or {:halt, stop}, with stop " <>
                "an atom of your own rather than nil or one the runner reports, " <>
                "got: #{inspect(other)}"
    end
  end

  defp invalid(tool_use, json) do
    report(tool_use, :invalid_input, fn ->
      Tool.result(tool_use, Jason.encode!(%{"INVALID_JSON" => json}), is_error: true)
    end)
  end

  defp denied(tool_use, reason) do
    report(tool_use, :denied, fn -> Tool.result(tool_use, reason, is_error: true) end)
  end

  defp dispatch(tool_use, config) do
    case Map.fetch(config.registry, tool_use.name) do
      {:ok, module} ->
        dispatch_to(module, tool_use, config)

      :error ->
        {:result,
         report(tool_use, :unknown_tool, fn ->
           Tool.result(tool_use, "no tool named #{tool_use.name}", is_error: true)
         end)}
    end
  end

  defp dispatch_to(module, tool_use, config) do
    build_result = fn -> call(module, tool_use, config.session) end

    if async?(tool_use, config),
      do: {:pending, tool_use, build_result},
      else: {:result, build_result.()}
  end

  # Only Claude's own call can be async: one from code execution waits for its
  # answer in the code that made it.
  defp async?(%ToolUse{name: name, caller: caller}, config),
    do: MapSet.member?(config.async, name) and caller in [nil, %{"type" => "direct"}]

  defp call(module, tool_use, session) do
    case Tool.call(module, tool_use.name, tool_use.input, session: session) do
      {:ok, value} -> Tool.result(tool_use, content(value))
      {:error, reason} -> Tool.result(tool_use, describe(tool_use, reason), is_error: true)
    end
  end

  defp report(tool_use, outcome, build_result) do
    :telemetry.span([:claudex, :tool], %{tool: tool_use.name}, fn ->
      {build_result.(), %{tool: tool_use.name, outcome: outcome}}
    end)
  end

  defp content({:content, text}) when is_binary(text), do: encode(text)
  defp content({:content, blocks}) when is_list(blocks), do: blocks
  defp content({:content, %{} = block}), do: [block]
  defp content(%module{} = block) when module in @result_blocks, do: [block]

  defp content([_ | _] = values) do
    if Enum.all?(values, &match?(%module{} when module in @result_blocks, &1)),
      do: values,
      else: encode(values)
  end

  defp content(value), do: encode(value)

  defp encode(value) when is_binary(value) do
    if String.valid?(value), do: value, else: inspect(value)
  end

  defp encode(value) do
    Jason.encode!(value)
  rescue
    _not_encodable -> inspect(value)
  catch
    _kind, _reason -> inspect(value)
  end

  defp describe(tool_use, %CallError{type: :tool_raised, message: message}) do
    Logger.warning("Claudex tool #{tool_use.name} failed: #{message}")

    String.slice("the tool failed: #{message}", 0, @failure_text_max)
  end

  defp describe(_tool_use, %CallError{message: message}), do: message
end
