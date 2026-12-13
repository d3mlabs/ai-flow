# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/acp"

transform!(RSpock::AST::Transformation)
class AiFlow::AcpClientTest < Minitest::Test
  # Runs a client conversation against a FakeAcpServer over real pipes,
  # returning [stop_reason, server, updates, decisions_seen].
  def converse(server, prompt: "do it", cwd: "/work", model: nil, decision: :allow)
    client_reads, server_writes = IO.pipe
    server_reads, client_writes = IO.pipe
    thread = Thread.new { server.serve(server_reads, server_writes) }
    updates = []
    permission_params = []
    client = AiFlow::AcpClient.new(
      input: client_reads,
      output: client_writes,
      on_update: ->(params) { updates << params },
      on_permission: lambda { |params|
        permission_params << params
        decision
      },
    )
    stop_reason = client.run(prompt: prompt, cwd: cwd, model: model)
    [stop_reason, updates, permission_params]
  ensure
    [client_writes, client_reads, server_writes, server_reads].each do |io|
      io&.close unless io&.closed?
    end
    thread&.join(5)
  end

  test "the happy path: initialize, session, prompt; updates stream to the callback" do
    Given "a server scripted with one message chunk"
    server = FakeAcpServer.new(result_text: "the answer")

    When "conversing"
    stop_reason, updates, _permissions = converse(server)

    Then "the protocol ran in order and the chunk reached the callback"
    stop_reason == "end_turn"
    server.requests == ["initialize", "session/new", "session/prompt"]
    server.prompt_texts == ["do it"]
    updates.map { |u| u.dig("update", "sessionUpdate") } == ["agent_message_chunk"]

    Cleanup
    nil
  end

  test "a configured model resolves through the catalog into session/set_model" do
    Given "a server with the default catalog"
    server = FakeAcpServer.new

    When "conversing with a model handle matching a catalog name"
    converse(server, model: "gpt-6-nova")

    Then "set_model carried the catalog's modelId"
    server.set_model_ids == ["gpt-6-nova[reasoning=high]"]

    Cleanup
    nil
  end

  test "no model means no set_model call — the account default rides" do
    Given
    server = FakeAcpServer.new

    When "conversing without a model"
    converse(server, model: nil)

    Then
    !server.requests.include?("session/set_model")

    Cleanup
    nil
  end

  test "an unknown model handle raises with the catalog listed" do
    Given
    server = FakeAcpServer.new

    When "conversing with a handle the catalog lacks"
    error = begin
      converse(server, model: "no-such-model")
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then "the error names the handle, the available names, and their modelIds — " \
         "the catalog dump is the only discovery surface (ai-flow#84: --list-models " \
         "ids are a different naming domain), so effort variants must be visible in it"
    T.must(error).message.include?("no-such-model")
    T.must(error).message.include?("claude-fable-5")
    T.must(error).message.include?("claude-fable-5[thinking=true,effort=high]")

    Cleanup
    nil
  end

  test "an ambiguous prefix raises rather than guessing" do
    Given "a catalog where the handle prefixes two models"
    server = FakeAcpServer.new

    When
    error = begin
      converse(server, model: "gpt-6")
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then "gpt-6 matches gpt-6-nova and gpt-6-nova-mini"
    T.must(error).message.include?("ambiguous")

    Cleanup
    nil
  end

  test "a unique prefix resolves" do
    Given
    server = FakeAcpServer.new

    When "conversing with a handle that uniquely prefixes one name"
    converse(server, model: "claude")

    Then
    server.set_model_ids == ["claude-fable-5[thinking=true,effort=high]"]

    Cleanup
    nil
  end

  test "an allow decision answers the allow_once option" do
    Given "a server that asks permission once"
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "rm -rf build" }, "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
    ])

    When "conversing with an allowing policy"
    _stop, _updates, permissions = converse(server, decision: :allow)

    Then "the server recorded allow-once and the callback saw the request"
    server.permission_answers == ["allow-once"]
    permissions.map { |p| p.dig("toolCall", "title") } == ["rm -rf build"]

    Cleanup
    nil
  end

  test "a reject decision answers the reject_once option" do
    Given
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "rm -rf build" }, "options" => FakeAcpServer::DEFAULT_PERMISSION_OPTIONS },
    ])

    When "conversing with a rejecting policy"
    converse(server, decision: :reject)

    Then
    server.permission_answers == ["reject-once"]

    Cleanup
    nil
  end

  test "an unknown agent request gets method-not-found and the run continues" do
    Given "a server that asks for a capability we declined"
    server = FakeAcpServer.new(extra_requests: [
      { "method" => "fs/read_text_file", "params" => { "path" => "/etc/hosts" } },
    ])

    When "conversing"
    stop_reason, _updates, _permissions = converse(server)

    Then "the client answered -32601 and the turn still completed"
    stop_reason == "end_turn"
    server.extra_answers.dig(0, "error", "code") == -32_601

    Cleanup
    nil
  end

  test "a permission request with no matching option raises rather than guessing" do
    Given "a rejecting policy against allow-only options"
    server = FakeAcpServer.new(permission_requests: [
      { "toolCall" => { "title" => "$ rm -rf" },
        "options" => [{ "optionId" => "allow-once", "kind" => "allow_once" }] },
    ])

    When
    error = begin
      converse(server, decision: :reject)
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then "the missing reject option is loud"
    T.must(error).message.include?("no reject option")

    Cleanup
    nil
  end

  test "non-JSON noise on the stream is skipped, never a crash" do
    Given "a server that emits junk before its updates"
    server = FakeAcpServer.new(junk_lines: ["not json at all", "{broken"])

    When "conversing"
    stop_reason, updates, _permissions = converse(server)

    Then "the junk vanished and the conversation completed"
    stop_reason == "end_turn"
    updates.length == 1

    Cleanup
    nil
  end

  test "a JSON-RPC error response raises ProtocolError with the method and message" do
    Given "a server that fails set_model"
    server = FakeAcpServer.new(error_on: { "session/set_model" => "model unavailable" })

    When
    error = begin
      converse(server, model: "claude-fable-5")
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then
    T.must(error).message.include?("session/set_model")
    T.must(error).message.include?("model unavailable")

    Cleanup
    nil
  end

  test "a stream that ends mid-request names what the agent printed before it ended — docker's exec failure arrives on stdout, as noise" do
    Given "a stream carrying one non-JSON line, then EOF"
    client_reads, server_writes = IO.pipe
    server_reads, client_writes = IO.pipe
    server_writes.puts "OCI runtime exec failed: exec failed: unable to start container process: exec: \"cursor-agent\": executable file not found in $PATH\r"
    server_writes.close
    client = AiFlow::AcpClient.new(
      input: client_reads, output: client_writes,
      on_update: ->(_params) { nil }, on_permission: ->(_params) { :allow },
    )

    When "running against it"
    error = begin
      client.run(prompt: "p", cwd: "/work", model: nil)
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then
    T.must(error).message ==
      "agent ended the stream during initialize; it printed: OCI runtime exec failed: exec failed: unable to start container process: exec: \"cursor-agent\": executable file not found in $PATH"

    Cleanup
    [client_reads, server_reads, client_writes].each { |io| io.close unless io.closed? }
  end

  test "a stream's end quotes only the last five noise lines — JSON that is not a message counts as noise, blank lines do not" do
    Given "a stream carrying seven noise lines (JSON scalars and arrays among them) and a blank one, then EOF"
    client_reads, server_writes = IO.pipe
    server_reads, client_writes = IO.pipe
    ["one", "[2]", "3", "four", "   ", "[\"five\"]", "six", "seven"].each { |line| server_writes.puts(line) }
    server_writes.close
    client = AiFlow::AcpClient.new(
      input: client_reads, output: client_writes,
      on_update: ->(_params) { nil }, on_permission: ->(_params) { :allow },
    )

    When "running against it"
    error = begin
      client.run(prompt: "p", cwd: "/work", model: nil)
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then
    T.must(error).message == "agent ended the stream during initialize; it printed: 3 | four | [\"five\"] | six | seven"

    Cleanup
    [client_reads, server_reads, client_writes].each { |io| io.close unless io.closed? }
  end

  test "stream EOF mid-conversation raises ProtocolError, not a hang" do
    Given "pipes with no server behind them"
    client_reads, server_writes = IO.pipe
    server_reads, client_writes = IO.pipe
    server_writes.close
    client = AiFlow::AcpClient.new(
      input: client_reads, output: client_writes,
      on_update: ->(_params) { nil }, on_permission: ->(_params) { :allow },
    )

    When "running against the closed stream"
    error = begin
      client.run(prompt: "p", cwd: "/work", model: nil)
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then "nothing printed, nothing quoted"
    T.must(error).message == "agent ended the stream during initialize"

    Cleanup
    [client_reads, server_reads, client_writes].each { |io| io.close unless io.closed? }
  end

  # ai-flow#225: a turn the CLI ends on its transport error is resumed by
  # a second prompt into the same session — the conversation stays in the
  # CLI's memory, so the session is opened once and prompted twice.
  test "a second turn goes into the open session: one session/new, two prompts" do
    Given "a server scripted with two turns and a client holding its pipes"
    server = FakeAcpServer.new(turns: [{ result_text: "first" }, { result_text: "second" }])
    client_reads, server_writes = IO.pipe
    server_reads, client_writes = IO.pipe
    thread = Thread.new { server.serve(server_reads, server_writes) }
    texts = []
    client = AiFlow::AcpClient.new(
      input: client_reads, output: client_writes,
      on_update: ->(params) { texts << params.dig("update", "content", "text") }, on_permission: ->(_params) { :allow },
    )

    When "running one turn, then taking another"
    first_stop = client.run(prompt: "do it", cwd: "/work", model: "gpt-6-nova")
    second_stop = client.turn(prompt: "go on")

    Then "the session was opened and its model set once; both prompts reached it in order"
    [first_stop, second_stop] == %w[end_turn end_turn]
    server.requests == ["initialize", "session/new", "session/set_model", "session/prompt", "session/prompt"]
    server.prompt_texts == ["do it", "go on"]
    texts == %w[first second]

    Cleanup
    [client_writes, client_reads, server_writes, server_reads].each { |io| io.close unless io.closed? }
    thread.join(5)
  end

  test "a turn before any session is a protocol error, not a prompt into nothing" do
    Given "a client whose session was never opened"
    client_reads, _server_writes = IO.pipe
    _server_reads, client_writes = IO.pipe
    client = AiFlow::AcpClient.new(
      input: client_reads, output: client_writes,
      on_update: ->(_params) { nil }, on_permission: ->(_params) { :allow },
    )

    When "taking a turn"
    error = begin
      client.turn(prompt: "go on")
      nil
    rescue AiFlow::AcpClient::ProtocolError => e
      e
    end

    Then
    T.must(error).message == "session/prompt before session/new: no open session"

    Cleanup
    [client_reads, client_writes].each { |io| io.close unless io.closed? }
  end
end
