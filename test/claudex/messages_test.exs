defmodule Claudex.MessagesTest do
  use ExUnit.Case, async: true

  alias Claudex.{Client, Error, MCP, Message, Messages, Skill}
  alias Claudex.TestSupport.{Fixtures, Ticket}

  defmodule Tools do
    use Claudex.Tool

    @doc "Adds two numbers."
    @tool true
    @spec add(number(), number()) :: number()
    def add(a, b), do: a + b
  end

  defp client(opts \\ []) do
    opts =
      Keyword.merge(
        [api_key: "sk-ant-test", max_retries: 0, req_options: [plug: {Req.Test, __MODULE__}]],
        opts
      )

    Client.new(opts)
  end

  test "create/2 sends the request and decodes a successful reply" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/messages"
      assert Plug.Conn.get_req_header(conn, "x-api-key") == ["sk-ant-test"]

      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw_body)

      assert body["model"] == "claude-opus-5"
      assert body["max_tokens"] == 1024
      assert body["stream"] == false

      Req.Test.json(conn, %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-opus-5",
        "content" => [%{"type" => "text", "text" => "Hi there"}],
        "stop_reason" => "end_turn",
        "stop_sequence" => nil,
        "usage" => %{"input_tokens" => 3, "output_tokens" => 4}
      })
    end)

    params = %{
      model: "claude-opus-5",
      max_tokens: 1024,
      messages: [%{role: "user", content: "Hello"}]
    }

    assert {:ok, %Message{} = message} = Messages.create(client(), params)
    assert Message.text(message) == "Hi there"
  end

  describe "create/2 and a reply that can outlast the timeout" do
    defp reply_and_count(conn) do
      send(self(), :sent)

      Req.Test.json(conn, %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-opus-5",
        "content" => [%{"type" => "text", "text" => "Hi"}],
        "stop_reason" => "end_turn",
        "stop_sequence" => nil,
        "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
      })
    end

    defp params(max_tokens) do
      %{model: "claude-opus-5", max_tokens: max_tokens, messages: [Message.user("Hello")]}
    end

    test "is refused before sending with the default timeout" do
      Req.Test.stub(__MODULE__, &reply_and_count/1)

      assert {:error, %Error{type: :bad_request, message: message}} =
               Messages.create(client(), params(21_334))

      assert message =~ "stream!/2"
      refute_received :sent
    end

    test "is sent when it fits in the default timeout" do
      Req.Test.stub(__MODULE__, &reply_and_count/1)

      assert {:ok, %Message{}} = Messages.create(client(), params(21_333))
    end

    test "is sent when the client sets its own timeout" do
      Req.Test.stub(__MODULE__, &reply_and_count/1)

      for client <- [
            client(receive_timeout: :timer.minutes(60)),
            client(
              req_options: [plug: {Req.Test, __MODULE__}, receive_timeout: :timer.minutes(60)]
            )
          ] do
        assert {:ok, %Message{}} = Messages.create(client, params(64_000))
      end
    end
  end

  test "create/2 expands a tools: module into the tool list the API expects" do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw_body)

      assert body["tools"] == [
               %{
                 "name" => "add",
                 "description" => "Adds two numbers.",
                 "input_schema" => %{
                   "type" => "object",
                   "properties" => %{"a" => %{"type" => "number"}, "b" => %{"type" => "number"}},
                   "required" => ["a", "b"],
                   "additionalProperties" => false
                 }
               }
             ]

      Req.Test.json(conn, %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-opus-5",
        "content" => [%{"type" => "text", "text" => "ok"}],
        "stop_reason" => "end_turn",
        "stop_sequence" => nil,
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      })
    end)

    params = %{
      model: "claude-opus-5",
      max_tokens: 1024,
      tools: Tools,
      messages: [%{role: "user", content: "add 1 and 2"}]
    }

    assert {:ok, _message} = Messages.create(client(), params)
  end

  test "create/2 sends an MCP server struct as the map the API takes" do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw_body)

      assert body["mcp_servers"] == [
               %{
                 "type" => "url",
                 "name" => "github",
                 "url" => "https://api.githubcopilot.com/mcp/",
                 "authorization_token" => "ghp_secret_value"
               }
             ]

      Req.Test.json(conn, %{
        "id" => "msg_1",
        "type" => "message",
        "role" => "assistant",
        "model" => "claude-opus-5",
        "content" => [%{"type" => "text", "text" => "ok"}],
        "stop_reason" => "end_turn",
        "stop_sequence" => nil,
        "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
      })
    end)

    params = %{
      model: "claude-opus-5",
      max_tokens: 1024,
      mcp_servers: [
        %MCP.Server{
          name: "github",
          url: "https://api.githubcopilot.com/mcp/",
          authorization_token: "ghp_secret_value"
        }
      ],
      tools: [%{type: "mcp_toolset", mcp_server_name: "github"}],
      messages: [%{role: "user", content: "which issues are open?"}]
    }

    assert {:ok, _message} = Messages.create(client(), params)
  end

  test "create/2 sends skill structs as the API names them, next to plain maps" do
    skill = Skill.decode(Fixtures.json!("skill"))
    pdf = %Skill{id: "pdf", source: "anthropic"}
    xlsx = %{type: "anthropic", skill_id: "xlsx", version: "latest"}

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)

      assert Jason.decode!(raw_body)["container"] == %{
               "id" => "container_1",
               "skills" => [
                 %{"type" => "custom", "skill_id" => "skill_01N2DPTyA5rX6fXvakHms93e"},
                 %{"type" => "anthropic", "skill_id" => "pdf"},
                 %{"type" => "anthropic", "skill_id" => "xlsx", "version" => "latest"}
               ]
             }

      Req.Test.json(conn, Fixtures.json!("message"))
    end)

    params = %{
      model: "claude-opus-5",
      max_tokens: 1024,
      container: %{id: "container_1", skills: [skill, pdf, xlsx]},
      messages: [%{role: "user", content: "Make my expense report."}]
    }

    assert {:ok, _message} = Messages.create(client(), params)
  end

  test "create/2 returns a Claudex.Error for a non-2xx response" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{
        "type" => "error",
        "error" => %{"type" => "rate_limit_error", "message" => "Rate limited"},
        "request_id" => "req_1"
      })
    end)

    params = %{model: "claude-opus-5", max_tokens: 1024, messages: []}

    assert {:error, %Error{type: :rate_limit, message: "Rate limited", request_id: "req_1"}} =
             Messages.create(client(), params)
  end

  test "create/2 rejects stream: true and points at the streaming functions" do
    params = %{
      model: "claude-opus-5",
      max_tokens: 1024,
      stream: true,
      messages: [%{role: "user", content: "Hello"}]
    }

    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.create(client(), params)

    assert message =~ "stream!/2 or stream_to/3"
  end

  test "create/2 validates required params without making a request" do
    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.create(client(), %{model: "claude-opus-5"})

    assert message =~ "messages"
    assert message =~ "max_tokens"
  end

  test "create/2 says when a required param has a string key" do
    params = %{"model" => "claude-opus-5", "max_tokens" => 16, "messages" => []}

    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.create(client(), params)

    assert message =~ ~s("model")
    assert message =~ ~s("messages")
    assert message =~ "atom keys"
    refute message =~ "missing"
  end

  test "create/2 refuses a string key next to its atom twin" do
    params = %{"model" => "claude-opus-5", model: "claude-opus-5", max_tokens: 16, messages: []}

    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.create(client(), params)

    assert message =~ ~s("model")
  end

  test "create/2 refuses a string key for a param it doesn't read" do
    params = %{"temperature" => 0.5, model: "claude-opus-5", max_tokens: 16, messages: []}

    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.create(client(), params)

    assert message =~ ~s("temperature")
  end

  test "count_tokens/2 refuses system given under a string key" do
    params = %{
      "system" => [%Claudex.ContentBlock.Text{text: "Be brief."}],
      model: "claude-opus-5",
      messages: [Message.user("hi")]
    }

    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.count_tokens(client(), params)

    assert message =~ ~s("system")
  end

  test "count_tokens/2 sends system blocks given as structs as the maps the API takes" do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)

      assert Jason.decode!(raw_body)["system"] == [
               %{"type" => "text", "text" => "Be brief."},
               %{
                 "type" => "text",
                 "text" => "Answer in French.",
                 "cache_control" => %{"type" => "ephemeral"}
               }
             ]

      Req.Test.json(conn, %{"input_tokens" => 9})
    end)

    params = %{
      model: "claude-opus-5",
      system: [
        %Claudex.ContentBlock.Text{text: "Be brief."},
        %{type: "text", text: "Answer in French.", cache_control: %{type: "ephemeral"}}
      ],
      messages: [Message.user("hi")]
    }

    assert {:ok, 9} = Messages.count_tokens(client(), params)
  end

  test "count_tokens/2 returns the input token count" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.request_path == "/v1/messages/count_tokens"

      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw_body)

      assert body["model"] == "claude-opus-5"
      assert body["messages"] == [%{"role" => "user", "content" => "Hello"}]
      refute Map.has_key?(body, "stream")

      Req.Test.json(conn, %{"input_tokens" => 14})
    end)

    params = %{model: "claude-opus-5", messages: [%{role: "user", content: "Hello"}]}

    assert {:ok, 14} = Messages.count_tokens(client(), params)
  end

  test "count_tokens/2 needs only model and messages" do
    assert {:error, %Error{type: :bad_request, message: message}} =
             Messages.count_tokens(client(), %{model: "claude-opus-5"})

    assert message =~ "messages"
    refute message =~ "max_tokens"
  end

  test "count_tokens/2 expands a tools: module like create/2 does" do
    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw_body)

      assert [%{"name" => "add"}] = body["tools"]

      Req.Test.json(conn, %{"input_tokens" => 92})
    end)

    params = %{
      model: "claude-opus-5",
      tools: Tools,
      messages: [%{role: "user", content: "What is 12 plus 30?"}]
    }

    assert {:ok, 92} = Messages.count_tokens(client(), params)
  end

  test "count_tokens/2 reports an API error" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn
      |> Plug.Conn.put_status(400)
      |> Req.Test.json(%{
        "type" => "error",
        "error" => %{"type" => "invalid_request_error", "message" => "max_tokens is not allowed"}
      })
    end)

    params = %{model: "claude-opus-5", messages: [%{role: "user", content: "Hello"}]}

    assert {:error, %Error{type: :bad_request, message: "max_tokens is not allowed"}} =
             Messages.count_tokens(client(), params)
  end

  test "count_tokens/2 reports a reply with no input_tokens" do
    Req.Test.stub(__MODULE__, fn conn -> Req.Test.json(conn, %{"foo" => 1}) end)

    params = %{model: "claude-opus-5", messages: [%{role: "user", content: "Hello"}]}

    assert {:error, %Error{type: :stream}} = Messages.count_tokens(client(), params)
  end

  describe "output_config" do
    defp echo_body do
      test_pid = self()

      Req.Test.stub(__MODULE__, fn conn ->
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:body, Jason.decode!(raw_body)})

        Req.Test.json(conn, %{"input_tokens" => 1})
      end)
    end

    test "a struct module becomes the schema the API expects" do
      echo_body()

      params = %{
        model: "claude-opus-5",
        messages: [Message.user("hi")],
        output_config: %{format: Ticket}
      }

      assert {:ok, 1} = Messages.count_tokens(client(), params)

      assert_received {:body, body}

      assert %{"type" => "json_schema", "schema" => schema} = body["output_config"]["format"]
      assert schema["type"] == "object"
      assert schema["properties"]["title"] == %{"type" => "string"}
    end

    test "format: nil is the absence of a format, not a module" do
      echo_body()

      params = %{
        model: "claude-opus-5",
        messages: [Message.user("hi")],
        output_config: %{effort: "high", format: nil}
      }

      assert {:ok, 1} = Messages.count_tokens(client(), params)

      assert_received {:body, body}
      assert body["output_config"] == %{"effort" => "high", "format" => nil}
    end

    test "a schema written by hand goes as it is" do
      echo_body()

      format = %{type: "json_schema", schema: %{type: "object", properties: %{}}}

      params = %{
        model: "claude-opus-5",
        messages: [Message.user("hi")],
        output_config: %{format: format, effort: "high"}
      }

      assert {:ok, 1} = Messages.count_tokens(client(), params)

      assert_received {:body, body}

      # Untouched: no additionalProperties added, effort still alongside it.
      assert body["output_config"] == %{
               "format" => %{
                 "type" => "json_schema",
                 "schema" => %{"type" => "object", "properties" => %{}}
               },
               "effort" => "high"
             }
    end
  end
end
