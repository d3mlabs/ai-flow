# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/fakes"

transform!(RSpock::AST::Transformation)
class AiFlow::OrgInvariantsTest < Minitest::Test
  INVARIANTS_BODY = <<~BODY.strip
    - [design/single-responsibility] One reason to change per unit.
      → skills/single-responsibility/
    - [testing/test-hygiene] Real files in temp dirs, never mock the filesystem.
      → skills/test-hygiene/
  BODY

  test "prompt_block wraps what dev learnings invariants prints" do
    Given "a dev CLI printing the Tier-0 block"
    executor = FakeInvariantsExecutor.new(stdout: "#{INVARIANTS_BODY}\n")

    When "building the block"
    block = T.must(AiFlow::OrgInvariants.new(executor: executor).prompt_block)

    Then "the body rides inside ai-flow's framing, fetched via the command seam"
    block.include?("[design/single-responsibility]")
    block.include?("[testing/test-hygiene]")
    block.include?("ORG INVARIANTS")
    block.include?("~/.cursor/skills/")
    executor.argvs == [["dev", "learnings", "invariants"]]

    Cleanup
    nil
  end

  test "a machine where the command reports unavailability injects nothing, and says so on stderr" do
    Given "a dev CLI declining — unconfigured, never synced, or crashing under a leaked env (#44)"
    executor = FakeInvariantsExecutor.new(stderr: "cannot load such file -- cli/ui", ok: false)
    invariants = AiFlow::OrgInvariants.new(executor: executor)

    When "building the block"
    block = T.let(nil, T.nilable(String))
    _out, err = capture_io { block = invariants.prompt_block }

    Then "nothing injected, but the run log names the declining command and its error"
    block.nil?
    err.include?("dev learnings invariants")
    err.include?("cannot load such file -- cli/ui")

    Cleanup
    nil
  end

  test "a failed read is kept as the pass's failure, with the command's first stderr line" do
    Given "a dev CLI whose load fails in the checkout (dev#860: a rebase left markers in lib/)"
    executor = FakeInvariantsExecutor.new(stderr: "lib/dev/deps/accessor.rb:95: syntax error\nmore detail\n", ok: false)
    invariants = AiFlow::OrgInvariants.new(executor: executor)

    When "reading"
    capture_io { invariants.read! }

    Then "the failure names the first line only, and the block is absent"
    invariants.failure == "lib/dev/deps/accessor.rb:95: syntax error"
    invariants.prompt_block.nil?

    Cleanup
    nil
  end

  test "a success has no failure" do
    Given "a dev CLI printing the block"
    invariants = AiFlow::OrgInvariants.new(executor: FakeInvariantsExecutor.new(stdout: "#{INVARIANTS_BODY}\n"))

    When "reading"
    invariants.read!

    Then "no failure is kept"
    invariants.failure.nil?

    Cleanup
    nil
  end

  test "the command runs once: read! then prompt_block, twice, is one shell-out" do
    Given "a dev CLI printing the block"
    executor = FakeInvariantsExecutor.new(stdout: "#{INVARIANTS_BODY}\n")
    invariants = AiFlow::OrgInvariants.new(executor: executor)

    When "reading early, then building the prompt twice"
    invariants.read!
    first = invariants.prompt_block
    second = invariants.prompt_block

    Then "one argv, the same block each time"
    executor.argvs == [["dev", "learnings", "invariants"]]
    first == second
    T.must(first).include?("ORG INVARIANTS")

    Cleanup
    nil
  end

  test "a blank success injects nothing" do
    Given "a dev CLI printing only whitespace"
    executor = FakeInvariantsExecutor.new(stdout: "\n")

    When "building the block"
    block = AiFlow::OrgInvariants.new(executor: executor).prompt_block

    Then
    block.nil?

    Cleanup
    nil
  end
end
