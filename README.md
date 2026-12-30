# Claudex

[![Hex version](https://img.shields.io/hexpm/v/claudex.svg)](https://hex.pm/packages/claudex)
[![Documentation](https://img.shields.io/badge/hexdocs-claudex-purple.svg)](https://hexdocs.pm/claudex)
[![CI](https://github.com/DennisKh/claudex/actions/workflows/ci.yml/badge.svg)](https://github.com/DennisKh/claudex/actions/workflows/ci.yml)
[![License](https://img.shields.io/hexpm/l/claudex.svg)](https://github.com/DennisKh/claudex/blob/main/LICENSE)

An Elixir SDK for the [Claude API](https://platform.claude.com/docs/en/api/overview) that runs the whole tool conversation, streams with backpressure, and derives JSON schemas from your typespecs. Messages, tools, async tools, structured outputs, files and batches.

## Installation

Add `:claudex` to your dependencies:

<!-- x-release-please-start-version -->
```elixir
def deps do
  [
    {:claudex, "~> 0.13.0"}
  ]
end
```
<!-- x-release-please-end -->

Documentation is on [HexDocs](https://hexdocs.pm/claudex).

## Quick start

```elixir
client = Claudex.new(api_key: "sk-ant-...")

{:ok, message} =
  Claudex.Messages.create(client, %{
    model: "claude-opus-5",
    max_tokens: 1024,
    messages: [Claudex.Message.user("Hello, Claude")]
  })

Claudex.Message.text(message)
#=> "Hello! How can I help you today?"
```

`Claudex.Message`'s `user/1`, `assistant/1` and `tool_results/1` build the message maps, so you don't have to remember which role a tool result goes back under (it's `user`), and `append/2` adds them to a history. The system prompt is the `:system` request parameter rather than a message — the API rejects a `role: "system"` entry at the start of `messages`.

A failed request returns `{:error, %Claudex.Error{}}` rather than raising — see `Claudex.Error` for the full set of error types.

### Multi-turn conversations

The API keeps nothing between requests, so each one carries the whole conversation. Add Claude's reply and the next question to the history, and send it again:

```elixir
alias Claudex.{Message, Messages}

params = %{model: "claude-opus-5", max_tokens: 1024}

history = [Message.user("I'm planning a weekend in Lisbon.")]
{:ok, reply} = Messages.create(client, Map.put(params, :messages, history))

history = Message.append(history, [reply, Message.user("Which city did I pick? Just the name.")])
{:ok, reply} = Messages.create(client, Map.put(params, :messages, history))

Message.text(reply)
#=> "Lisbon."
```

Append the reply itself rather than its text, since it can hold blocks Claude needs back, such as its thinking. When Claude calls tools, the [tool runner](#tool-runner) keeps the history for you, and [Rebuilding a conversation from your own storage](#rebuilding-a-conversation-from-your-own-storage) covers a history kept in a database.

`Claudex.Message.assistant/1` builds Claude's side from text, for a conversation you saved or wrote yourself:

```elixir
history = [
  Message.user("I'm planning a weekend in Lisbon. Where should I stay?"),
  Message.assistant("Alfama is the old town, with narrow streets and great views. Baixa is flatter and closer to the metro."),
  Message.user("Which of the two is easier with a stroller? One short sentence.")
]

{:ok, reply} = Messages.create(client, Map.put(params, :messages, history))

Message.text(reply)
#=> "Baixa — it's flat and grid-planned, while Alfama is all steep cobbled lanes and staircases."
```

The history ends with the user message Claude answers. Models from Claude 4.6 on refuse one that ends with an assistant message.

### API parameters

Claudex checks that `:model`, `:messages` and `:max_tokens` are there and
converts `:messages` and `:tools` for you. Every other key goes to the API
untouched, so any parameter the Messages API accepts works here, whether or not
Claudex knows about it:

```elixir
Claudex.Messages.create(client, %{
  model: "claude-opus-5",
  max_tokens: 1024,
  cache_control: %{type: "ephemeral", ttl: "1h"},
  system: "You are a wardrobe assistant. Answer in one sentence.",
  tools: MyApp.Tools,
  tool_choice: %{type: "tool", name: "get_weather"},
  thinking: %{type: "adaptive"},
  messages: [Claudex.Message.user("What should I wear in New York City today?")]
})
```

`system` takes a string, or a list of text blocks when a block needs options of its own:

```elixir
system: [
  %{type: "text", text: "You are a wardrobe assistant."},
  %{type: "text", text: style_handbook, cache_control: %{type: "ephemeral", ttl: "1h"}}
]
```

`cache_control` at the top of the request caches automatically; on a content block, as above, it pins a breakpoint there, which is what a long `system` prompt wants.

A breakpoint goes on any block: a `system` block, a message block from either role, or a tool definition, which for a `@tool` function is `@tool %{cache_control: ...}`. Four per request is the ceiling, and a fifth is a 400. Each one caches everything before it, so they go on the parts that don't change, and the request-level form exists because pinning one to the newest message every turn spends all four within a few turns.

`ttl` belongs to the `cache_control` object wherever it sits, and takes `"5m"`, the default, or `"1h"`, which costs more to write and keeps the prefix alive between turns that are minutes apart. `Claudex.Usage` reports what happened: `cache_creation_input_tokens` for what was written, `cache_read_input_tokens` for what was read back, and `cache_creation` for the split between the two lifetimes.

A prefix below the model's minimum is not cached, and the request succeeds anyway with both counters at zero. The minimum depends on the model, so a system prompt long enough to cache against one is silently uncached against another. `Claudex.Usage.cached?/1` reads both counters at once:

```elixir
{:ok, message} = Claudex.Messages.create(client, params)

Claudex.Usage.cached?(message.usage)
#=> true
```

Which values each one takes, and which models accept them, is Anthropic's to
say. The thinking config in particular has two shapes, and the one a model
wants depends on the model:

* [Messages API reference](https://platform.claude.com/docs/en/api/messages) for every parameter
* [Prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching) for `cache_control`
* [Tool use](https://platform.claude.com/docs/en/agents-and-tools/tool-use/overview) for `tool_choice`
* [Extended thinking](https://platform.claude.com/docs/en/build-with-claude/extended-thinking) for `thinking`

Beta features are a header rather than a parameter, so they belong to the
client: `Claudex.new(beta: ["context-management-2025-06-27"])` sends them as
one `anthropic-beta` header on every request, and `:beta` can sit in config
with the rest. See [Beta features](#beta-features) for the ones checked against
the API, and the parameter each one takes.

Requests use API version `2026-10-21`, which refuses `temperature`, `top_p` and
`top_k`. `Claudex.Client` lists what else it refuses and how to send the
previous version.

### Configuration

Connection settings can live in application config, so an app names them once:

```elixir
# config/runtime.exs
config :claudex,
  api_key: System.fetch_env!("ANTHROPIC_API_KEY"),
  base_url: "https://api.anthropic.com",
  max_retries: 2,
  receive_timeout: :timer.minutes(10),
  connect_timeout: :timer.seconds(5),
  beta: ["context-management-2025-06-27"]

client = Claudex.new()                    # picks all of that up
scoped = Claudex.new(api_key: other_key)  # one override, the rest from config
```

Any other [Req](https://hexdocs.pm/req) option goes in `:req_options`. Requests share a pool of 50 connections to the API, and a stream holds one until it ends. `finch: [size: 100]` there makes the pool bigger, and `finch: [name: MyApp.Finch]` uses a [Finch](https://hexdocs.pm/finch) pool from your own supervision tree:

```elixir
children = [
  {Finch, name: MyApp.Finch, pools: %{default: [size: 100]}}
]

client = Claudex.new(req_options: [finch: [name: MyApp.Finch]])
```

With `:finch` set, `:connect_timeout` is ignored and the pool's own applies, 5 seconds by default.

`Claudex.Client.put_header/3` returns a copy of a client that sends one more header, such as `anthropic-workspace-id` for a key that can act on more than one workspace:

```elixir
client
|> Claudex.Client.put_header("anthropic-workspace-id", workspace_id)
|> Claudex.Messages.create(params)
```

Anything passed to `Claudex.new/1` wins over config. `:api_key` has one more fallback below config, the `ANTHROPIC_API_KEY` environment variable, so scripts and `iex` work with nothing configured at all.

## Streaming

`Claudex.Messages.stream!/2` returns a lazy stream of `Claudex.Stream.Event` structs. Nothing is sent until you enumerate it, and the process that enumerates owns the request: it only reads more of the response when you ask for the next event, so a slow consumer slows the download rather than filling a mailbox.

```elixir
alias Claudex.Stream.Event

client
|> Claudex.Messages.stream!(%{
  model: "claude-opus-5",
  max_tokens: 1024,
  messages: [%{role: "user", content: "Write a haiku about Erlang"}]
})
|> Enum.each(fn
  %Event.ContentBlockDelta{delta: {:text, chunk}} -> IO.write(chunk)
  _event -> :ok
end)
```

Stop enumerating (`Enum.take/2`, an exception, a `break`) and the request is cancelled. Want the finished message instead of the events? `Claudex.Stream.final_message/1` folds them back into the same `%Claudex.Message{}` a non-streaming call returns, and `Claudex.Stream.text/1` gives you just the reply text:

```elixir
{:ok, text} = client |> Claudex.Messages.stream!(params) |> Claudex.Stream.text()
```

### Streaming to a process

A GenServer or LiveView can't sit and block on a stream, so `stream_to/3` runs it in its own process and sends you messages:

```elixir
{:ok, handle} = Claudex.Messages.stream_to(client, params)

def handle_info({:claudex, ref, {:event, %Event.ContentBlockDelta{delta: {:text, chunk}}}}, socket)
    when ref == socket.assigns.handle.ref do
  {:noreply, stream_insert(socket, :chunks, chunk)}
end

def handle_info({:claudex, ref, :done}, socket), do: {:noreply, assign(socket, streaming: false)}
def handle_info({:claudex, ref, {:error, error}}, socket), do: {:noreply, put_error(socket, error)}
```

The forwarding process stops when your LiveView does, however it exits. `Claudex.Stream.cancel/1` stops it early. Errors arrive as `{:error, %Claudex.Error{}}` messages rather than raising — that's the difference from `stream!/2`, which raises.

## Tool use

Tag a function with `@tool` and `Claudex.Tool` builds the JSON schema from its `@spec` and `@doc`:

```elixir
defmodule MyApp.Tools do
  use Claudex.Tool

  @doc """
  Adds two numbers and returns the sum. Use it for any arithmetic rather than
  working the answer out, so the result is always exact.
  """
  @tool true
  @spec add(number(), number()) :: number()
  def add(a, b), do: a + b

  @doc """
  Reads a UTF-8 text file and returns its contents. Use it before answering
  anything about a file's contents; it fails if the file does not exist.
  """
  @tool %{args: [path: "Absolute path, or relative to the project directory."]}
  @spec read_file(String.t()) :: String.t()
  def read_file(path), do: File.read!(path)
end

{:ok, message} =
  Claudex.Messages.create(client, %{
    model: "claude-opus-5",
    max_tokens: 1024,
    tools: MyApp.Tools,
    messages: [%{role: "user", content: "What's 12 plus 30?"}]
  })
```

The `@doc` becomes the tool's description and the `@spec` becomes its schema, so both are prompt material. `:args` adds a description per argument, merged into the inferred schema — worth writing for any argument whose name doesn't say it all, since that description is how Claude decides what to pass.

The function receives each argument as Claude sent it, decoded from JSON: an atom or a date in the `@spec` arrives as a string, and a struct as a map with string keys.

`@tool` also takes the API's own tool-definition fields, `:cache_control`, `:defer_loading`, `:allowed_callers`, `:eager_input_streaming` and `:input_examples`, and copies them onto the definition as given.

A tool can hand Claude content instead of data: an image, a PDF, or `Claudex.ContentBlock.SearchResult` passages it cites, returned as content block structs, or as `{:content, blocks}` for blocks written as maps. `Claudex.ToolRunner` says which return values are content.

`mix claudex.gen.tool MyApp.Tools read_file path` writes that module for you, with every attribute in place and a description slot per argument.

A tool refuses a call by raising `Claudex.Tool.Error` with the reason:

```elixir
@doc "Divides one number by another."
@tool true
@spec divide(number(), number()) :: float()
def divide(a, b) do
  if b == 0, do: raise(Claudex.Tool.Error, "cannot divide by zero")

  a / b
end
```

Claude sees the reason and can try something else; [Deciding whether a call runs](#deciding-whether-a-call-runs) covers that and the caller-side gate alongside it.

`tools:` accepts the module directly — `Claudex.Messages.create/2` expands it for you. It also accepts a list mixing modules with plain tool maps.

## Tool runner

`Claudex.ToolRunner` runs the whole back-and-forth, so you don't drive it by hand:

```elixir
{:ok, turn} =
  Claudex.ToolRunner.run(client, %{
    model: "claude-opus-5",
    max_tokens: 1024,
    tools: MyApp.Tools,
    messages: [Claudex.Message.user("What's 12 plus 30?")]
  })

Claudex.Message.text(turn.message)  # the final reply
turn.messages                       # the whole conversation
turn.stop                           # :completed | :truncated | :refusal | :max_turns | :cancelled | :timeout
```

The params map is the one `Claudex.Messages.create/2` takes, so `system:` and everything else in [API parameters](#api-parameters) goes in it; the runner's own options (`:max_turns`, `:before_call`, `:on_event`) go in a keyword list after it.

It sends the request, runs whatever Claude asks for, sends the results back, and repeats until Claude stops asking. `turn.messages` is the whole conversation, ready to append to for the next turn — decoded Claudex structs go straight back in, no conversion. A turn that a halt or a cancel stopped before all its calls ran ends in Claude's reply instead, and resumes with `tool_results:`, as `Claudex.ToolRunner` shows. `turn.stop` says why it ended, and a run that hit the turn limit reads as a finished one everywhere else.

For one turn at a time, `stream!/3` yields a `Claudex.ToolRunner.Turn` per reply and you decide when to stop:

```elixir
client
|> Claudex.ToolRunner.stream!(params)
|> Enum.reduce_while(nil, fn turn, _last ->
  if interesting?(turn), do: {:cont, turn}, else: {:halt, turn}
end)
```

Both of those block the process they run in. `stream_to/3` runs the loop in a linked process instead and sends each event and each completed turn to a mailbox, which is what a LiveView or a GenServer wants:

```elixir
{:ok, handle} = Claudex.ToolRunner.stream_to(client, params)

# {:claudex, ref, {:event, event}}   per delta, every turn
# {:claudex, ref, {:turn, turn}}     as each turn completes, with the tools it ran
# {:claudex, ref, :done}             the conversation ended
```

With `every: 50`, events arrive as `{:claudex, ref, {:events, [event]}}`, one message per 50 ms window instead of one per delta, and each turn still arrives on its own after the events before it.

By default the conversation is independent of the process it delivers to, so a reader that restarts or reconnects finds it still running. Pass `monitor: true` to stop it as soon as that process goes away, so a run nobody is left to read stops costing tokens.

`Claudex.Stream.cancel/1` on that handle stops the request in flight, and the tool calls of the reply it interrupts are not run. One that lands after the reply lets the tool already running finish and starts no other. A reply that had started still arrives as a turn, with `stop: :cancelled` and the reply as far as it got, before `:cancelled`.

### Deciding whether a call runs

A tool decides for itself what it will and won't do — raise `Claudex.Tool.Error` and Claude sees the reason and adapts:

```elixir
defmodule MyApp.Tools do
  use Claudex.Tool

  @doc "Reads a file from the workspace."
  @tool true
  @spec read_file(String.t()) :: String.t()
  def read_file(path) do
    if not allowed?(path), do: raise(Claudex.Tool.Error, "path is outside the workspace")

    File.read!(path)
  end
end
```

Any other exception becomes an error result too, labelled as a failure and logged, so a bug in a tool doesn't read to Claude like a policy decision and doesn't end the conversation.

When the decision belongs to the caller rather than the tool (a confirmation prompt, an allowlist, a human clicking approve), `:before_call` runs on each `tool_use` before dispatch:

```elixir
Claudex.ToolRunner.run(client, params,
  before_call: fn %Claudex.ContentBlock.ToolUse{name: name, input: input} ->
    if MyApp.Approvals.granted?(name, input) do
      :ok
    else
      {:deny, "The user declined this tool call."}
    end
  end
)
```

`Claudex.Message.stop/1` answers the question the runner asks itself each turn, for a loop you drive rather than one it drives:

```elixir
case Claudex.Message.stop(message) do
  :tool_use -> run(Claudex.Message.tool_uses(message))
  :paused -> resend(history)
  :compacted -> continue_from_summary(history, message)
  stop when stop in [:refusal, :truncated, :unknown] -> stop_here(stop)
  :completed -> render(message)
end
```

It takes the reason on its own as readily as a message, so an app that stores turns can ask it of a column after a reload. A `:refusal`, `:truncated` or `:unknown` reply may still carry tool calls, and running them sends results for a call Claude never confirmed. `:unknown` covers a reply that was cancelled part-way, so a stored turn with no stop reason reads as one.

A denial sends the reason back as an error result and the conversation carries on, so Claude can explain itself or try another way; the tool is never called. Each call in a parallel batch is offered separately, so a batch can be partly approved. The function runs in the process enumerating the stream, so it can block — waiting on a `GenServer.call` while a LiveView shows an approve button, say.

### Showing the reply as it arrives

Every request the runner makes is a streaming one, so `:on_event` sees each `Claudex.Stream.Event` as it lands, on every turn:

```elixir
Claudex.ToolRunner.run(client, params,
  on_event: fn
    %Claudex.Stream.Event.ContentBlockDelta{delta: {:text, chunk}} -> IO.write(chunk)
    _event -> :ok
  end
)
```

It runs in the process driving the loop, one event at a time, and the next event is only read once it returns. A callback that forwards deltas to a web page streams tokens there, but the turn still ends if the process driving the loop stops.

The loop blocks the process it runs in, so a LiveView or a GenServer runs it in a task and lets `:on_event` send the deltas back, tagged with a ref:

```elixir
ref = make_ref()
parent = self()

Task.Supervisor.async_nolink(MyApp.TaskSupervisor, fn ->
  Claudex.ToolRunner.run(client, params, on_event: &send(parent, {:reply, ref, &1}))
end)
```

Matching that ref where the messages arrive keeps a reply from a conversation the user has left out of the one on screen:

```elixir
def handle_info({:reply, ref, event}, %{assigns: %{ref: ref}} = socket)
def handle_info({:reply, _stale, _event}, socket), do: {:noreply, socket}
```

The conversation ends with the task, so `:before_call` fits a decision the user makes now. One that arrives in a later request needs storing, and the loop re-entered from there.

### Async tools

An async tool is one whose calls Claude doesn't wait for. A slow call is answered straight away with a `running` result, and its real result follows in a later message, when the call finishes. Meanwhile Claude keeps working: it can call other tools and tell the user what's happening.

They suit a tool whose calls take minutes, such as one that starts a job on another system and waits for it to finish. With an ordinary tool, Claude gets nothing until the slow call returns, not even the results of quicker tools it called at the same time. A tool that returns in seconds is simpler left ordinary, since a result sent later costs another request.

The runner gives each call a few seconds to finish, and only a call still running after that goes async:

```elixir
@doc "Exports a customer's orders to a CSV file and returns its URL. An export takes minutes."
@tool %{async: true}
@spec export_orders(String.t()) :: String.t()
def export_orders(customer_id), do: MyApp.Exports.run(customer_id)
```

A call can report how far it has got with `Claudex.Tool.send_progress/1`, which Claude sees while the call keeps running.

These are the API's [async tools](https://platform.claude.com/docs/en/agents-and-tools/tool-use/async-tools), on the models that have them. The runner declares the `wait` tool Claude calls while it has nothing else to do, answers it, and ends any call still running when a run stops, so the history of the run's last turn, with a halted turn's `tool_results`, can be sent again, with the same tools. "Async tools" in `Claudex.ToolRunner` has the details and the options.

### Tools the API runs

A server tool such as `web_search` runs on Anthropic's side. Claude's call arrives as `Claudex.ContentBlock.ServerToolUse` and its answer as `Claudex.ContentBlock.ServerToolResult`, paired by `tool_use_id`, with nothing to dispatch:

```elixir
case block do
  %ServerToolResult{error_code: nil, content: results} -> render(results)
  %ServerToolResult{error_code: code} -> log(code)
end
```

A failed call is still a 200, with an error object in `content` and its code lifted onto `error_code`. `content` is otherwise the tool's own payload: search results, a fetched document, a map of `stdout`, `stderr` and `return_code`. `Claudex.ToolRunner` resumes a turn the API pauses part-way through one of these loops.

If you'd rather drive the loop yourself, `Claudex.Tool.call/3` runs one tool and `Claudex.Tool.result/3` builds the block to send back.

A struct in a `@spec` expands into a nested object schema built from its `@type t`. A struct of your own app declares `use Claudex.Schema`, and so does every struct of your app nested inside it:

```elixir
defmodule MyApp.Ticket do
  use Claudex.Schema

  defstruct [:title, :priority]
  @type t :: %__MODULE__{title: String.t(), priority: :low | :high}
end

defmodule MyApp.Tools do
  use Claudex.Tool

  @doc "Files a ticket."
  @tool true
  @spec file_ticket(MyApp.Ticket.t()) :: String.t()
  def file_ticket(ticket), do: ...
end
```

`use Claudex.Schema` builds the schema while the struct compiles. Without it, a struct compiled in the same build as the tool raises `Claudex.Tool.SchemaError` at compile time, naming the struct. An Ecto schema doesn't need the line for its fields; `use Claudex.Schema, required: [...]` names the ones Claude must fill, since otherwise every field of one may be null. The function still receives the decoded JSON map, with string keys. A type Claudex can't map raises `Claudex.Tool.SchemaError` at compile time; pass `args_schema:` in the `@tool` options to describe it yourself. `Claudex.Schema` says when a struct needs the line, and `Claudex.OutputFormat` lists what each type becomes.

### Agent Skills

A [skill](https://platform.claude.com/docs/en/build-with-claude/skills-guide) is a folder of instructions and scripts Claude loads into its code execution container when a task calls for it. Anthropic publishes `xlsx`, `pptx`, `docx` and `pdf`, and you can write your own. A request names up to 20 in `container.skills`, next to a code execution tool:

```elixir
params = %{
  model: "claude-opus-5",
  max_tokens: 4096,
  container: %{skills: [%{type: "anthropic", skill_id: "xlsx", version: "latest"}]},
  tools: [%{type: "code_execution_20250825", name: "code_execution"}],
  messages: [Claudex.Message.user("Make budget.xlsx from this month's spending.")]
}
```

Each reply's `container` names the version each skill resolved to. A file the skill writes can come back in any turn of the run, and `Claudex.Message.file_ids/1` returns the ones in a reply, for `Claudex.Files.download/2` to fetch:

```elixir
file_ids =
  client
  |> Claudex.ToolRunner.stream!(params)
  |> Enum.flat_map(&Claudex.Message.file_ids(&1.message))

Enum.map(file_ids, &Claudex.Files.download(client, &1))
```

A custom skill is a folder with a `SKILL.md` at its root. The frontmatter names the skill and tells Claude when to use it, the body holds the instructions, and any other files in the folder, such as scripts or templates, are there for Claude to read or run:

```markdown
---
name: expense-report
description: Turns a list of expenses into the team's monthly expense report. Use when asked for an expense report.
---

# Expense report

Group the expenses by category, total each one, and save the report as
expenses.xlsx in `$OUTPUT_DIR`, with one sheet per category.
```

`name` is up to 64 lowercase letters, digits and hyphens, and can't contain "anthropic" or "claude". `description` is up to 1,024 characters. `Claudex.Skills.create/3` uploads the folder, and the skill it returns goes in the request:

```elixir
{:ok, skill} = Claudex.Skills.create(client, "priv/skills/expense-report")

params = %{
  container: %{skills: [skill]},
  ...
}
```

A skill is visible to the whole workspace, and `Claudex.Skills` also lists, looks up and deletes them. The Skills API is GA: a client that still sends the pre-GA `skills-2025-10-02` beta gets an older response shape that `Claudex.Skills` doesn't read, as its docs describe.

Uploading the folder again with `Claudex.Skills.create_version/3` makes a new version, which a request that pins none then runs, even when someone else in the workspace uploaded it. A request can pin an older one by its id, with a map in place of the skill, and `Claudex.Skills.delete_version/3` removes one, though never a skill's only version. An Anthropic skill is pinned by its date instead, such as `version: "20261105"`, which a reply's `container` reports once code has run in it, and a request refuses its version id:

```elixir
{:ok, version} = Claudex.Skills.create_version(client, skill.id, "priv/skills/expense-report")

params = %{
  container: %{skills: [%{type: "custom", skill_id: skill.id, version: version.id}]},
  ...
}
```

`Claudex.ToolRunner` runs every turn in the same container, on the skill versions named by the first reply that listed them. A later run that goes on in that container passes the last turn's `container` back as `:container`, which carries both: a request that names the container by its id alone sends no skills, and its reply lists none, though their files stay mounted.

### Tools on an MCP server

The API can connect to a remote MCP server itself and run its tools. That needs the `mcp-client-2025-11-20` beta, a server in `mcp_servers`, and an `mcp_toolset` in `tools` naming it:

```elixir
client = Claudex.new(beta: "mcp-client-2025-11-20")

Claudex.Messages.create(client, %{
  model: "claude-opus-5",
  max_tokens: 1024,
  mcp_servers: [
    %Claudex.MCP.Server{
      name: "github",
      url: "https://api.githubcopilot.com/mcp/",
      authorization_token: System.fetch_env!("GITHUB_TOKEN")
    }
  ],
  tools: [%{type: "mcp_toolset", mcp_server_name: "github"}],
  messages: [Claudex.Message.user("Which issues are open on elixir-lang/elixir?")]
})
```

The toolset needs nothing but the server's name, and enables every tool that server exposes, so you don't have to know what those are: the API asks the server. Tool names matter only for narrowing the set. `default_config: %{enabled: false}` plus per-name entries in `configs` is an allowlist, `configs` on its own a denylist, and a name the server doesn't expose is not an error, so a typo there quietly does nothing.

```elixir
# allowlist: these two and nothing else
%{
  type: "mcp_toolset",
  mcp_server_name: "github",
  default_config: %{enabled: false},
  configs: %{"list_issues" => %{enabled: true}, "issue_read" => %{enabled: true}}
}

# denylist: everything the server has, minus the ones that change things
%{
  type: "mcp_toolset",
  mcp_server_name: "github",
  configs: %{"issue_write" => %{enabled: false}, "merge_pull_request" => %{enabled: false}}
}
```

On a server with a large catalogue, `default_config: %{defer_loading: true}` alongside the tool search tool keeps the descriptions out of the prompt until Claude looks one up.

`authorization_token` is whatever that server's own OAuth or token scheme issues, obtained and refreshed by you. `Claudex.MCP.Server` keeps it out of `inspect/1`, so a server sitting in a config or an assign doesn't print the token in a log or a crash report; a plain map works here too and passes through as written. Every server must be referenced by exactly one toolset, and the URL has to be reachable from Anthropic's side, so a local stdio server cannot be connected this way. Claude's call arrives as `Claudex.ContentBlock.MCPToolUse` carrying the `server_name` it went to, and the answer as `Claudex.ContentBlock.MCPToolResult`, paired by `tool_use_id`. A call that failed is still a 200 with `is_error` set, and
`Claudex.ContentBlock.MCPToolResult.text/1` joins whatever text the server
answered with. The API runs both before it replies, so `Claudex.Message.tool_uses/1` leaves them out and there is nothing to dispatch.

Data exchanged with an MCP server is not covered by zero data retention.

## Structured outputs

`output_config.format` makes Claude answer with JSON, and Claudex derives the schema from a struct's `@type t`, the same way `:tools` reads a function's `@spec`. The struct declares `use Claudex.Schema`, which builds the schema while it compiles:

```elixir
defmodule MyApp.Ticket do
  use Claudex.Schema

  defstruct [:id, :title, :priority, :tags]

  @type t :: %__MODULE__{
          id: non_neg_integer(),
          title: String.t(),
          priority: :low | :high,
          tags: nonempty_list(String.t())
        }
end

{:ok, message} =
  Claudex.Messages.create(client, %{
    model: "claude-opus-5",
    max_tokens: 1024,
    output_config: %{format: MyApp.Ticket},
    messages: [Claudex.Message.user("File a ticket for this thread: ...")]
  })

{:ok, ticket} = message |> Claudex.Message.text() |> Jason.decode()
```

`stop_reason` decides whether there is anything to decode: a reply cut short by `max_tokens`, or a refusal, is not the promised shape.

Without `use Claudex.Schema`, the first request in a release raises `Claudex.Tool.SchemaError`.

An Ecto schema works as an output format too, without the line. Ecto doesn't say which fields must be filled, so every field of one may be null unless `use Claudex.Schema, required: [...]` names it; see `Claudex.Schema`.

The API takes a subset of JSON Schema, and Claudex fits the struct's schema to it. Every object is closed with `additionalProperties: false`, and a constraint the subset rejects, such as the `minimum: 0` a `non_neg_integer()` field implies, moves into that property's description where the model still reads it. A field typed `map()` becomes an object with no declared keys, since the API needs an object's keys named; give it a struct type to describe it. A field typed `any()`, and a struct that refers to itself, raise `Claudex.Tool.SchemaError`.

A schema written by hand goes through untouched, so `output_config: %{format: %{type: "json_schema", schema: schema}}` is yours to shape. `Claudex.OutputFormat.json_schema/1` returns what a module expands to, for checking it before you send it.

## Beta features

A beta feature needs two things: the `anthropic-beta` header, which `Claudex.new(beta: ...)` sets on every request, and its parameter, which passes through like any other. No separate endpoint.

```elixir
client = Claudex.new(beta: ["context-management-2025-06-27", "fast-mode-2026-02-01"])

Claudex.Messages.create(client, %{
  model: "claude-opus-5",
  max_tokens: 1024,
  speed: "fast",
  context_management: %{edits: [%{type: "clear_tool_uses_20250919"}]},
  messages: history
})
```

`Claudex.Client.put_beta/2` adds a beta to a copy of a client, alongside the ones it already sends, for the requests that need it: `client |> Claudex.Client.put_beta("fast-mode-2026-02-01") |> Claudex.Messages.create(params)`.

These were checked against the API with `Claudex.Messages.count_tokens/2`, which validates a request for free:

| Feature | Parameter | Beta header |
|---|---|---|
| Effort | `output_config: %{effort: "xhigh"}` | none, this is GA |
| Adaptive thinking | `thinking: %{type: "adaptive", display: "omitted"}` | none, this is GA |
| Context editing | `context_management: %{edits: [%{type: "clear_tool_uses_20250919"}]}` | `context-management-2025-06-27` |
| Clearing thinking | `context_management: %{edits: [%{type: "clear_thinking_20251015"}]}` | `context-management-2025-06-27` |
| Compaction | `context_management: %{edits: [%{type: "compact_20260112"}]}` | `compact-2026-01-12` |
| Fast mode | `speed: "fast"` | `fast-mode-2026-02-01` |
| Task budgets | `output_config: %{task_budget: %{type: "tokens", total: 200_000}}` | `task-budgets-2026-03-13` |

Anything else the Messages API accepts works the same way, since unknown keys reach the API untouched. [Anthropic's beta headers page](https://platform.claude.com/docs/en/api/beta-headers) lists what is available to your organisation, and some features have to be enabled for an account before the parameter is recognised.

Compaction is worth one note. It replaces earlier turns with a summary block, and an app that appends only the reply *text* to its history drops that block and loses the compaction. Claudex keeps every block a reply contains, including types it doesn't model, so `Claudex.Message.append/2` carries a compaction block back into the next request untouched.

## Rebuilding a conversation from your own storage

`Claudex.Message.append/2` suits a script that keeps the whole conversation in
memory. An app that persists each turn rebuilds the request from its own rows
instead, and there are helpers for every block it has to put back:

```elixir
def to_request(rows) do
  Enum.map(rows, fn
    %{role: "user", text: text} ->
      Claudex.Message.user(text)

    %{role: "assistant", text: text, tool_calls: calls} ->
      Claudex.Message.assistant(
        [%Claudex.ContentBlock.Text{text: text}] ++
          Enum.map(calls, fn call ->
            %Claudex.ContentBlock.ToolUse{id: call.id, name: call.name, input: call.input}
          end)
      )

    %{role: "tool_results", results: results} ->
      Claudex.Message.tool_results(
        Enum.map(results, &Claudex.Tool.result(&1.call_id, &1.output, is_error: &1.failed?))
      )
  end)
end
```

`Claudex.Tool.result/3` builds a `tool_result` block, and `Message.tool_results/1`
wraps them in the `role: "user"` message the API expects. Build
`Claudex.ContentBlock` structs rather than hand-writing `%{type: "tool_use", ...}`
maps. `Claudex.Messages.create/2` turns a struct into the map the API expects on
the way out, and `Claudex.ContentBlock.to_param/1` does the same for one block if
you need it before then.

Two things to store alongside the text. A `tool_use` block needs its `id`, since
the matching `tool_result` refers to it. A `thinking` block needs its
`signature`, because continuing a thinking conversation means sending prior
thinking blocks back intact. A block the next model can't read is dropped by the
API rather than rejected, so there is nothing to filter by hand, and the model
id a reply carries is a snapshot (`claude-haiku-4-5-20251001`) even when the
request asked for an alias (`claude-haiku-4-5`), which makes comparing the two
strings a way to throw away blocks that were fine.

### Store the whole assistant turn when server tools are in play

The example above keeps a column per field, which works while a reply holds
text and tool calls. A reply that used `web_search` or any other tool the API
runs itself also holds `Claudex.ContentBlock.ServerToolUse` and
`Claudex.ContentBlock.ServerToolResult` blocks, and those have to go back
exactly as they came: a search result's `encrypted_content` is rejected if it
changes, and a paused turn resumes from the trailing `server_tool_use` block.
Rebuild a turn without them and the API starts the search over, pauses again,
and the conversation loops.

The robust shape is to store the assistant turn's blocks as they arrived, in
order, and replay them:

```elixir
# storing
%{content: blocks} = Claudex.Message.to_param(message)

# replaying
Claudex.Message.assistant(blocks)
```

`Claudex.Message.to_param/1` also leaves out what a stream cut off part-way
can't send back: a thinking block that was never signed, a text block that
never got a word, and a tool call the reply holds no result for. Blocks read back as maps are sent as stored, so a row
written before that filtering, or by another route, goes through
`Claudex.ContentBlock.replayable?/1` on the way out:

```elixir
Claudex.Message.assistant(Enum.filter(blocks, &Claudex.ContentBlock.replayable?/1))
```

That survives block types this version of Claudex doesn't model yet, because
`Claudex.ContentBlock.Unknown` keeps the raw map and replays it untouched, so a
compaction block round-trips without an SDK upgrade.

`Claudex.Message.empty?/1` answers whether a turn is worth storing at all. A
reply that only ran a web search or an MCP tool carries no text and still has
to be kept, so classifying blocks by hand to decide is how a turn goes
missing.

Results for one reply go back together. If a reply asked for two tools, the
next message has to answer both:

```elixir
[call_a, call_b] = Claudex.Message.tool_uses(turn.message)

Claudex.Message.tool_results([
  Claudex.Tool.result(call_a, "42"),
  Claudex.Tool.result(call_b, "7")
])
```

Answering only `call_a` is a 400, and it names the call you left out.
"Immediately after" is literal: the results have to be the very next message,
not a later one. An app that waits on a human to approve one of the calls
therefore holds them all until the last one resolves, rather than sending the
results it has so far.

## Telemetry and logging

Claudex logs a warning in three cases: Req logs each retry it makes, `Claudex.ToolRunner` logs a tool that raised, threw or exited, with its message, and a stream sending to a process name nobody registered logs once that its messages are dropped. `req_options: [retry_log_level: false]` turns the retry warning off. Everything else goes out as `:telemetry` events, and Claudex ships a logger for them you can turn on in one line while debugging:

```elixir
Claudex.Telemetry.attach_default_logger()
```

```
[debug] claudex POST /v1/messages claude-opus-5 → 200 in 890.4ms (8 in / 16 out) request_id=req_011CQ...
[debug] claudex POST /v1/messages claude-opus-5 → 200 in 6531.5ms, streamed 4821 B in 10 chunk(s) (8 in / 212 out) request_id=req_011CQ...
[debug] claudex tool add → ok in 0.1ms
[debug] claudex tool_runner turn 1 → 1 tool call(s)
[debug] claudex tool_runner finished after 2 turn(s): completed
```

Streaming and non-streaming report the same `[:claudex, :request, :*]` span, with the same token counts; a streamed one adds the chunk and byte counts.

Every line carries the Logger domain `[:elixir, :claudex]`, so an application
can tell them apart from its own — useful in a Phoenix app, where Ecto and
LiveView fill the same `[debug]` stream. To see only Claudex's:

```elixir
:logger.add_primary_filter(
  :claudex_only,
  {&:logger_filters.domain/2, {:stop, :not_equal, [:elixir, :claudex]}}
)
```

`Claudex.Telemetry.detach_default_logger/0` turns it off. For production, attach your own handler with `:telemetry.attach_many/4` and send the events to metrics or tracing instead.

The events cover the things you can't otherwise see: the model and `request_id` behind each call (Claudex keeps the request id only on errors), tool outcomes, why a tool conversation stopped, and retries Claudex *declined* because part of a response had already been delivered. Metadata carries model names, status, token counts, durations and tool names — never prompts, completions, tool arguments, or anything from your client.

## Tracing

Claudex emits OpenTelemetry spans as well: one per request, one per turn of a tool conversation, and one per tool call, nested so a trace reads as the conversation it was. Attributes follow the [GenAI semantic conventions](https://opentelemetry.io/docs/specs/semconv/gen-ai/), so a backend shows the model, token counts and stop reason with no Claudex-specific integration.

![Langfuse trace view](https://raw.githubusercontent.com/DennisKh/claudex/main/assets/langfuse-trace-1.png)

*One tool conversation in Langfuse: a single `invoke_agent` trace, a `turn` span per round, with the request and each tool call nested under it.*

Tracing is off until you ask for it with `config :claudex, tracing: true`, and nothing is built or measured while it is off. To turn it on, set the config and add these to your deps:

```elixir
{:opentelemetry, "~> 1.7"},
{:opentelemetry_exporter, "~> 1.10"}
```

`mix claudex.gen.tracing` writes the config below into your `config/runtime.exs`; `mix claudex.gen.tracing langfuse` writes the Langfuse-shaped one. That file runs in every environment, so the task guards what it writes with `if config_env() == :prod do`. Widen the guard by hand to trace a development run, and leave `:test` out of it unless you want your suite exporting.

Sending to Langfuse is three lines in your own `runtime.exs`, because Langfuse reads OTLP and Claudex doesn't know it exists:

```elixir
auth =
  Base.encode64(
    System.fetch_env!("LANGFUSE_PUBLIC_KEY") <> ":" <> System.fetch_env!("LANGFUSE_SECRET_KEY")
  )

config :claudex,
  tracing: true,
  trace_content: true

config :opentelemetry_exporter,
  otlp_protocol: :http_protobuf,
  otlp_endpoint: System.get_env("LANGFUSE_HOST", "https://cloud.langfuse.com") <> "/api/public/otel",
  otlp_headers: [
    {"authorization", "Basic " <> auth},
    {"x-langfuse-ingestion-version", "4"}
  ]
```

Point the endpoint and header elsewhere for Honeycomb, Datadog, Phoenix/Arize or Braintrust. Prompts, completions and tool arguments stay off a span unless you ask for them with `config :claudex, trace_content: true` — that setting is what fills the input and output panels of a tracing UI.

### Naming a conversation

A trace is one run. Grouping several of them under a chat, a ticket or a user is what `session.id` does, and every call that makes a span takes it:

```elixir
Claudex.Messages.create(client, params, session: chat.id)
Claudex.Messages.stream_to(client, params, to: self(), session: chat.id)
Claudex.Tool.call(MyApp.Tools, name, input, session: chat.id)
Claudex.Files.upload(client, path, session: chat.id)
Claudex.ToolRunner.run(client, params, session: chat.id)
```

A span inherits no attributes from its parent, so a tool call needs its own even when it runs inside a conversation. `Claudex.Tracing.set_session/1` names one for every span the calling process builds after it, which suits a LiveView holding a single chat; a process serving several clears it with `set_session(nil)` between them. A row id becomes a string, so `session: chat.id` works whatever the column type is.

An app driving its own tool loop can open the span `Claudex.ToolRunner` opens for a run, so its requests and tool calls land in one trace instead of one each:

```elixir
span = Claudex.Tracing.start_conversation(params, session: chat.id)

{:ok, message} = Claudex.Messages.create(client, params, session: chat.id)

Claudex.Tracing.end_conversation(span, message, :completed)
```

The span stays open and unexported until `end_conversation/3` runs, so every way out of an exchange has to end it, including the errors and the abandoned ones.

### Running Langfuse locally

`docker-compose.langfuse.yml` brings up the whole stack (web, worker, Postgres, ClickHouse, Redis and MinIO), so you can see your traces without sending them anywhere:

```bash
cp .env.langfuse.example .env.langfuse
docker compose -f docker-compose.langfuse.yml --env-file .env.langfuse up -d
```

Open http://localhost:3000, create an organisation and a project, and take the public and secret keys it gives you. Then point Claudex at it:

```bash
export LANGFUSE_HOST=http://localhost:3000
export LANGFUSE_PUBLIC_KEY=pk-lf-...
export LANGFUSE_SECRET_KEY=sk-lf-...
```

Only port 3000 and the MinIO console on 9090 are exposed; everything else stays on the compose network. `docker compose -f docker-compose.langfuse.yml down -v` removes the volumes and starts over. `.env.langfuse` is gitignored, because that is where real keys end up.

![Langfuse session view](https://raw.githubusercontent.com/DennisKh/claudex/main/assets/langfuse-trace-2.png)

*The same session id across several runs: each run is its own trace, grouped under one session.*

See `Claudex.Tracing` for the span tree and what each one carries.

## Models and token counting

```elixir
{:ok, page} = Claudex.Models.list(client, limit: 5)
Enum.map(page.data, & &1.id)
#=> ["claude-sonnet-5-6", "claude-opus-5-6", ...]

{:ok, model} = Claudex.Models.retrieve(client, "claude-opus-5")
model.id           #=> "claude-opus-5"
model.max_tokens   #=> 128000
```

`list/2` returns one `Claudex.Page`, holding `Claudex.Model` structs. If `page.has_more` is true, pass `after_id: page.last_id` for the next one, or let `stream!/2` walk the pages for you:

```elixir
client
|> Claudex.Models.stream!()
|> Enum.filter(&Claudex.Model.supports?(&1, "code_execution"))
|> Enum.map(& &1.id)
#=> ["claude-sonnet-5-6", "claude-opus-5-6", ...]
```

Pages are fetched as they're consumed, so `Enum.take(5)` costs one request. `Claudex.Files` and `Claudex.Messages.Batches` have the same function, and each threads whichever cursor its endpoint uses.

To find out what a request will cost before sending it:

```elixir
{:ok, tokens} =
  Claudex.Messages.count_tokens(client, %{
    model: "claude-opus-5",
    messages: [%{role: "user", content: "Hello, Claude"}]
  })
```

This endpoint takes `:model` and `:messages`, not `:max_tokens`, and counts the input only: your messages, system prompt, and tools. `:tools` accepts a module here too. See `Claudex.Models` and `Claudex.Messages.count_tokens/2`.

## Files

Upload a file once and reference it by `file_id` instead of re-sending the bytes on every request:

```elixir
{:ok, file} = Claudex.Files.upload(client, "report.pdf")

Claudex.Messages.create(client, %{
  model: "claude-opus-5",
  max_tokens: 1024,
  messages: [
    Claudex.Message.user([
      Claudex.ContentBlock.Document.file(file.id, title: "Q3 report"),
      %{type: "text", text: "Summarise this."}
    ])
  ]
})
```

`Claudex.ContentBlock.Document` and `Claudex.ContentBlock.Image` build the block for each source the API takes: `pdf/2` and `text/2` embed the bytes, `url/2` points at a hosted file, and `file/2` references an upload. A document also carries `title:`, `context:` and `citations:`.

Images and PDFs don't *need* this — inline base64 and URL sources work today, because `create/2` passes content blocks through verbatim. Files saves upload time and request size (500 MB per file vs. the 32 MB request limit), not tokens: the content still enters the context window and is still billed.

`download/2` is the other direction, and the part with no inline equivalent — it retrieves files Claude *created* through skills or the code execution tool, whose ids `Claudex.Message.file_ids/1` finds in a reply. Files you uploaded have `downloadable: false` and downloading one returns a 400.

`list/2` pages by cursor rather than by id: pass `page: page.next_page` until it comes back nil, or use `Claudex.Files.stream!/2`, which threads whichever cursor the endpoint uses. Each entry is a `Claudex.FileMetadata`; see `Claudex.Files` for the rest.

## Message batches

Send up to 100,000 requests at once, asynchronously, at half the token cost:

```elixir
{:ok, batch} = Claudex.Messages.Batches.create(client, [
  %{custom_id: "ticket-1", params: %{model: "claude-opus-5", max_tokens: 1024,
                                     messages: [%{role: "user", content: "..."}]}}
])

# later, from a job runner
{:ok, batch} = Claudex.Messages.Batches.retrieve(client, batch.id)

if Claudex.Messages.Batch.ended?(batch) do
  {:ok, results} = Claudex.Messages.Batches.results(client, batch.id)

  Enum.each(results, fn
    %{custom_id: id, result: {:ok, message}} -> store(id, message)
    %{custom_id: id, result: {:error, error}} -> log(id, error)
    %{custom_id: id, result: :expired} -> requeue(id)
    %{result: :canceled} -> :ok
  end)
end
```

Claudex doesn't poll for you. A batch has 24 hours to finish, so check on it from your app's job runner with the batch id persisted.

`results/2` returns a lazy stream that reads the `.jsonl` as it goes, so a 100,000-request batch doesn't have to fit in memory. Results arrive in completion order rather than request order, so match them by `custom_id`. Each is a `Claudex.Messages.BatchResult`; see `Claudex.Messages.Batches` for create, cancel and delete.

## Development

```
mix deps.get
mix test              # unit tests — no network, no API key needed
mix format
mix credo --strict
mix dialyzer
```

### Continuous integration

`.github/workflows/ci.yml` runs on every push to `main` and every pull request: format check, `--warnings-as-errors` compile, Credo strict, the offline test suite, and Dialyzer. It makes no API calls and needs no key — the live suite is tagged `:live` and excluded by `test/test_helper.exs`.

The workflow pins Elixir and OTP explicitly, so a CI run doesn't drift from the versions the library is tested against.

### End-to-end evals

`test/claudex/live/` runs real requests against the Claude API, one file per capability:

| File | Covers |
|---|---|
| `messages_live_test.exs` | `create/2`, multi-turn context |
| `streaming_live_test.exs` | `stream!/2`, `stream_to/3`, `cancel/1` mid-stream |
| `tools_live_test.exs` | tool call → dispatch → `tool_result` → follow-up, parallel calls |
| `thinking_live_test.exs` | thinking blocks, streamed and not |
| `caching_live_test.exs` | `cache_control`, cache write and read token counts |
| `errors_live_test.exs` | 404, 400, 401, and `count_tokens` rejecting `max_tokens` |
| `client_live_test.exs` | headers and betas a derived client adds, plain and streamed |
| `models_live_test.exs` | list, paging, alias resolution, `count_tokens` |
| `files_live_test.exs` | upload, metadata, list, download refusal, delete |
| `batches_live_test.exs` | create, retrieve, cancel, list, results-not-ready |
| `tool_runner_live_test.exs` | `run/3` and `stream!/3` against real tool calls |

They're tagged `:live` and excluded from `mix test` (network + cost). To run them locally, export a real key first:

```
export ANTHROPIC_API_KEY=sk-ant-...
mix test.live
```

In CI they are a separate, manually triggered workflow (**Actions → Live evals → Run workflow**), never part of the normal pipeline, because every run costs money. It runs every eval in `test/claudex/live/` and nothing else, since CI has already run the offline suite, and an optional `file` input narrows it to one file. It needs an `ANTHROPIC_API_KEY` repository secret, and fails immediately if that secret is missing rather than skipping every test and reporting success.

### Releases

`.github/workflows/release-please.yml` keeps a release pull request open, built from the [conventional commits](https://www.conventionalcommits.org/) on `main`. Merging it bumps the version in `mix.exs`, writes `CHANGELOG.md`, tags the release, and publishes the package and its docs to Hex.

The "Publish docs" workflow, started by hand from the Actions tab, updates the docs of the released version after a change to the README alone. It stops if `lib` has changed since that version's tag.

### Fixtures

`mix test.record` runs the same live suite and saves what the API sent into `test/fixtures/` — JSON responses, and raw `.sse` transcripts byte-for-byte off the wire. `test/claudex/replay_test.exs` then replays those offline as part of the normal `mix test` run, including re-chunking the SSE at 1, 7, 64, and 4096 bytes to prove the decoder doesn't care where the boundaries fall.

The fast suite therefore runs against payloads the API really sent. Fixtures are committed, so `git diff test/fixtures/` after a re-record shows exactly what changed on the API side.

## License

MIT — see [LICENSE](LICENSE).
