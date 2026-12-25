# typed: strict
# frozen_string_literal: true

module AiFlow
  # The workflow diff a /build pass left out of its commit. The App holds
  # no `workflows` permission (docs/attribution.md: a wall, not an
  # oversight), so a change under `.github/workflows/**` never rides an
  # App push: it travels as a patch in the pass's result comment, and an
  # operator pushes it with their own credentials — `dev plan
  # apply-workflows <pr>`, which reads the fenced diff under dev's
  # `<!-- dev-plan:workflows-patch -->` marker (dev#1181). While the patch
  # waits the PR carries the `workflows-patch` label: dev's board reads it
  # as 🧩 and no dependent stacks on the PR until the patch is pushed.
  #
  # The label and the marked block are two halves of one state, so one
  # type spells both: the label's name, the marker the block opens and
  # closes with, and the block itself.
  class WorkflowsPatch
    extend T::Sig
    include ValueEquality::Derived

    # The text has no diff in it.
    class EmptyPatchError < ArgumentError; end

    # The paths the App may not push.
    DIR = ".github/workflows"
    # The label a PR carries while its patch awaits an operator's push.
    LABEL = "workflows-patch"
    # The lines the marked block opens and closes with: the opener is what
    # `dev plan apply-workflows` looks for, the closer is this side's own
    # bound on the block.
    MARKER = "<!-- dev-plan:workflows-patch -->"
    END_MARKER = "<!-- /dev-plan:workflows-patch -->"
    # The fold the diff sits under — the summary dev's reader also accepts.
    SUMMARY = "<details><summary>the patch</summary>"
    # Fewest backticks a fence may have.
    MIN_FENCE = 3

    # @return [String] the unified diff, newline-terminated — what
    #   `git apply --index` reads
    sig { returns(String) }
    attr_reader :diff

    # @param diff [String] `git diff` output over the workflow paths
    # @raise [EmptyPatchError] on blank text
    sig { params(diff: String).void }
    def initialize(diff:)
      raise EmptyPatchError, "the workflow patch is empty" if diff.strip.empty?

      @diff = T.let(diff.end_with?("\n") ? diff : "#{diff}\n", String)
    end

    # The block the result comment carries: the marker, the diff folded
    # under a `<details>` in a `diff` fence, the closing marker. The fence
    # is longer than any backtick run inside the diff, so a workflow whose
    # script holds backticks cannot end the fence early; the reader takes
    # whatever fence opened the block. The diff is written whole: a
    # trailing context line for a blank line is one space, and a trim
    # would corrupt the patch.
    #
    # @return [String]
    sig { returns(String) }
    def section
      fence = "`" * [MIN_FENCE, longest_backtick_run + 1].max
      "#{MARKER}\n#{SUMMARY}\n\n#{fence}diff\n#{@diff}#{fence}\n\n</details>\n#{END_MARKER}"
    end

    sig { override.returns(T::Array[T.untyped]) }
    def equality_members
      [@diff]
    end

    private

    # @return [Integer] the longest run of backticks inside the diff; 0 without any
    sig { returns(Integer) }
    def longest_backtick_run
      @diff.scan(/`+/).map(&:size).max || 0
    end
  end
end
