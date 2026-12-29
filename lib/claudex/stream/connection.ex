defmodule Claudex.Stream.Connection do
  @moduledoc false

  alias Claudex.{ChunkStream, Client, Tracing}
  alias Claudex.Stream.{Accumulator, Event, SSE}
  alias Claudex.Tracing.Attributes

  # A caller may stop reading at message_delta. The continuation of a programmatic
  # tool call can arrive whole in message_start, with no message_delta.
  @reply_events [Event.MessageDelta, Event.MessageStop]

  @doc """
  Returns a lazy stream of events for a streaming Messages request.

  The transport is `Claudex.ChunkStream`, decoding the body with
  `Claudex.Stream.SSE`; this turns each SSE event into a typed
  `Claudex.Stream.Event`. `opts` go through untouched, described under
  "Options" in `Claudex.ChunkStream.stream/4`.
  """
  @spec stream(Client.t(), map()) :: Enumerable.t()
  @spec stream(Client.t(), map(), [ChunkStream.option()]) :: Enumerable.t()
  def stream(%Client{} = client, body, opts \\ []) do
    client
    |> ChunkStream.stream([method: :post, url: "/v1/messages", json: body], {SSE, &event/1}, opts)
    |> Stream.transform(&recorder/0, &record/2, fn _recorder -> :ok end)
  end

  defp recorder, do: :undecided

  defp record(event, :undecided) do
    if Tracing.enabled?() and Tracing.recording?() do
      record(event, %{accumulator: Accumulator.new(), span: Tracing.current_span()})
    else
      {[event], :untraced}
    end
  end

  defp record(event, :untraced), do: {[event], :untraced}

  defp record(event, state) do
    state = %{state | accumulator: Accumulator.add(state.accumulator, event)}
    record_reply(event, state)

    {[event], state}
  end

  defp record_reply(%Event.MessageStart{message: message}, state),
    do: Tracing.set_attributes(state.span, Attributes.reply_start(message))

  defp record_reply(%module{}, state) when module in @reply_events do
    case Accumulator.message(state.accumulator) do
      nil -> :ok
      message -> Tracing.set_attributes(state.span, Attributes.reply(message))
    end
  end

  defp record_reply(_event, _state), do: :ok

  defp event(sse_event) do
    case Event.from_sse(sse_event) do
      {:ok, event} -> [event]
      :ignore -> []
      {:error, error} -> raise error
    end
  end
end
