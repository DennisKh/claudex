defmodule Claudex.ToolRunner.Async do
  @moduledoc false

  # The calls of a run that went async: each runs in a task, is answered
  # "running" once its grace period passes, and sends its outcome as a late
  # result when the task finishes. `running` maps a call's id to its task and
  # `Claudex.ContentBlock.ToolUse`. The wording of the results follows the
  # async tools docs: https://platform.claude.com/docs/en/agents-and-tools/tool-use/make-tool-calls-async
  #
  # The tasks run under a supervisor of the run's own rather than linked to
  # the process driving it, so a task that dies is a failed call, and a caller
  # trapping exits gets no :EXIT message from one. The supervisor is linked,
  # so the tasks still go when that process does.

  alias Claudex.ContentBlock.ToolUse
  alias Claudex.{Message, Tool, Tracing}

  @wait_type "wait_20261101"
  @stopped_text "This tool call was stopped before it finished. Its outcome is unknown."

  @type running :: %{String.t() => %{task: Task.t(), tool_use: ToolUse.t()}}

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
  under `supervisor` that carries the caller's tracing context.
  """
  @spec start(pid(), ToolUse.t(), (-> map())) :: {ToolUse.t(), Task.t()}
  def start(supervisor, tool_use, build_result) do
    context = Tracing.context()

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Tracing.attach(context)
        build_result.()
      end)

    {tool_use, task}
  end

  @doc """
  Gives the calls started for one reply up to `timeout` milliseconds, all
  together. Returns the result of each call by its id, finished or `running`,
  and the calls left running.
  """
  @spec settle([{ToolUse.t(), Task.t()}], timeout()) :: {%{String.t() => map()}, running()}
  def settle([], _timeout), do: {%{}, %{}}

  def settle(started, timeout) do
    outcomes = Task.yield_many(Enum.map(started, &elem(&1, 1)), timeout)

    started
    |> Enum.zip(outcomes)
    |> Enum.reduce({%{}, %{}}, fn
      {{tool_use, _task}, {_task_again, {:ok, result}}}, {results, running} ->
        {Map.put(results, tool_use.id, result), running}

      {{tool_use, _task}, {_task_again, {:exit, reason}}}, {results, running} ->
        {Map.put(results, tool_use.id, exited(tool_use, reason, is_error: true)), running}

      {{tool_use, task}, {_task_again, nil}}, {results, running} ->
        {Map.put(results, tool_use.id, running_result(tool_use)),
         Map.put(running, tool_use.id, %{task: task, tool_use: tool_use})}
    end)
  end

  @doc """
  Blocks until a running call finishes, `timeout` milliseconds pass, or a
  cancel tagged `cancel_ref` arrives, then takes every call that has finished
  by then. A cancel is put back for the loop to see.
  """
  @spec await(running(), timeout(), reference()) ::
          {:results, [map()], running()} | {:timeout, running()} | {:cancelled, running()}
  def await(running, timeout, cancel_ref) do
    refs = Map.new(running, fn {id, %{task: task}} -> {task.ref, id} end)

    receive do
      {ref, result} when is_map_key(refs, ref) ->
        Process.demonitor(ref, [:flush])
        arrived(running, Map.fetch!(refs, ref), late(result))

      {:DOWN, ref, :process, _pid, reason} when is_map_key(refs, ref) ->
        id = Map.fetch!(refs, ref)
        arrived(running, id, exited(running[id].tool_use, reason, status: "failed"))

      {:claudex_cancel, ^cancel_ref} = cancel ->
        send(self(), cancel)
        {:cancelled, running}
    after
      timeout -> {:timeout, running}
    end
  end

  @doc "Takes the late result of every running call that has finished, without waiting."
  @spec ready(running()) :: {[map()], running()}
  def ready(running) when map_size(running) == 0, do: {[], running}

  def ready(running) do
    calls = Enum.sort_by(running, fn {id, _call} -> id end)
    outcomes = Task.yield_many(Enum.map(calls, fn {_id, call} -> call.task end), 0)

    calls
    |> Enum.zip(outcomes)
    |> Enum.reduce({[], running}, fn
      {{id, _call}, {_task, {:ok, result}}}, {results, left} ->
        {results ++ [late(result)], Map.delete(left, id)}

      {{id, call}, {_task, {:exit, reason}}}, {results, left} ->
        {results ++ [exited(call.tool_use, reason, status: "failed")], Map.delete(left, id)}

      {_call, {_task, nil}}, acc ->
        acc
    end)
  end

  @doc "Stops every running call's task."
  @spec shutdown(running()) :: :ok
  def shutdown(running) do
    Enum.each(running, fn {_id, %{task: task}} -> Task.shutdown(task, :brutal_kill) end)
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
  def stopped_result(tool_use_id), do: Tool.result(tool_use_id, @stopped_text, status: "failed")

  @doc """
  The answer to a `wait` call, saying how the wait ended: whether a late
  result came with it, and whether a call is still running.
  """
  @spec wait_answer(ToolUse.t(), [term()], running(), non_neg_integer()) :: map()
  def wait_answer(tool_use, [_late | _rest], _running, _seconds),
    do: Tool.result(tool_use, "A result arrived.")

  def wait_answer(tool_use, [], running, _seconds) when map_size(running) == 0,
    do: Tool.result(tool_use, "No call is running.")

  def wait_answer(tool_use, [], _running, seconds),
    do: Tool.result(tool_use, "No news. The wait ended after #{seconds} seconds.")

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
  Adds `results` to a history. After a user message, nothing having answered
  it, a result replaces the one for its call there, or joins the message;
  otherwise they go in a new user message.
  """
  @spec place([map()], [map()]) :: [map()]
  def place(messages, []), do: messages

  def place(messages, results) do
    case List.last(messages) do
      %{} = last ->
        if user?(last) and is_list(content(last)),
          do: List.replace_at(messages, -1, merge(last, results)),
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

  defp arrived(running, id, result) do
    {more, running} = running |> Map.delete(id) |> ready()

    {:results, [result | more], running}
  end

  # A process that died, by a kill or a link, left no result of its own.
  defp exited(tool_use, reason, outcome) do
    Tool.result(tool_use, "The tool's process exited: #{inspect(reason)}", outcome)
  end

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

  defp merge(message, results) do
    {kept, others} = Enum.split_with(content(message), &tool_result?/1)

    replaced =
      Enum.reduce(results, kept, fn result, blocks ->
        id = field(result, :tool_use_id)

        case Enum.find_index(blocks, &(field(&1, :tool_use_id) == id)) do
          nil -> blocks ++ [result]
          index -> List.replace_at(blocks, index, result)
        end
      end)

    put_content(message, replaced ++ others)
  end

  defp user?(message), do: field(message, :role) == "user"

  defp tool_result?(block), do: field(block, :type) == "tool_result"

  defp content(message), do: field(message, :content)

  defp put_content(%{content: _} = message, content), do: %{message | content: content}
  defp put_content(%{"content" => _} = message, content), do: %{message | "content" => content}

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp field(_other, _key), do: nil
end
