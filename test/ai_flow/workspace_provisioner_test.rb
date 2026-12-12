# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "fileutils"
require "tmpdir"

transform!(RSpock::AST::Transformation)
class AiFlow::WorkspaceProvisionerTest < Minitest::Test
  REPO = "d3mlabs/demo"

  # Records what was streamed and where; `ok` is the install's verdict.
  # Subclasses the real class so sorbet-runtime's sig checks accept it.
  # `isolation` is the spawn strategy the verb is read from.
  class StreamingExecutor < AiFlow::Executor
    attr_reader :streamed, :isolation

    def initialize(ok: true, stderr: "", isolation: nil)
      @ok = ok
      @stderr = stderr
      @isolation = isolation
      @streamed = []
    end

    def stream(*argv, stdin: nil, chdir: nil, env: {}, isolate: false)
      @streamed << [argv.join(" "), chdir]
      yield "installing…" if block_given?
      [@stderr, @ok]
    end
  end

  def provisioner(executor)
    AiFlow::WorkspaceProvisioner.new(executor: executor)
  end

  test "a checkout carrying dev.yml is provisioned in place with dev deps install" do
    Given "a dev project checkout"
    dir = Dir.mktmpdir("ai-flow-provision-")
    File.write(File.join(dir, "dev.yml"), "name: demo\n")
    executor = StreamingExecutor.new

    When "provisioning"
    provisioner(executor).provision(REPO, dir)

    Then "one dev deps install ran, in that checkout"
    executor.streamed == [["dev deps install", dir]]

    Cleanup
    FileUtils.rm_rf(dir)
  end

  # plans#61 D2: under the container strategy the checkout is a
  # container's, and `dev up` is what brings that container up (and
  # installs inside it) before the agent is spawned into it; the host-user
  # strategy keeps the host-side install.
  test "the verb follows the spawn strategy: #{strategy} provisions with `#{verb}`" do
    Given "a dev project checkout and the strategy"
    dir = Dir.mktmpdir("ai-flow-provision-")
    File.write(File.join(dir, "dev.yml"), "name: demo\n")
    executor = StreamingExecutor.new(isolation: isolation)

    When "provisioning"
    stdout_text, = capture_io { provisioner(executor).provision(REPO, dir) }

    Then "that one verb ran in the checkout, and the job log names it"
    executor.streamed == [[verb, dir]]
    stdout_text.include?("ai-flow provision: #{verb} (#{REPO})")

    Cleanup
    FileUtils.rm_rf(dir) if dir

    Where
    strategy      | isolation                                                           | verb
    "none"        | nil                                                                 | "dev deps install"
    "HostUser"    | AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai") | "dev deps install"
    "Container"   | AiFlow::AgentIsolation::Container.new                               | "dev up"
  end

  test "a failed `dev up` names that verb, not the host-side one" do
    Given "a containerized checkout whose dev up fails"
    dir = Dir.mktmpdir("ai-flow-provision-")
    File.write(File.join(dir, "dev.yml"), "name: demo\n")
    executor = StreamingExecutor.new(ok: false, stderr: "image snappy-linux: not up\n",
      isolation: AiFlow::AgentIsolation::Container.new)

    When "provisioning"
    error = assert_raises(AiFlow::WorkspaceProvisioner::ProvisionError) do
      capture_io { provisioner(executor).provision(REPO, dir) }
    end

    Then
    error.message.include?("dev up failed")
    error.message.include?("image snappy-linux: not up")

    Cleanup
    FileUtils.rm_rf(dir) if dir
  end

  test "a checkout without dev.yml is not a dev project — nothing runs" do
    Given "a plain checkout"
    dir = Dir.mktmpdir("ai-flow-provision-")
    executor = StreamingExecutor.new

    When "provisioning"
    provisioner(executor).provision(REPO, dir)

    Then "no dev call"
    executor.streamed.empty?

    Cleanup
    FileUtils.rm_rf(dir)
  end

  test "a failed install is a typed error carrying the repo, the command and dev's stderr" do
    Given "a dev project whose install fails"
    dir = Dir.mktmpdir("ai-flow-provision-")
    File.write(File.join(dir, "dev.yml"), "name: demo\n")
    executor = StreamingExecutor.new(ok: false, stderr: "no such bottle\n")

    When "provisioning"
    error = assert_raises(AiFlow::WorkspaceProvisioner::ProvisionError) { provisioner(executor).provision(REPO, dir) }

    Then "the message names what a reader needs to act"
    error.message.include?(REPO)
    error.message.include?("dev deps install")
    error.message.include?("no such bottle")

    Cleanup
    FileUtils.rm_rf(dir)
  end
end
