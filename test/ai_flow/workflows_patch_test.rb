# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/value_semantics_assertions"

transform!(RSpock::AST::Transformation)
class AiFlow::WorkflowsPatchTest < Minitest::Test
  include ValueSemanticsAssertions

  DIFF = "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n" \
    "--- a/.github/workflows/ci.yml\n+++ b/.github/workflows/ci.yml\n@@ -1,2 +1,3 @@\n on: push\n \n+    extra: step\n"

  # The contract dev#1181 reads: the marker line, then a `diff` fence at
  # line start, the diff whole; the closing marker bounds the block on
  # this side.
  test "the section opens with dev's marker, folds the diff whole in a diff fence, and closes with the end marker" do
    Given "a patch whose last hunk line is a blank context line — one space, which a trim would drop"
    patch = AiFlow::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n@@ -1 +1,2 @@\n+on: push\n \n")

    Expect "the block dev reads, the diff byte-for-byte; the label and directory are the wall's names"
    patch.section == "<!-- dev-plan:workflows-patch -->\n<details><summary>the patch</summary>\n\n" \
                     "```diff\ndiff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n@@ -1 +1,2 @@\n+on: push\n \n```\n\n" \
                     "</details>\n<!-- /dev-plan:workflows-patch -->"
    AiFlow::WorkflowsPatch::LABEL == "workflows-patch"
    AiFlow::WorkflowsPatch::DIR == ".github/workflows"
  end

  test "the fence outruns any backtick run inside the diff, so a workflow script's backticks cannot close it" do
    Given "a diff adding a step whose shell holds a fenced block"
    patch = AiFlow::WorkflowsPatch.new(diff: "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\n+  run: echo '```sh'\n+  run: echo '````'\n")

    Expect "five backticks open and close the fence"
    patch.section.include?("\n`````diff\ndiff --git")
    patch.section.include?("'````'\n`````\n\n</details>")
  end

  test "a diff without its final newline gets one; blank text is the typed refusal" do
    When "building one from an unterminated diff and one from whitespace"
    terminated = AiFlow::WorkflowsPatch.new(diff: DIFF.chomp)
    error = assert_raises(AiFlow::WorkflowsPatch::EmptyPatchError) { AiFlow::WorkflowsPatch.new(diff: " \n") }

    Then "the diff ends in a newline, and the refusal names itself"
    terminated.diff == DIFF
    error.message == "the workflow patch is empty"
  end

  test "a patch is a value over its diff" do
    Expect "equality by diff, the terminating newline normalized"
    assert_value_semantics(
      AiFlow::WorkflowsPatch.new(diff: DIFF),
      equal_to: AiFlow::WorkflowsPatch.new(diff: DIFF.chomp),
      unequal_to: [AiFlow::WorkflowsPatch.new(diff: "#{DIFF}+    other: step\n")],
    )
  end
end
