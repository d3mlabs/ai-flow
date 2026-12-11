# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/adoption_fakes"
require "stringio"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::CursorApiKeyTest < Minitest::Test
  # Stdin with a terminal behind it: `noecho` yields itself, `gets` is the paste.
  class TtyInput < StringIO
    def tty?
      true
    end

    def noecho
      yield self
    end
  end

  def resolver(store: FakeCredentialStore.new, env: {}, input: StringIO.new, output: StringIO.new)
    AiFlow::Adoption::CursorApiKey.new(store: store, env: env, input: input, output: output)
  end

  test "the environment's key wins and touches neither the store nor the terminal" do
    Given
    store = FakeCredentialStore.new("cursor_api_key" => "stored")

    When
    key = resolver(store: store, env: { "CURSOR_API_KEY" => "from-env" }).resolve

    Then
    key == "from-env"
    store.fetched == []

    Cleanup
    nil
  end

  test "the stored key is answered without asking" do
    Given
    output = StringIO.new

    When
    key = resolver(store: FakeCredentialStore.new("cursor_api_key" => "stored"), input: TtyInput.new, output: output).resolve

    Then
    key == "stored"
    output.string == ""

    Cleanup
    nil
  end

  test "at a terminal with nothing stored, the key is asked for with echo off, then stored" do
    Given
    store = FakeCredentialStore.new
    output = StringIO.new

    When
    key = resolver(store: store, input: TtyInput.new("  pasted-key \n"), output: output).resolve

    Then "the question names where keys are made; the paste is stripped and kept"
    key == "pasted-key"
    store.values == { "cursor_api_key" => "pasted-key" }
    output.string.include?("https://cursor.com/dashboard?tab=integrations")
    output.string.include?("Paste the key: ")
    !output.string.include?("pasted-key")

    Cleanup
    nil
  end

  test "an empty paste stores nothing and answers nil" do
    Given
    store = FakeCredentialStore.new

    When
    key = resolver(store: store, input: TtyInput.new("\n")).resolve

    Then
    key.nil?
    store.values == {}

    Cleanup
    nil
  end

  test "no terminal and nothing stored is nil, nothing asked" do
    Given
    output = StringIO.new

    When
    key = resolver(input: StringIO.new, output: output).resolve

    Then
    key.nil?
    output.string == ""

    Cleanup
    nil
  end
end
