defmodule Claudex.Messages do
  @moduledoc """
  The Messages API — send a conversation to Claude and get its reply.

  `create/2` waits for the whole reply and answers with a `Claudex.Message`.
  `stream!/2` gives you a lazy stream of `Claudex.Stream.Event` structs as they
  arrive, and `stream_to/3` sends those events to a process instead, for a
  GenServer or LiveView that can't block.

  `Claudex.Message` builds what goes in `:messages`, `Claudex.Tool` what goes
  in `:tools`, and `Claudex.OutputFormat` what goes in `:output_config`.
  `Claudex.ToolRunner` drives the whole tool conversation rather than one
  request at a time.
  """

  alias Claudex.{
    API,
    Client,
    ContentBlock,
    Error,
    MCP,
    Message,
    OutputFormat,
    Skill,
    Tool,
    Tracing
  }

  alias Claudex.Stream.{Connection, Forwarder, Handle}

  @required_params [:model, :messages, :max_tokens]

  @max_nonstreaming_tokens div(128_000 * 10, 60)
  @count_tokens_required_params [:model, :messages]

  @typedoc """
  An option for `stream!/3`, described under "Options" there.
  """
  @type stream_option :: {:cancel_ref, reference()} | Tracing.session_option()

  @typedoc """
  An option for `stream_to/3`, described under "Options" there.
  """
  @type stream_to_option ::
          {:to, pid()}
          | {:ref, reference()}
          | {:monitor, boolean()}
          | {:every, pos_integer()}
          | Tracing.session_option()

  @doc """
  Sends a request to `POST /v1/messages` and returns the completed message.

      {:ok, message} =
        Claudex.Messages.create(client, %{
          model: "claude-opus-5",
          max_tokens: 1024,
          system: "Answer in one sentence.",
          messages: [Claudex.Message.user("Why is the sky blue?")]
        })

      Claudex.Message.text(message)
      #=> "Sunlight scatters off air molecules, and blue scatters most."

      message.stop_reason  #=> "end_turn"
      message.usage.output_tokens

  `params` must include `:model`, `:messages`, and `:max_tokens`, with atom
  keys throughout. Everything else the Messages API accepts (`:system`,
  `:thinking`, `:output_config`, ...) is optional and passed straight through, so
  any parameter the API supports works here — see the
  [Messages API reference](https://platform.claude.com/docs/en/api/messages).

  `:system` takes a string or a list of text blocks, and a block can be a
  `Claudex.ContentBlock.Text` struct.

  `:tools` takes a module that `use`s `Claudex.Tool`, a list of them, plain
  tool maps, or any mix of the two — see `Claudex.Tool.list/1`.

  `:output_config`'s `format` takes a struct module the same way, and Claude
  answers with JSON in that struct's shape — see `Claudex.OutputFormat`. A
  module whose types can't become a schema raises `Claudex.Tool.SchemaError`.

  `:container`'s `skills` takes a `Claudex.Skill`, a plain map, or any mix of
  the two.

  Every other key in `params` goes into the JSON request body verbatim.

  This function always sends a non-streaming request. Passing `stream: true`
  returns `{:error, %Claudex.Error{type: :bad_request}}`,
  use `stream!/2` or `stream_to/3` instead.

  A reply can take up to an hour per 128,000 tokens, so with the client's
  default 10-minute `:receive_timeout`, a `:max_tokens` above 21,333 returns
  `{:error, %Claudex.Error{type: :bad_request}}` without sending the request.
  `stream!/2` and `stream_to/3` take any `:max_tokens`, and so does a client
  given its own `:receive_timeout`.

  `opts` takes `:session`, which names the conversation this request belongs
  to for tracing and never reaches the API. See
  `t:Claudex.Tracing.session_option/0`.

  Returns `{:error, %Claudex.Error{}}` for a non-2xx response, a timeout, or
  a connection failure.
  """
  @spec create(Client.t(), map() | keyword()) :: {:ok, Message.t()} | {:error, Error.t()}
  @spec create(Client.t(), map() | keyword(), [Tracing.session_option()]) ::
          {:ok, Message.t()} | {:error, Error.t()}
  def create(%Client{} = client, params, opts \\ []) do
    with {:ok, body} <- build_body(params),
         :ok <- validate_not_streaming(body),
         :ok <- validate_duration(client, body),
         {:ok, response} <-
           API.post(client, "/v1/messages", Map.put(body, :stream, false), opts) do
      {:ok, Message.decode(response)}
    end
  end

  @doc """
  Counts the input tokens your messages, system prompt and tools would use.
  Claude generates nothing, and the call is free — it spends a request against
  a rate limit of its own, not tokens.

      {:ok, tokens} =
        Claudex.Messages.count_tokens(client, %{
          model: "claude-opus-5",
          messages: [Claudex.Message.user("Hello, Claude")]
        })

  Only `:model` and `:messages` are required — this endpoint has no
  `:max_tokens`, and passing one is an error from the API. Everything else
  that affects the input counts (`:system`, `:tools`, `:thinking`,
  `:tool_choice`) is optional and passed through, and `:tools` takes a module
  the same way `create/2` does.

  The number is an estimate; a real request can come out a little different.

  `opts` takes `:session`, the same as `create/2`.
  """
  @spec count_tokens(Client.t(), map() | keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  @spec count_tokens(Client.t(), map() | keyword(), [Tracing.session_option()]) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def count_tokens(%Client{} = client, params, opts \\ []) do
    with {:ok, body} <- build_body(params, @count_tokens_required_params),
         {:ok, response} <-
           API.post(client, "/v1/messages/count_tokens", body, opts) do
      case response do
        %{"input_tokens" => count} when is_integer(count) ->
          {:ok, count}

        other ->
          {:error, Error.stream_error("the token count response had no input_tokens", other)}
      end
    end
  end

  @doc """
  Streams a reply, returning a lazy `Stream` of `Claudex.Stream.Event`
  structs.

      client
      |> Claudex.Messages.stream!(params)
      |> Enum.each(fn
        %Event.ContentBlockDelta{delta: {:text, chunk}} -> IO.write(chunk)
        _event -> :ok
      end)

  Nothing happens until you enumerate it, and enumerating owns the request:
  the process that starts consuming spawns the connection and only reads more
  of the response when you ask for the next event. Stop enumerating (with
  `Enum.take/2`, a `break`, or an exception) and the request is cancelled.

  `params` takes exactly what `create/2` takes; `stream: true` is set for
  you. Use `Claudex.Stream.final_message/1` if you want the assembled
  `Claudex.Message` at the end.

  `stream_to/3` and `Claudex.ToolRunner.stream_to/3` set `:cancel_ref`
  themselves; a stream you enumerate yourself stops when you stop enumerating
  it.

  Raises `Claudex.Error` on a missing parameter, a failed request, or an
  error the API sends part-way through the stream. Use `stream_to/3` if
  you'd rather have errors delivered as messages than raised.

  ## Options

    * `:cancel_ref` - tags the request with a reference, so a
      `Claudex.Stream.Handle` carrying the same one stops it part-way.
    * `:session` - names the conversation for tracing, as
      `t:Claudex.Tracing.session_option/0` describes.
  """
  @spec stream!(Client.t(), map() | keyword()) :: Enumerable.t()
  @spec stream!(Client.t(), map() | keyword(), [stream_option()]) :: Enumerable.t()
  def stream!(%Client{} = client, params, opts \\ []) do
    case build_body(params) do
      {:ok, body} ->
        Connection.stream(client, Map.put(body, :stream, true),
          cancel_ref: Keyword.get_lazy(opts, :cancel_ref, &make_ref/0),
          session: Keyword.get(opts, :session)
        )

      {:error, error} ->
        raise error
    end
  end

  @doc """
  Runs a stream in its own process and returns straight away, delivering each
  event to a mailbox.

      {:ok, handle} =
        Claudex.Messages.stream_to(client, %{
          model: "claude-opus-5",
          max_tokens: 1024,
          messages: [Claudex.Message.user("Write a haiku about Elixir.")]
        })

      def handle_info({:claudex, ref, {:event, event}}, %{assigns: %{ref: ref}} = socket)
      def handle_info({:claudex, ref, :done}, %{assigns: %{ref: ref}} = socket)

  With `:every`, events arrive in lists instead, and a cancel or an error sends
  whatever the open batch had collected before it says so:

      {:ok, handle} = Claudex.Messages.stream_to(client, params, to: self(), every: 100)

      # arriving in the mailbox, in this order:
      #=> {:claudex, ref, {:events, [%Event.MessageStart{}, %Event.ContentBlockStart{}]}}
      #=> {:claudex, ref, {:events, [%Event.ContentBlockDelta{}, %Event.ContentBlockDelta{}]}}

      Claudex.Stream.cancel(handle)

      #=> {:claudex, ref, {:events, [%Event.ContentBlockDelta{}]}}
      #=> {:claudex, ref, :cancelled}

  `params` takes exactly what `create/2` takes; `stream: true` is set for you.

  Returns `{:ok, handle}`, a `Claudex.Stream.Handle` carrying the `ref` every
  message is tagged with, and then sends:

    * `{:claudex, ref, {:event, event}}` for each `Claudex.Stream.Event`, or
      `{:claudex, ref, {:events, [event]}}` when `:every` is set
    * `{:claudex, ref, {:error, %Claudex.Error{}}}` if the request fails
    * `{:claudex, ref, :done}` when the reply is complete
    * `{:claudex, ref, :cancelled}` after `Claudex.Stream.cancel/1`

  The forwarding process stops when the caller exits, normally or not. The
  process it delivers to is not watched by default, so the stream carries on
  when that one goes away, and the caller decides what a missing reader means.

  ## Options

    * `:to` - the process the messages go to, defaulting to the caller.
    * `:ref` - the reference every message is tagged with, for a caller that
      minted one before starting. One is made for you otherwise, and either
      way it comes back on the handle.
    * `:monitor` - watch `:to` and stop the stream when it goes away,
      defaulting to `false`. A reply nobody is left to read still costs tokens
      to finish. Nothing is sent when it stops, because the process the
      messages were for is the one that has gone; a caller that needs to know
      monitors the handle's `pid`.
    * `:session` - names the conversation for tracing, as
      `t:Claudex.Tracing.session_option/0` describes.
    * `:every` - milliseconds to batch events over. Messages arrive as
      `{:claudex, ref, {:events, [event]}}` instead of one per event, which is
      a render per batch rather than per token for a reader that would
      otherwise fall behind. A window opens with the first event it holds, and
      its batch goes out `every` milliseconds later, whether or not the stream
      has sent anything since. Whatever is buffered goes out when the stream
      ends, whether it finished, failed or was cancelled. Anything but a
      positive integer raises `ArgumentError`.

  `Claudex.ToolRunner.stream_to/3` delivers a whole tool conversation this
  way, adding a message per completed turn.
  """
  @spec stream_to(Client.t(), map() | keyword()) ::
          {:ok, Handle.t()} | {:error, Error.t()}
  @spec stream_to(Client.t(), map() | keyword(), [stream_to_option()]) ::
          {:ok, Handle.t()} | {:error, Error.t()}
  def stream_to(%Client{} = client, params, opts \\ []) do
    with {:ok, body} <- build_body(params) do
      Forwarder.events(client, Map.put(body, :stream, true), opts)
    end
  end

  @doc false
  @spec to_body(map() | keyword()) :: map()
  def to_body(params) do
    params
    |> Map.new()
    |> normalize_tools()
    |> normalize_mcp_servers()
    |> normalize_container()
    |> normalize_messages()
    |> normalize_system()
    |> normalize_format()
  end

  @doc false
  @spec normalize_container(map()) :: map()
  def normalize_container(%{container: %{skills: skills} = container} = body)
      when is_list(skills) do
    %{body | container: %{container | skills: Enum.map(skills, &Skill.to_param/1)}}
  end

  def normalize_container(body), do: body

  defp build_body(params, required \\ @required_params) do
    with :ok <- validate_atom_keys(params),
         body = to_body(params),
         :ok <- validate_required(body, required),
         do: {:ok, body}
  end

  defp normalize_tools(%{tools: tools} = body), do: %{body | tools: Tool.list(tools)}
  defp normalize_tools(body), do: body

  defp normalize_mcp_servers(%{mcp_servers: servers} = body) when is_list(servers) do
    %{body | mcp_servers: Enum.map(servers, &MCP.Server.to_param/1)}
  end

  defp normalize_mcp_servers(body), do: body

  defp normalize_messages(%{messages: messages} = body) when is_list(messages) do
    %{body | messages: Enum.map(messages, &Message.to_param/1)}
  end

  defp normalize_messages(body), do: body

  defp normalize_system(%{system: blocks} = body) when is_list(blocks) do
    %{body | system: Enum.map(blocks, &system_block/1)}
  end

  defp normalize_system(body), do: body

  defp system_block(%{} = block), do: ContentBlock.to_param(block)
  defp system_block(block), do: block

  defp normalize_format(%{output_config: %{format: module} = config} = body)
       when is_atom(module) and not is_nil(module) do
    %{body | output_config: %{config | format: OutputFormat.json_schema(module)}}
  end

  defp normalize_format(body), do: body

  defp validate_not_streaming(%{stream: true}) do
    {:error,
     %Error{
       type: :bad_request,
       message: "create/2 doesn't stream — drop `stream: true`, or use stream!/2 or stream_to/3"
     }}
  end

  defp validate_not_streaming(_body), do: :ok

  defp validate_duration(client, %{max_tokens: max_tokens})
       when is_integer(max_tokens) and max_tokens > @max_nonstreaming_tokens do
    if Client.default_receive_timeout?(client) do
      {:error,
       %Error{
         type: :bad_request,
         message:
           "a reply of up to #{max_tokens} tokens can take longer than the 10-minute " <>
             "timeout, so create/2 doesn't send it: use stream!/2 or stream_to/3, or give " <>
             "the client a longer :receive_timeout"
       }}
    else
      :ok
    end
  end

  defp validate_duration(_client, _body), do: :ok

  defp validate_atom_keys(params) do
    case for({key, _value} <- params, is_binary(key), do: key) do
      [] ->
        :ok

      strings ->
        {:error,
         %Error{
           type: :bad_request,
           message:
             "params need atom keys, but these are strings: #{Enum.map_join(strings, ", ", &inspect/1)}"
         }}
    end
  end

  defp validate_required(body, required) do
    case Enum.reject(required, &Map.has_key?(body, &1)) do
      [] ->
        :ok

      missing ->
        {:error,
         %Error{
           type: :bad_request,
           message: "missing required params: #{Enum.join(missing, ", ")}"
         }}
    end
  end
end
