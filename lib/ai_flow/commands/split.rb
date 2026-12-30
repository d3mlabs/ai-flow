# typed: strict
# frozen_string_literal: true

module AiFlow
  module Commands
    # /split — decompose a plan into nodes. The split is dev's, and its
    # stage is the plan's own `## Subtasks` section (plans#137): bare
    # `dev plan split <owner/repo#n>` has the agent propose the
    # decomposition from the plan's body and writes the proposal into the
    # section, marked `staged`, one line per node; `dev plan split <ref>
    # --apply` creates the staged nodes as sub-issues with their
    # `blocked_by` edges (a human's step labelled `manual` and assigned to
    # the champion), holding the plan first when it is not held, and
    # rewrites the section as the map of slugs to issues, marked
    # `applied`. ai-flow runs the verb the comment spells in the job's
    # checkout, then reads the section back off the issue — the checkout
    # is thrown away, the issue is what the reader has — and renders it on
    # the result comment with dev's transcript; after an apply, the checks
    # (`dev plan graph <ref> --check --json`) follow on the comment and
    # the job summary. A staged plan fails the check by design, and dev
    # judged the stage before writing it, so a stage ends on no checks.
    #
    # `--dry` was the stage's old spelling and is refused naming the two
    # that stand. `--model <id>` names the proposal's model. The plan's
    # body is the spec: an instruction or a quote on the command is
    # refused.
    class Split
      extend T::Sig

      # The split did not complete. Dispatcher reports these as the ⚠️ panel.
      class Error < StandardError; end

      # The command carried an instruction: the body is the spec.
      class InstructionError < Error; end

      # `--dry` was the stage's spelling before the bare verb became it.
      class DryFlagError < Error; end

      # dev's split ended well, but the plan's `## Subtasks` does not read
      # as the verb should have left it: the reply would say something the
      # issue does not.
      class SectionError < Error; end

      APPLY_FLAG = "--apply"
      DRY_FLAG = "--dry"
      MODEL_OPTION = "model"

      # How many of dev's last lines ride into the failure panel; the whole
      # stream is in the job log.
      FAILURE_TAIL_LINES = 8

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub] where the section is read back from
      # @param result_writer [AiFlow::ResultWriter]
      # @param executor [AiFlow::Executor]
      # @param workdir [String] the job's checkout — dev's split runs the
      #   agent and renders its drafts in it
      # @param checks [AiFlow::PlanChecks] the checks section an apply ends on
      sig do
        params(
          context: Context,
          github: GitHub,
          result_writer: ResultWriter,
          executor: Executor,
          workdir: String,
          checks: PlanChecks,
        ).void
      end
      def initialize(context:, github:, result_writer:, executor:, workdir:, checks:)
        @context = context
        @github = github
        @result_writer = result_writer
        @executor = executor
        @workdir = workdir
        @checks = checks
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      # @raise [InstructionError] when the command carries text
      # @raise [DryFlagError] on `--dry`
      # @raise [Error] when dev's split failed
      # @raise [SectionError] when the section is not in the state the verb leaves
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        refuse_instruction!(segment)
        refuse_dry!(segment)
        apply = segment.flags.include?(APPLY_FLAG)
        expected = apply ? PlanSubtasks::State::Applied : PlanSubtasks::State::Staged

        ref = "#{@context.owner_repo}##{@context.number}"
        argv = ["dev", "plan", "split", ref]
        argv << APPLY_FLAG if apply
        model = segment.value_of(MODEL_OPTION)
        argv.push("--#{MODEL_OPTION}", model) if model

        lines = T.let([], T::Array[String])
        $stdout.puts "ai-flow: #{argv.join(" ")}"
        err, ok = T.unsafe(@executor).stream(*argv, chdir: @workdir) do |line|
          lines << line.chomp
          $stdout.puts line.chomp
        end
        raise Error, "`#{argv.join(" ")}` failed:\n#{tail(lines, err)}" unless ok

        issue = @github.issue(@context.owner_repo, @context.number)
        subtasks = PlanSubtasks.parse(issue.body)
        unless subtasks && subtasks.state == expected
          raise SectionError,
            "`#{argv.join(" ")}` finished, but #{ref}'s `#{PlanSubtasks::HEADING}` is " \
              "#{subtasks ? subtasks.state.serialize : "absent"}, not #{expected.serialize} — see the job log."
        end

        blocks = [headline(argv, issue, subtasks), subtasks.entries.map { |entry| "- #{entry}" }.join("\n")]
        blocks << ["<details><summary>dev plan split</summary>", "", "```", *lines, "```", "", "</details>"].join("\n") unless lines.empty?
        if apply
          checks = @checks.report(ref)
          blocks << checks unless checks.empty?
        end
        @result_writer.write(@context, [[segment, blocks.join("\n\n")]])
      end

      private

      # @param argv [Array<String>] the verb as run
      # @param issue [GitHub::Issue] the plan, as read back
      # @param subtasks [PlanSubtasks] its section, as read back
      # @return [String] the ✅ line: the verb, the count, the issue linked
      sig { params(argv: T::Array[String], issue: GitHub::Issue, subtasks: PlanSubtasks).returns(String) }
      def headline(argv, issue, subtasks)
        count = subtasks.entries.size
        nodes = "#{count} node#{"s" unless count == 1}"
        section = "[#{issue.repo}##{issue.number}](#{issue.html_url})'s `#{PlanSubtasks::HEADING}`"
        state = subtasks.state
        case state
        when PlanSubtasks::State::Staged
          "✅ **/split** — `#{argv.join(" ")}` staged #{nodes} in #{section} — review the section there, then `/split #{APPLY_FLAG}`."
        when PlanSubtasks::State::Applied
          "✅ **/split** — `#{argv.join(" ")}` applied #{section} — #{nodes}:"
        else
          T.absurd(state)
        end
      end

      # @param segment [CommentParser::Segment]
      # @raise [InstructionError]
      sig { params(segment: CommentParser::Segment).void }
      def refuse_instruction!(segment)
        return if segment.instruction_after(MODEL_OPTION).empty? && segment.quote.nil?

        raise InstructionError,
          "/split takes no instruction — the plan's body is the spec the split reads. " \
          "Edit the body (`dev plan pull` / `dev plan push`), then `/split` again."
      end

      # @param segment [CommentParser::Segment]
      # @raise [DryFlagError]
      sig { params(segment: CommentParser::Segment).void }
      def refuse_dry!(segment)
        return unless segment.flags.include?(DRY_FLAG)

        raise DryFlagError,
          "/split #{DRY_FLAG} is gone: `/split` stages the proposal in the plan's `#{PlanSubtasks::HEADING}`, " \
            "and `/split #{APPLY_FLAG}` applies it."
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
