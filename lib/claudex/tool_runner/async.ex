defmodule Claudex.ToolRunner.Async do
  @moduledoc false

  # The wording of the results follows the async tools docs:
  # https://platform.claude.com/docs/en/agents-and-tools/tool-use/make-tool-calls-async
  #
  # The tasks run under a supervisor of the run's own rather than linked to
  # the process driving it, so a task that dies is a failed call, and a caller
  # trapping exits gets no :EXIT message from one. The supervisor is linked,
  # so the tasks still go when that process does.
  #
  # A call's progress goes to the process driving the run, tagged with a ref of
  # the call's own. A call's process is dead by the time it is closed, so
  # draining its tag then leaves none of its progress in the caller's mailbox.

  alias Claudex.ContentBlock.ToolUse
  alias Claudex.{Message, Tool, Tracing}

  @wait_type "wait_20261101"
  @stopped_text "This tool call was stopped before it finished. Its outcome is unknown."

  @progress_key {__MODULE__, :progress}

  @type call :: %{task: Task.t(), tag: reference()}
  @type running :: %{
          String.t() => %{
            task: Task.t(),
            tag: reference(),
            tool_use: ToolUse.t(),
            output: [String.t()]
          }
        }

  @doc "The `wait` tool's entry in `tools`."
  @spec wait_tool(pos_integer()) :: map()
  def wait_tool(max_wait_seconds) do
    %{type: @wait_type, name: "wait", max_wait_seconds: max_wait_seconds}
  end

  @doc "Starts the supervisor a run's async calls run under."
  @spec start_supervisor() :: pid()
  def start_supervisor do
    {:ok, pid} = Task.Supervisor.start_link()
    pid
  end

  @doc """
  Stops a run's supervisor and with it any call still running. Unlinked
  first, so a caller trapping exits gets no :EXIT message from it.
  """
  @spec stop_supervisor(pid() | nil) :: :ok
  def stop_supervisor(nil), do: :ok

  def stop_supervisor(pid) do
    Process.unlink(pid)
    DynamicSupervisor.stop(pid)
  end

  @doc """
  Starts `build_result`, which returns the call's `tool_result`, in a task
  under `supervisor` that carries the caller's tracing context and sends its
  progress to the caller.
  """
  @spec start(pid(), ToolUse.t(), (-> map())) :: {ToolUse.t(), call()}
  def start(supervisor, tool_use, build_result) do
    context = Tracing.context()
    caller = self()
    tag = make_ref()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Tracing.attach(context)
        Process.put(@progress_key, {caller, tag})
        build_result.()
      end)

    {tool_use, %{task: task, tag: tag}}
  end

  @doc "Sends `text` as progress of the async call running in this process, if any."
  @spec send_progress(String.t()) :: :ok
  def send_progress(text) do
    case {Process.get(@progress_key), String.trim(text)} do
      {nil, _text} -> :ok
      {_progress_to, ""} -> :ok
      {{pid, tag}, _text} -> send(pid, {:claudex_progress, tag, readable(text)})
    end

    :ok
  end

  @doc """
  Waits up to `timeout` milliseconds for the calls one reply started. The
  timeout covers all of them at once, not each call in turn. Returns each
  call's result by its id, which is a `running` result for a call that hasn't
  finished, and the calls still running.
  """
  @spec settle([{ToolUse.t(), call()}], timeout()) :: {%{String.t() => map()}, running()}
  def settle([], _timeout), do: {%{}, %{}}

  def settle(started, timeout) do
    outcomes = Task.yield_many(Enum.map(started, fn {_tool_use, call} -> call.task end), timeout)

    started
    |> Enum.zip(outcomes)
    |> Enum.reduce({%{}, %{}}, fn
      {{tool_use, call}, {_task, {:ok, result}}}, {results, running} ->
        {Map.put(results, tool_use.id, with_output(result, take(call.tag))), running}

      {{tool_use, call}, {_task, {:exit, reason}}}, {results, running} ->
        result = exited(tool_use, reason, is_error: true)
        {Map.put(results, tool_use.id, with_output(result, take(call.tag))), running}

      {{tool_use, call}, {_task, nil}}, {results, running} ->
        entry = %{
          task: call.task,
          tag: call.tag,
          tool_use: tool_use,
          output: take(call.tag)
        }

        {Map.put(results, tool_use.id, running_result(tool_use)),
         Map.put(running, tool_use.id, entry)}
    end)
  end

  @doc """
  Waits in the calling process, the one driving the run, until a running call
  finishes, `timeout` milliseconds pass, or a cancel tagged `cancel_ref`
  arrives. Progress from a call in `sendable` ends the wait too, once
  `interval` milliseconds have passed since the wait began. Then
  takes the result of every call that has finished by then, and the progress
  of the calls in `sendable`. Progress from any other call is kept for a later
  result. A cancel is put back in the mailbox for the run's loop to see.
  """
  @spec await(running(), timeout(), reference(), MapSet.t(String.t()), non_neg_integer()) ::
          {:results, [map()], running()} | {:timeout, running()} | {:cancelled, running()}
  def await(running, timeout, cancel_ref, sendable, interval) do
    wait = %{cancel_ref: cancel_ref, sendable: sendable, release: now() + interval}

    wait_for(running, deadline(timeout), wait)
  end

  @doc """
  Takes the late result of every running call that has finished, and a
  progress update for each call in `sendable` with output to send, without
  waiting.
  """
  @spec collect(running(), MapSet.t(String.t())) :: {[map()], running()}
  def collect(running, sendable) do
    {finished, running} = ready(running)
    {updates, running} = flush(running, sendable)

    {finished ++ updates, running}
  end

  @doc "Takes the late result of every running call that has finished, without waiting."
  @spec ready(running()) :: {[map()], running()}
  def ready(running) when map_size(running) == 0, do: {[], running}

  def ready(running) do
    calls = sorted(running)
    outcomes = Task.yield_many(Enum.map(calls, fn {_id, entry} -> entry.task end), 0)

    calls
    |> Enum.zip(outcomes)
    |> Enum.reduce({[], running}, fn
      {{id, entry}, {_task, {:ok, result}}}, {results, left} ->
        {results ++ [finished(entry, result)], Map.delete(left, id)}

      {{id, entry}, {_task, {:exit, reason}}}, {results, left} ->
        result = exited(entry.tool_use, reason, status: "failed")
        {results ++ [finished(entry, result)], Map.delete(left, id)}

      {_call, {_task, nil}}, acc ->
        acc
    end)
  end

  @doc """
  Stops every running call's task, returning a `failed` result for each that
  carries the output it never sent.
  """
  @spec end_calls(running()) :: [map()]
  def end_calls(running) do
    for {id, entry} <- sorted(running) do
      Task.shutdown(entry.task, :brutal_kill)
      stopped_result(id, entry.output ++ take(entry.tag))
    end
  end

  @doc "Stops every running call's task, dropping what it hasn't sent."
  @spec shutdown(running()) :: :ok
  def shutdown(running) do
    Enum.each(running, fn {_id, entry} ->
      Task.shutdown(entry.task, :brutal_kill)
      take(entry.tag)
    end)
  end

  @doc "The first result of a call that is still running."
  @spec running_result(ToolUse.t()) :: map()
  def running_result(tool_use) do
    Tool.result(tool_use, "Started #{tool_use.name}. The call is still running.",
      status: "running"
    )
  end

  @doc "The result that ends a call the run gave up on."
  @spec stopped_result(String.t()) :: map()
  @spec stopped_result(String.t(), [String.t()]) :: map()
  def stopped_result(tool_use_id, output \\ []) do
    Tool.result(tool_use_id, Enum.join(output ++ [@stopped_text], "\n"), status: "failed")
  end

  @doc """
  The answer to a `wait` call, saying how the wait ended: whether a late
  result came with it, and whether a call is still running.
  """
  @spec wait_answer(ToolUse.t(), [term()], running(), non_neg_integer()) :: map()
  def wait_answer(tool_use, [_late | _rest], _running, _seconds), do: wait_ended(tool_use)

  def wait_answer(tool_use, [], running, _seconds) when map_size(running) == 0,
    do: Tool.result(tool_use, "No call is running.")

  def wait_answer(tool_use, [], _running, seconds),
    do: Tool.result(tool_use, "No news. The wait ended after #{seconds} seconds.")

  @doc "The answer to a `wait` that a call's result, or the run ending the call, ended."
  @spec wait_ended(ToolUse.t()) :: map()
  def wait_ended(tool_use), do: Tool.result(tool_use, "A result arrived.")

  @doc """
  How long a `wait` call may be held, in milliseconds: the shorter of the
  `timeout_seconds` Claude asked for and `max_wait_seconds`.
  """
  @spec hold_timeout(ToolUse.t(), pos_integer()) :: non_neg_integer()
  def hold_timeout(%ToolUse{input: %{"timeout_seconds" => seconds}}, max_wait_seconds)
      when is_integer(seconds) and seconds >= 0,
      do: :timer.seconds(min(seconds, max_wait_seconds))

  def hold_timeout(_tool_use, max_wait_seconds), do: :timer.seconds(max_wait_seconds)

  @doc """
  The ids of the running calls a progress update can go out for with the next
  message. A call whose first result is in the history's last message, which
  no reply answers yet, can't take one there.
  """
  @spec sendable([map()], running()) :: MapSet.t(String.t())
  def sendable(messages, running) do
    running |> Map.keys() |> MapSet.new() |> MapSet.difference(first_result_ids(messages))
  end

  @doc """
  Adds `results` to a history. After a user message, nothing having answered
  it, a result replaces the one for its call there, keeping a progress
  update's output, or joins the message. Otherwise they go in a new user
  message.
  """
  @spec place([map()], [map()]) :: [map()]
  def place(messages, []), do: messages

  def place(messages, results) do
    case List.last(messages) do
      %{} = last ->
        if user?(last) and is_list(content(last)),
          do: List.replace_at(messages, -1, merge(last, results, first_result_ids(messages))),
          else: Message.append(messages, Message.tool_results(results))

      nil ->
        Message.append(messages, Message.tool_results(results))
    end
  end

  @doc """
  Ends `ids`, calls still running, in a history: each gets a `failed`
  result, placed as `place/2` does.
  """
  @spec stop([map()], [String.t()]) :: [map()]
  def stop(messages, ids), do: place(messages, Enum.map(ids, &stopped_result/1))

  @doc """
  Makes the answer to each of `wait_ids` in a history's last message say a
  result arrived, for a message that ending calls has just added results to.
  """
  @spec result_arrived([map()], [String.t()]) :: [map()]
  def result_arrived(messages, []), do: messages

  def result_arrived(messages, wait_ids) do
    last = List.last(messages)

    answered =
      Enum.map(content(last), fn block ->
        if tool_result?(block) and field(block, :tool_use_id) in wait_ids,
          do: put_content(block, "A result arrived."),
          else: block
      end)

    List.replace_at(messages, -1, put_content(last, answered))
  end

  @doc """
  The ids of the calls in a history still running: those whose latest
  result says `running`.
  """
  @spec open([map()]) :: MapSet.t(String.t())
  def open(messages) do
    for message <- messages,
        blocks = content(message),
        is_list(blocks),
        block <- blocks,
        tool_result?(block),
        reduce: MapSet.new() do
      open ->
        if field(block, :status) == "running",
          do: MapSet.put(open, field(block, :tool_use_id)),
          else: MapSet.delete(open, field(block, :tool_use_id))
    end
  end

  defp wait_for(running, deadline, wait) do
    refs = Map.new(running, fn {id, entry} -> {entry.task.ref, id} end)
    tags = Map.new(running, fn {id, entry} -> {entry.tag, id} end)
    cancel_ref = wait.cancel_ref
    release = next_release(running, wait)

    receive do
      {ref, result} when is_map_key(refs, ref) ->
        Process.demonitor(ref, [:flush])
        id = Map.fetch!(refs, ref)
        arrived(running, id, finished(running[id], result), wait.sendable)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(refs, ref) ->
        id = Map.fetch!(refs, ref)
        result = exited(running[id].tool_use, reason, status: "failed")
        arrived(running, id, finished(running[id], result), wait.sendable)

      {:claudex_progress, tag, text} when is_map_key(tags, tag) ->
        id = Map.fetch!(tags, tag)
        running |> update_in([id, :output], &(&1 ++ [text])) |> wait_for(deadline, wait)

      {:claudex_cancel, ^cancel_ref} = cancel ->
        send(self(), cancel)
        {:cancelled, running}
    after
      remaining(earliest(deadline, release)) -> released(running, release, wait.sendable)
    end
  end

  defp released(running, :infinity, _sendable), do: {:timeout, running}

  defp released(running, release, sendable) do
    if remaining(release) == 0 do
      {results, running} = collect(running, sendable)
      {:results, results, running}
    else
      {:timeout, running}
    end
  end

  # Waiting output ends the wait no sooner than an interval after it began, so
  # progress costs the run a request at most that often, however many calls
  # send it.
  defp next_release(running, wait) do
    if Enum.any?(running, fn {id, entry} -> entry.output != [] and id in wait.sendable end),
      do: wait.release,
      else: :infinity
  end

  defp earliest(:infinity, release), do: release
  defp earliest(deadline, :infinity), do: deadline
  defp earliest(deadline, release), do: min(deadline, release)

  defp arrived(running, id, result, sendable) do
    {more, running} = running |> Map.delete(id) |> collect(sendable)

    {:results, [result | more], running}
  end

  defp flush(running, sendable) do
    running
    |> sorted()
    |> Enum.reduce({[], running}, fn {id, entry}, {updates, running} ->
      output = entry.output ++ take(entry.tag)

      cond do
        output == [] ->
          {updates, running}

        MapSet.member?(sendable, id) ->
          update = Tool.result(entry.tool_use, Enum.join(output, "\n"), status: "running")
          {updates ++ [update], put_in(running, [id, :output], [])}

        true ->
          {updates, put_in(running, [id, :output], output)}
      end
    end)
  end

  defp finished(entry, result) do
    result |> late() |> with_output(entry.output ++ take(entry.tag))
  end

  defp exited(tool_use, reason, outcome) do
    Tool.result(tool_use, "The tool's process exited: #{inspect(reason)}", outcome)
  end

  # Output the call sent as progress and never went out comes first, as the
  # docs ask a result that joins several outputs of one call. The API takes
  # tool_reference blocks only on their own, so a result holding them goes as
  # it is.
  defp with_output(result, []), do: result

  defp with_output(result, output) do
    if tool_references?(content(result)),
      do: result,
      else: put_content(result, join_content(Enum.join(output, "\n"), content(result)))
  end

  defp tool_references?(blocks) when is_list(blocks),
    do: Enum.any?(blocks, &(field(&1, :type) == "tool_reference"))

  defp tool_references?(_text), do: false

  defp join_content(earlier, later) when is_binary(earlier) and is_binary(later),
    do: [earlier, later] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")

  defp join_content(earlier, later), do: text_blocks(earlier) ++ text_blocks(later)

  defp text_blocks(blocks) when is_list(blocks), do: blocks
  defp text_blocks(text) when text in ["", nil], do: []
  defp text_blocks(text) when is_binary(text), do: [%{type: "text", text: text}]

  defp take(tag) do
    receive do
      {:claudex_progress, ^tag, text} -> [text | take(tag)]
    after
      0 -> []
    end
  end

  defp readable(text), do: if(String.valid?(text), do: text, else: inspect(text))

  defp now, do: System.monotonic_time(:millisecond)

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: now() + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - now(), 0)

  defp sorted(running), do: Enum.sort_by(running, fn {id, _entry} -> id end)

  # A late result can't hold tool_reference blocks, which the API takes only
  # in a call's one and only result, so Claude loses them and gets the rest.
  defp late(%{content: content} = result) when is_list(content) do
    case Enum.reject(content, &(field(&1, :type) == "tool_reference")) do
      ^content -> result
      [] -> %{result | content: "The call finished."}
      kept -> %{result | content: kept}
    end
  end

  defp late(result), do: result

  # The calls whose first result sits in the history's last message: those of
  # the reply that message answers.
  defp first_result_ids(messages) do
    with [answered, last] <- Enum.take(messages, -2),
         true <- user?(last) do
      tool_use_ids(answered)
    else
      _no_first_results -> MapSet.new()
    end
  end

  defp tool_use_ids(message) do
    case content(message) do
      blocks when is_list(blocks) ->
        for block <- blocks, id = tool_use_id(block), into: MapSet.new(), do: id

      _text ->
        MapSet.new()
    end
  end

  defp tool_use_id(%ToolUse{id: id}), do: id
  defp tool_use_id(block), do: if(field(block, :type) == "tool_use", do: field(block, :id))

  defp merge(message, results, first_ids) do
    {kept, others} = Enum.split_with(content(message), &tool_result?/1)

    replaced =
      Enum.reduce(results, kept, fn result, blocks ->
        id = field(result, :tool_use_id)

        case Enum.find_index(blocks, &(field(&1, :tool_use_id) == id)) do
          nil -> blocks ++ [result]
          index -> List.update_at(blocks, index, &keep_progress(result, &1, first_ids))
        end
      end)

    put_content(message, replaced ++ others)
  end

  defp keep_progress(result, replaced, first_ids) do
    if progress_update?(replaced, first_ids),
      do: put_content(result, join_content(content(replaced), content(result))),
      else: result
  end

  defp progress_update?(block, first_ids),
    do: field(block, :status) == "running" and field(block, :tool_use_id) not in first_ids

  defp user?(message), do: field(message, :role) == "user"

  defp tool_result?(block), do: field(block, :type) == "tool_result"

  defp content(message), do: field(message, :content)

  defp put_content(%{content: _} = message, content), do: %{message | content: content}
  defp put_content(%{"content" => _} = message, content), do: %{message | "content" => content}

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_other, _key), do: nil
end
