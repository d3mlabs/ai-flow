# typed: strict
# frozen_string_literal: true

module AiFlow
  module Commands
    # /split — decompose a plan into nodes. The split is dev's: `dev plan
    # split <owner/repo#n>` has the agent propose the decomposition from
    # the plan's body, stages the drafts under the checkout's
    # `.cursor/plans/split/`, applies them as sub-issues with their
    # `blocked_by` edges (a human's step labelled `manual` and assigned to
    # the champion), and runs `graph --check` on the result. ai-flow runs
    # it in the job's checkout and renders what it printed, then the
    # checks — `dev plan graph <ref> --check --json` — on the result
    # comment and the job summary.
    #
    # `--dry` proposes and stages without applying; bare /split applies a
    # stage it finds, or proposes and applies. `--model <id>` names the
    # proposal's model. The plan's body is the spec: an instruction or a
    # quote on the command is refused.
    class Split
      extend T::Sig

      # The split did not complete. Dispatcher reports these as the ⚠️ panel.
      class Error < StandardError; end

      # The command carried an instruction: the body is the spec.
      class InstructionError < Error; end

      # `--apply` was the two-phase grammar's second verb; dev's stage is
      # applied by the bare verb.
      class ApplyFlagError < Error; end

      DRY_FLAG = "--dry"
      APPLY_FLAG = "--apply"
      MODEL_OPTION = "model"

      # How many of dev's last lines ride into the failure panel; the whole
      # stream is in the job log.
      FAILURE_TAIL_LINES = 8

      # @param context [AiFlow::Context]
      # @param result_writer [AiFlow::ResultWriter]
      # @param executor [AiFlow::Executor]
      # @param workdir [String] the job's checkout — dev's split stages and
      #   runs the agent in it
      # @param checks [AiFlow::PlanChecks] the checks section both surfaces get
      sig do
        params(
          context: Context,
          result_writer: ResultWriter,
          executor: Executor,
          workdir: String,
          checks: PlanChecks,
        ).void
      end
      def initialize(context:, result_writer:, executor:, workdir:, checks:)
        @context = context
        @result_writer = result_writer
        @executor = executor
        @workdir = workdir
        @checks = checks
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      # @raise [InstructionError] when the command carries text
      # @raise [ApplyFlagError] on `--apply`
      # @raise [Error] when dev's split failed
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        refuse_instruction!(segment)
        if segment.flags.include?(APPLY_FLAG)
          raise ApplyFlagError, "/split --apply is gone: bare /split applies the staged split, or proposes and applies one."
        end

        ref = "#{@context.owner_repo}##{@context.number}"
        argv = ["dev", "plan", "split", ref]
        argv << DRY_FLAG if segment.flags.include?(DRY_FLAG)
        model = segment.value_of(MODEL_OPTION)
        argv.push("--#{MODEL_OPTION}", model) if model

        lines = T.let([], T::Array[String])
        $stdout.puts "ai-flow: #{argv.join(" ")}"
        err, ok = T.unsafe(@executor).stream(*argv, chdir: @workdir) do |line|
          lines << line.chomp
          $stdout.puts line.chomp
        end
        raise Error, "`#{argv.join(" ")}` failed:\n#{tail(lines, err)}" unless ok

        headline = "✅ **/split** — `#{argv.join(" ")}` finished."
        transcript = lines.empty? ? [] : ["<details><summary>dev plan split</summary>", "", "```", *lines, "```", "", "</details>"]
        checks = @checks.report(ref)
        blocks = [headline]
        blocks << transcript.join("\n") unless transcript.empty?
        blocks << checks unless checks.empty?
        @result_writer.write(@context, [[segment, blocks.join("\n\n")]])
      end

      private

      # @param segment [CommentParser::Segment]
      # @raise [InstructionError]
      sig { params(segment: CommentParser::Segment).void }
      def refuse_instruction!(segment)
        return if segment.instruction_after(MODEL_OPTION).empty? && segment.quote.nil?

        raise InstructionError,
          "/split takes no instruction — the plan's body is the spec the split reads. " \
          "Edit the body (`dev plan pull` / `dev plan push`), then `/split` again."
      end

      # @param lines [Array<String>] dev's stdout, as streamed
      # @param err [String] dev's stderr
      # @return [String] the last lines of what dev said, stderr first
      sig { params(lines: T::Array[String], err: String).returns(String) }
      def tail(lines, err)
        said = err.split("\n").map(&:rstrip).reject(&:empty?)
        said = lines.reject(&:empty?) if said.empty?
        tail = said.last(FAILURE_TAIL_LINES)
        tail.unshift("…") if said.size > FAILURE_TAIL_LINES
        tail.empty? ? "see the job log" : "```\n#{tail.join("\n")}\n```"
      end
    end
  end
end
