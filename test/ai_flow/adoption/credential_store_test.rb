# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::CredentialStoreTest < Minitest::Test
  # One `dev cred` answer per call, in order; every argv and stdin kept.
  class DevExecutor < AiFlow::Executor
    attr_reader :argvs, :stdins

    def initialize(*results)
      @results = results
      @argvs = []
      @stdins = []
    end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      @argvs << argv
      @stdins << stdin
      @results.shift || raise("unexpected dev call: #{argv.join(" ")}")
    end
  end

  test "fetch runs dev cred get in the ai-flow namespace and answers the stored value without its newline" do
    Given
    executor = DevExecutor.new(["s3cr3t\n", "", true])
    store = AiFlow::Adoption::CredentialStore.new(executor: executor)

    When
    value = store.fetch("cursor_api_key")

    Then
    value == "s3cr3t"
    executor.argvs == [["dev", "cred", "get", "ai-flow", "cursor_api_key"]]

    Cleanup
    nil
  end

  test "fetch keeps a multi-line value whole: a PEM's inner lines, less the one trailing newline dev prints" do
    Given
    pem = "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----"
    store = AiFlow::Adoption::CredentialStore.new(executor: DevExecutor.new(["#{pem}\n", "", true]))

    Expect
    store.fetch("app/jp/private_key") == pem
  end

  test "fetch answers nil when dev reports the credential missing (its headless miss)" do
    Given "dev's MissingCredentialError on stderr, as a captured run gets it"
    stderr = "/…/credentials.rb:247:in 'prompt_and_store': ai-flow app/jp/id required. (Dev::Credentials::MissingCredentialError)\n"
    store = AiFlow::Adoption::CredentialStore.new(executor: DevExecutor.new(["", stderr, false]))

    Expect
    store.fetch("app/jp/id").nil?
  end

  test "fetch raises a typed error carrying dev's words on any other failure — dev absent, say" do
    Given
    store = AiFlow::Adoption::CredentialStore.new(executor: DevExecutor.new(["", "No such file or directory - dev", false]))

    When
    read = -> { store.fetch("app/jp/id") }

    Then
    error = assert_raises(AiFlow::Adoption::CredentialStore::Error) { read.call }
    error.message.include?("dev cred get ai-flow app/jp/id failed")
    error.message.include?("No such file or directory")

    Cleanup
    nil
  end

  test "store runs dev cred set with the value on stdin, never in argv" do
    Given
    executor = DevExecutor.new(["", "", true])
    store = AiFlow::Adoption::CredentialStore.new(executor: executor)

    When
    store.store("app/jp/private_key", "pem-text")

    Then
    executor.argvs == [["dev", "cred", "set", "ai-flow", "app/jp/private_key"]]
    executor.stdins == ["pem-text"]

    Cleanup
    nil
  end

  test "store raises a typed error when dev cred set fails" do
    Given
    store = AiFlow::Adoption::CredentialStore.new(executor: DevExecutor.new(["", "dev: unknown command set", false]))

    When
    write = -> { store.store("cursor_api_key", "v") }

    Then
    error = assert_raises(AiFlow::Adoption::CredentialStore::Error) { write.call }
    error.message.include?("dev cred set ai-flow cursor_api_key failed")
    !error.message.include?("v\n")

    Cleanup
    nil
  end

  test "an owner's App keys are spelled under app/<login>" do
    Expect
    AiFlow::Adoption::CredentialStore.app_key("JPDuchesne", "private_key") == "app/JPDuchesne/private_key"
  end
end
