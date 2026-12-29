defmodule Claudex.Tracing.Attributes do
  @moduledoc false

  # The GenAI semantic conventions are still moving, so a rename lands here and
  # nowhere else. Message content goes on a span only when
  # `Claudex.Tracing.trace_content?/0` says so, which is why the shapers are
  # passed in unapplied.

  alias Claudex.{ContentBlock, Message, Tracing, Usage}
  alias Claudex.Tool.CallError
  alias Claudex.Tracing.Messages

  @provider %{"gen_ai.provider.name" => "anthropic", "gen_ai.system" => "anthropic"}
  @chat "chat"
  @execute_tool "execute_tool"
  @invoke_agent "invoke_agent"

  @doc """
  Names a request's span and builds its attributes, from the telemetry
  metadata.

  `opts` takes `:session`, naming the conversation the request belongs to. It
  falls back to `Claudex.Tracing.set_session/1`'s value, so a caller can name
  one per call or once for the process.
  """
  @spec request(map(), keyword()) :: {String.t(), map()}
  @spec request(map(), keyword(), [Tracing.session_option()]) :: {String.t(), map()}
  def request(metadata, request_options, opts \\ []) do
    attributes =
      base(metadata)
      |> put_session(session(opts))
      |> put_request(metadata, Keyword.get(request_options, :json))

    {name(metadata), attributes}
  end

  @doc "Builds the attributes a response body and status add to a request's span."
  @spec response(term(), pos_integer()) :: map()
  def response(body, status) do
    %{"http.response.status_code" => status} |> Map.merge(body_attributes(body))
  end

  @doc """
  Builds the attributes a finished stream adds to its span.

  Takes `:chunks`, `:bytes`, `:started`, `:first_chunk` and `:status`. The
  first chunk is when a caller can start showing something, which no layer
  above the transport is in a position to measure.
  """
  @spec stream(map()) :: map()
  def stream(measurements) do
    %{
      "claudex.stream.events" => measurements.chunks,
      "claudex.stream.bytes" => measurements.bytes
    }
    |> put_time_to_first_chunk(measurements.first_chunk, measurements.started)
    |> put_status(measurements.status)
  end

  @doc """
  Names a conversation's span and builds its attributes.

  The conventions call this `invoke_agent`: one cycle from the request through
  the answer, with tool executions nested inside it. A tool conversation only
  reaches its answer after the loop ends, so the run is the invocation and the
  turns are steps within it.
  """
  @spec conversation(map(), pos_integer() | nil, String.t() | nil) :: {String.t(), map()}
  def conversation(params, max_turns, session) do
    model = params[:model]

    attributes =
      @provider
      |> Map.put("gen_ai.operation.name", @invoke_agent)
      |> put_present("claudex.turn.max", max_turns)
      |> put_model(model)
      |> put_session(session || Tracing.session_id())
      |> put_content("gen_ai.input.messages", fn -> Messages.input(params[:messages]) end)
      |> put_content("gen_ai.system_instructions", fn -> Messages.system(params[:system]) end)
      |> put_content("gen_ai.tool.definitions", fn -> Messages.definitions(params[:tools]) end)
      |> put_content("gen_ai.prompt", fn ->
        Messages.chat_input(params[:messages], params[:system])
      end)

    {name(@invoke_agent, model), attributes}
  end

  @doc """
  Builds the attributes recording how a conversation ended, for its own span.

  A trace's input and output are the run's, not the last request's: what was
  asked at the start and what came back at the end.
  """
  @spec conversation_result(Message.t() | nil, atom() | nil) :: map()
  def conversation_result(message, stop) do
    %{}
    |> put_present("claudex.stop", stop && to_string(stop))
    |> put_reply_content(message)
  end

  @doc """
  Names a turn's span and builds its attributes.

  The conventions have no operation for a step inside an invocation, so this
  is Claudex's own: a grouping span that keeps a turn's request and its tool
  calls together under the conversation they belong to.
  """
  @spec turn(pos_integer()) :: {String.t(), map()}
  def turn(index) do
    {"turn", %{"claudex.turn.index" => index}}
  end

  @doc """
  Names a tool call's span and builds its attributes, including its arguments.

  `opts` takes `:session`, naming the conversation the call belongs to, and
  falls back to `Claudex.Tracing.set_session/1`'s value. A span inherits no
  attributes from its parent, so a tool call inside a conversation still needs
  its own.
  """
  @spec tool(String.t(), map()) :: {String.t(), map()}
  @spec tool(String.t(), map(), [Tracing.session_option()]) :: {String.t(), map()}
  def tool(name, input, opts \\ []) do
    attributes =
      @provider
      |> Map.merge(%{
        "gen_ai.operation.name" => @execute_tool,
        "gen_ai.tool.name" => name,
        "gen_ai.tool.type" => "function"
      })
      |> put_session(session(opts))
      |> put_content("gen_ai.tool.call.arguments", fn -> input end)
      |> put_content("gen_ai.prompt", fn -> input end)

    {@execute_tool <> " " <> name, attributes}
  end

  @doc """
  Builds the attributes the opening of a streamed reply adds to its span, so a
  stream stopped part-way still names its model and the input counted so far.

  The output count is left out: `message_start` reports the tokens generated
  so far, not the total.
  """
  @spec reply_start(Message.t()) :: map()
  def reply_start(%Message{} = message) do
    %{}
    |> put_present("gen_ai.response.id", message.id)
    |> put_present("gen_ai.response.model", message.model)
    |> put_usage(message.usage)
    |> Map.delete("gen_ai.usage.output_tokens")
  end

  @doc """
  Builds the attributes a reply assembled from a stream adds to its span.

  The non-streaming path reads these off the response body. A streamed reply
  has no body, so nothing records the model, the token counts or the answer
  itself unless it is taken from the events.
  """
  @spec reply(Message.t()) :: map()
  def reply(%Message{} = message) do
    %{}
    |> put_present("gen_ai.response.id", message.id)
    |> put_present("gen_ai.response.model", message.model)
    |> put_usage(message.usage)
    |> put_finish_reason(message.stop_reason)
    |> put_refusal_category(message.stop_details)
    |> put_reply_content(message)
  end

  @doc """
  Returns the error a failed tool call puts on its span, or nil when it worked.

  A tool that refuses or breaks returns rather than raising, so nothing marks
  the span and a backend's error filter passes over it. The failure's message
  is content, so with `trace_content` off the error names only the kind of
  failure: the exception's module, `throw`, `exit`, or the
  `Claudex.Tool.CallError` type.
  """
  @spec tool_error(term()) :: String.t() | nil
  def tool_error({:error, reason}) do
    if Tracing.trace_content?(), do: failure_message(reason), else: failure_kind(reason)
  end

  def tool_error(_result), do: nil

  @doc "Builds the attributes recording how a tool call turned out and what it returned."
  @spec tool_outcome(atom(), term()) :: map()
  def tool_outcome(outcome, result) do
    returned = returned(result)

    %{"claudex.tool.outcome" => to_string(outcome)}
    |> put_content("gen_ai.tool.call.result", fn -> returned end)
    |> put_content("gen_ai.completion", fn -> returned end)
  end

  @doc "Returns the message a failed response sets as its span's error status."
  @spec error_message(term(), pos_integer()) :: String.t()
  def error_message(%{"error" => %{"message" => message}}, _status), do: message
  def error_message(_body, status), do: "HTTP #{status}"

  defp name(%{model: model, path: "/v1/messages"}), do: name(@chat, model)
  defp name(%{method: method} = metadata), do: "#{upcase(method)} #{route(metadata)}"

  defp name(operation, model) when is_binary(model), do: operation <> " " <> model
  defp name(operation, _model), do: operation

  defp base(metadata) do
    %{"http.request.method" => upcase(metadata.method), "url.path" => to_string(metadata.path)}
  end

  defp route(metadata), do: Map.get(metadata, :route) || metadata.path

  defp put_request(attributes, %{model: model, path: "/v1/messages"}, %{} = body) do
    attributes
    |> Map.merge(@provider)
    |> Map.merge(%{"gen_ai.operation.name" => @chat, "gen_ai.request.model" => model})
    |> put_present("gen_ai.request.max_tokens", body[:max_tokens])
    |> put_present("gen_ai.request.temperature", body[:temperature])
    |> put_content("gen_ai.input.messages", fn -> Messages.input(body[:messages]) end)
    |> put_content("gen_ai.system_instructions", fn -> Messages.system(body[:system]) end)
    |> put_content("gen_ai.tool.definitions", fn -> Messages.definitions(body[:tools]) end)
    |> put_content("gen_ai.prompt", fn -> Messages.chat_input(body[:messages], body[:system]) end)
  end

  defp put_request(attributes, _metadata, _body), do: attributes

  defp body_attributes(%{} = body) do
    %{}
    |> put_present("gen_ai.response.id", body["id"])
    |> put_present("gen_ai.response.model", body["model"])
    |> put_usage(decode_usage(body["usage"]))
    |> put_finish_reason(body["stop_reason"])
    |> put_refusal_category(body["stop_details"])
    |> put_content("gen_ai.output.messages", fn -> Messages.output(body["content"]) end)
    |> put_content("gen_ai.completion", fn -> Messages.chat_output(body["content"]) end)
  end

  defp body_attributes(_body), do: %{}

  defp put_usage(attributes, %Usage{} = usage) do
    cache_read = usage.cache_read_input_tokens
    cache_write = usage.cache_creation_input_tokens

    attributes
    |> put_present(
      "gen_ai.usage.input_tokens",
      total_input(usage.input_tokens, cache_read, cache_write)
    )
    |> put_present("gen_ai.usage.output_tokens", usage.output_tokens)
    |> put_present("gen_ai.usage.cache_read.input_tokens", cache_read)
    |> put_present("gen_ai.usage.cache_write.input_tokens", cache_write)
  end

  defp put_usage(attributes, _usage), do: attributes

  defp decode_usage(%{} = usage), do: Usage.decode(usage)
  defp decode_usage(_usage), do: nil

  defp total_input(nil, _cache_read, _cache_write), do: nil

  defp total_input(input, cache_read, cache_write),
    do: input + counted(cache_read) + counted(cache_write)

  defp counted(nil), do: 0
  defp counted(tokens), do: tokens

  defp put_reply_content(attributes, nil), do: attributes

  defp put_reply_content(attributes, message) do
    if Tracing.trace_content?() do
      content = Enum.map(message.content, &ContentBlock.to_param/1)

      attributes
      |> put_content("gen_ai.output.messages", fn -> Messages.output(content) end)
      |> put_content("gen_ai.completion", fn -> Messages.chat_output(content) end)
    else
      attributes
    end
  end

  defp put_finish_reason(attributes, nil), do: attributes

  defp put_finish_reason(attributes, reason),
    do: Map.put(attributes, "gen_ai.response.finish_reasons", [reason])

  defp put_refusal_category(attributes, %{"category" => category}),
    do: put_present(attributes, "anthropic.message.stop_details.category", category)

  defp put_refusal_category(attributes, _stop_details), do: attributes

  defp put_time_to_first_chunk(attributes, nil, _started), do: attributes

  defp put_time_to_first_chunk(attributes, first_chunk, started) do
    Map.put(
      attributes,
      "claudex.stream.time_to_first_chunk_ms",
      System.convert_time_unit(first_chunk - started, :native, :millisecond)
    )
  end

  defp put_status(attributes, status) when is_integer(status),
    do: Map.put(attributes, "http.response.status_code", status)

  defp put_status(attributes, _status), do: attributes

  defp put_model(attributes, model) when is_binary(model),
    do: Map.put(attributes, "gen_ai.request.model", model)

  defp put_model(attributes, _model), do: attributes

  defp session(opts), do: Keyword.get(opts, :session) || Tracing.session_id()

  defp put_session(attributes, session) do
    case Tracing.normalize_session(session) do
      nil -> attributes
      session_id -> Map.put(attributes, "session.id", session_id)
    end
  end

  defp put_content(attributes, key, build) do
    if Tracing.trace_content?(), do: put_built(attributes, key, build.()), else: attributes
  end

  defp put_built(attributes, _key, nil), do: attributes
  defp put_built(attributes, key, content), do: Map.put(attributes, key, encode(content))

  defp encode(content) when is_binary(content) do
    if String.valid?(content), do: content, else: inspect(content)
  end

  defp encode(content) do
    Jason.encode!(content)
  rescue
    _not_encodable -> inspect(content)
  catch
    _kind, _reason -> inspect(content)
  end

  defp failure_message(%{message: message}), do: message
  defp failure_message(reason), do: inspect(reason)

  defp failure_kind(%CallError{type: :tool_raised, details: %{exception: module}}),
    do: inspect(module)

  defp failure_kind(%CallError{type: :tool_raised, details: %{kind: kind}}),
    do: Atom.to_string(kind)

  defp failure_kind(%CallError{type: type}), do: Atom.to_string(type)
  defp failure_kind(_reason), do: "error"

  defp returned({:ok, value}), do: value
  defp returned({:error, %{message: message}}), do: message
  defp returned(result), do: result

  defp put_present(attributes, _key, nil), do: attributes
  defp put_present(attributes, key, value), do: Map.put(attributes, key, value)

  defp upcase(method), do: method |> to_string() |> String.upcase()
end
