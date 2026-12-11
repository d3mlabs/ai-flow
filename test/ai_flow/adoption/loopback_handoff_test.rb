# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "net/http"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::LoopbackHandoffTest < Minitest::Test
  # The browser's side of one request, as a plain HTTP client.
  def get(url)
    Net::HTTP.get_response(URI.parse(url))
  end

  test "Request.parse reads the path and the decoded query of a request line" do
    Expect
    request = AiFlow::Adoption::LoopbackHandoff::Request.parse(line)
    request.path == path
    request.query == query

    Where
    line                                                      | path        | query
    "GET /callback?code=abc%20def&state=s HTTP/1.1"           | "/callback" | { "code" => "abc def", "state" => "s" }
    "GET / HTTP/1.1"                                          | "/"         | {}
    "GET /favicon.ico HTTP/1.1"                               | "/favicon.ico" | {}
    "GET /callback HTTP/1.1"                                  | "/callback" | {}
  end

  test "the urls do not exist before the handoff is open" do
    Given
    handoff = AiFlow::Adoption::LoopbackHandoff.new

    When "asking before opening"
    before = -> { handoff.url }

    Then
    error = assert_raises(AiFlow::Adoption::LoopbackHandoff::NotOpenError) { before.call }
    error.message == "the loopback handoff is not open"

    Cleanup
    nil
  end

  test "once open, both urls name the kernel's loopback port" do
    Given
    handoff = AiFlow::Adoption::LoopbackHandoff.new

    When
    handoff.open

    Then
    handoff.port.positive?
    handoff.url == "http://127.0.0.1:#{handoff.port}/"
    handoff.callback_url == "http://127.0.0.1:#{handoff.port}/callback"

    Cleanup
    handoff.close
  end

  test "await serves the page at /, 404s a stray request, and returns the code the callback carries" do
    Given "an open handoff and a browser on another thread"
    handoff = AiFlow::Adoption::LoopbackHandoff.new(timeout_seconds: 5)
    handoff.open
    responses = []
    browser = Thread.new do
      responses << get(handoff.url)
      responses << get("#{handoff.url}favicon.ico")
      responses << get("#{handoff.callback_url}?code=tempcode")
    end

    When "waiting for the callback"
    code = handoff.await(page: "<p>the form</p>")
    browser.join

    Then "the page, the miss and the done page came back in that order, and the code is the callback's"
    code == "tempcode"
    responses.map(&:code) == ["200", "404", "200"]
    responses.fetch(0).body == "<p>the form</p>"
    responses.fetch(2).body.force_encoding("UTF-8") == AiFlow::Adoption::LoopbackHandoff::DONE_PAGE

    Cleanup
    handoff.close
  end

  test "a callback without a code is refused and the wait goes on until one arrives" do
    Given
    handoff = AiFlow::Adoption::LoopbackHandoff.new(timeout_seconds: 5)
    handoff.open
    responses = []
    browser = Thread.new do
      responses << get(handoff.callback_url)
      responses << get("#{handoff.callback_url}?code=second")
    end

    When
    code = handoff.await(page: "")
    browser.join

    Then
    responses.map(&:code) == ["400", "200"]
    code == "second"

    Cleanup
    handoff.close
  end

  test "await raises TimeoutError when no browser comes back within the budget" do
    Given "a handoff nobody will call"
    handoff = AiFlow::Adoption::LoopbackHandoff.new(timeout_seconds: 0.05)
    handoff.open

    When
    wait = -> { handoff.await(page: "") }

    Then
    error = assert_raises(AiFlow::Adoption::LoopbackHandoff::TimeoutError) { wait.call }
    error.message.include?("0.05s")

    Cleanup
    handoff.close
  end
end
