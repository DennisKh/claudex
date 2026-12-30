defmodule Claudex.ToolRunner.Turn do
  @moduledoc """
  One exchange in a tool conversation: what Claude said, what it asked to run,
  and what running it produced. `Claudex.ToolRunner.stream!/3` yields one of
  these per reply and `run/3` returns the last.

  `tool_uses` and `tool_results` belong to this turn alone: what Claude asked
  for in this one reply, and what running it produced. A conversation completes
  by Claude asking for nothing, so both are empty on a `:completed` turn. A
  halted turn's `tool_results` hold the calls answered before the halt, which
  is what the runner's `:tool_results` option takes. Every call that ran, or
  that a halt left waiting, is in `messages`.

  When a call to an async tool finishes after Claude has ended its turn, its
  result is in the next turn's `messages` and in no turn's `tool_results`.

  `messages` carries the whole conversation up to and including this turn, so
  you can stop consuming at any point and still have the complete history from
  the last turn you saw. A `:refusal`, `:truncated` or `:unknown` reply that
  asked for tools, or one that asked for tools before a cancel cut it off, is the
  exception: it is in `message` only, so the history never ends in calls that
  must not run.

  `container` is the code execution container the next request runs in, as
  the runner would send it, or nil when the run has none. A reply that only
  calls your tools names no container, so a halted turn's `message.container`
  is often nil while `container` still holds the one its run is in. Passing it
  back as `:container` resumes the run there, on the same skill versions.

  `running` lists the ids of the calls to async tools still running after this
  turn, as "Async tools" in `Claudex.ToolRunner` describes. It is empty on the
  final turn, since a run that stops ends its calls.

  `stop` is nil while the conversation is still going, and says why it ended on
  the final turn:

    * `:completed` - Claude answered without asking for another tool.
    * `:refusal` - Claude declined. Its tool calls, if any, were not run.
    * `:truncated` - the reply is unfinished. It ran out of room, hitting the
      `max_tokens` this request asked for or the model's own context window,
      or the stream carrying it ended part-way. What it was saying, or asking
      for, is cut off, so its tool calls were not run either.
    * `:unknown` - the reply ended with a `stop_reason` this version doesn't
      know. Any tool calls it asked for were not run. `message.stop_reason`
      has the reason as the API sent it.
    * `:timeout` - Claude ended its turn while calls to async tools were
      running, and none finished within the runner's `:async` option's
      `:timeout`. This last turn has no reply: its `message` is empty, with no
      usage, and `messages` ends the calls. A run cancelled while it waits, or
      before the reply to a late result starts, ends in such a turn too, with
      `:cancelled`.
    * `:max_turns` - the runner's turn limit ran out. Whatever this turn
      produced is in `messages`, tool results included, so the conversation can
      be picked up again by passing that history back.
    * `:cancelled` - a cancel arrived, and no request followed. One that cut
      this turn's reply off leaves `message.stop_reason` nil and its tool calls
      unrun, as with `:truncated`. One that arrived after the reply lets the
      tool already running finish and starts no other: with calls left to run,
      the turn ends as a `:before_call` halt does, so `tool_results` holds what
      ran and resumes the rest. With none left, the results are in `messages`
      as with `:max_turns`. A `wait` doesn't count as a call left to run. A
      turn whose `messages` end with Claude's reply, halted or cancelled, still
      has calls to answer.
    * any other atom - the one a `:before_call` halt named. `tool_results` holds
      what ran before it and `messages` ends with Claude's reply, so passing
      `messages` back to `Claudex.ToolRunner.run/3` with `tool_results: tool_results`
      runs the calls that never ran and carries on.
  """

  alias Claudex.ContentBlock.ToolUse
  alias Claudex.Message

  defstruct [
    :message,
    :index,
    :stop,
    :container,
    tool_uses: [],
    tool_results: [],
    messages: [],
    running: []
  ]

  @typedoc "Why a conversation ended. Any other atom is one a `:before_call` halt named."
  @type stop ::
          :completed
          | :refusal
          | :truncated
          | :unknown
          | :max_turns
          | :cancelled
          | :timeout
          | atom()

  @type t :: %__MODULE__{
          message: Message.t(),
          index: pos_integer(),
          stop: stop() | nil,
          tool_uses: [ToolUse.t()],
          tool_results: [map()],
          messages: [map()],
          container: String.t() | map() | nil,
          running: [String.t()]
        }

  @doc "Whether Claude asked to run anything this turn."
  @spec tool_use?(t()) :: boolean()
  def tool_use?(%__MODULE__{tool_uses: tool_uses}), do: tool_uses != []
end
