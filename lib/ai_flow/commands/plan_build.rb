# typed: strict
# frozen_string_literal: true

module AiFlow
  module Commands
    # /build on an issue — a plan or one of its nodes. The build is dev's:
    # `dev plan build <owner/repo#n> --json` derives the graph, dispatches
    # what is ready as one plan job per node and, on a plan, stays to the
    # tally. ai-flow is the GitHub surface over that stream: the first
    # render is `dev plan graph <ref> --json --deep` (the whole subtree,
    # sub-plan descendants under their sub-plan's row), each stream event
    # is applied to it and the panel re-rendered in place on the command
    # comment — an edit, never a new comment, pinging nobody — and the one
    # notification a build sends is the comment posted on the `tally`
    # event, addressed to the requester.
    #
    # The issue's body is the spec: an instruction or a quote on the
    # command is refused, not passed along (a correction is a body edit).
    # `/build` is the bare verb — the subtree, never `--reach`; the upstream
    # closure is `dev plan build <ref> --reach` from a laptop. The checks
    # of `dev plan graph --check` gate the build: a failure refuses it,
    # quoted.
    class PlanBuild
      extend T::Sig

      # The build did not start, or the panel could not follow it.
      # Dispatcher reports these as the ⚠️ panel.
      class Error < StandardError; end

      # The command carried an instruction: the body is the spec.
      class InstructionError < Error; end

      # `dev plan graph --check` found failures: the plan does not build
      # until they are fixed, and they are quoted.
      class CheckFailureError < Error; end

      # The model for every node's agent pass, passed to `dev plan build
      # --model`. (`--split`, the flag the orchestrator used to take, is
      # accepted and ignored: a plan is built as a plan whatever it is
      # called.)
      MODEL_OPTION = "model"

      # The variable dev's hosted driver reads for who asked: its token is
      # the App's and cannot ask GitHub (`Dev::Plan::DispatchWorkflow::REQUESTER_ENV`).
      REQUESTER_ENV = "DEV_PLAN_REQUESTER"

      # @param context [AiFlow::Context]
      # @param github [AiFlow::GitHub]
      # @param result_writer [AiFlow::ResultWriter]
      # @param executor [AiFlow::Executor]
      # @param workdir [String] a directory dev runs in: made a git
      #   repository with the issue's repo as `origin` when it is not one
      #   (dev resolves refs through it)
      # @param summary_path [String, nil] the job summary file, for the
      #   latest panel; nil outside a job
      sig do
        params(
          context: Context,
          github: GitHub,
          result_writer: ResultWriter,
          executor: Executor,
          workdir: String,
          summary_path: T.nilable(String),
        ).void
      end
      def initialize(context:, github:, result_writer:, executor:, workdir:, summary_path: nil)
        @context = context
        @github = github
        @result_writer = result_writer
        @executor = executor
        @workdir = workdir
        @summary_path = summary_path
        @reader = T.let(PlanGraphReader.new(executor: executor, workdir: workdir), PlanGraphReader)
        @last_render = T.let(nil, T.nilable(String))
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      # @raise [InstructionError] when the command carries text
      # @raise [CheckFailureError] when the checks refuse the build
      # @raise [Error] when the driver failed
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        refuse_instruction!(segment)
        ensure_origin!
        ref = "#{@context.owner_repo}##{@context.number}"
        graph = @reader.snapshot(ref, deep: true, check: true)
        refuse_failures!(graph)

        publish(segment, graph)
        err, ok = stream_build(ref, graph, segment) do |event|
          publish(segment, graph) if graph.apply(event)
        end
        raise Error, "`dev plan build #{ref}` failed: #{first_line(err)}" unless ok

        tally = graph.tally
        notify(tally) if tally
      end

      private

      # @param segment [CommentParser::Segment]
      # @raise [InstructionError]
      sig { params(segment: CommentParser::Segment).void }
      def refuse_instruction!(segment)
        return if segment.instruction_after(MODEL_OPTION).empty? && segment.quote.nil?

        raise InstructionError,
          "/build takes no instruction — the issue's body is the spec, and issue comments are not context. " \
          "Edit the body (`dev plan pull` / `dev plan push`), then `/build` again."
      end

      # @param graph [AiFlow::PlanGraph]
      # @raise [CheckFailureError]
      sig { params(graph: PlanGraph).void }
      def refuse_failures!(graph)
        failures = graph.failures
        return if failures.empty?

        quoted = failures.map { |check| "- #{check.to_line}" }.join("\n")
        raise CheckFailureError,
          "`dev plan graph #{graph.plan} --check` found #{failures.size} failure#{failures.size == 1 ? "" : "s"} — " \
          "the plan does not build until fixed:\n\n#{quoted}"
      end

      # dev resolves `owner/repo#n` relative to the checkout it runs in and
      # needs an `origin` remote to do it; the thin `/build` job has no
      # checkout, so an empty directory becomes one naming the issue's repo.
      #
      # @return [void]
      # @raise [Error] when git could not set the repository up
      sig { void }
      def ensure_origin!
        _out, _err, inside = @executor.capture("git", "rev-parse", "--is-inside-work-tree", chdir: @workdir)
        unless inside
          _out, err, ok = @executor.capture("git", "init", "--quiet", chdir: @workdir)
          raise Error, "could not prepare a checkout for dev: #{first_line(err)}" unless ok
        end
        _out, _err, has_origin = @executor.capture("git", "remote", "get-url", "origin", chdir: @workdir)
        return if has_origin

        url = "https://github.com/#{@context.owner_repo}.git"
        _out, err, ok = @executor.capture("git", "remote", "add", "origin", url, chdir: @workdir)
        raise Error, "could not name #{url} as origin: #{first_line(err)}" unless ok
      end

      # Run the driver and hand each of its events to the block. A plan is
      # watched to its tally; a leaf's driver dispatches the node and exits
      # — its panel is the one ⏳ row, completed by the node's own terminal
      # mark, never edited afterwards.
      #
      # @param ref [String]
      # @param graph [AiFlow::PlanGraph] the snapshot, for the leaf test
      # @param segment [CommentParser::Segment] carries `--model`
      # @yieldparam event [Hash] a parsed build-stream event
      # @return [Array(String, Boolean)] dev's stderr and exit status
      sig do
        params(
          ref: String,
          graph: PlanGraph,
          segment: CommentParser::Segment,
          blk: T.proc.params(event: T::Hash[String, T.untyped]).void,
        ).returns([String, T::Boolean])
      end
      def stream_build(ref, graph, segment, &blk)
        argv = ["dev", "plan", "build", ref, "--json"]
        argv << "--watch" unless graph.leaf?(ref)
        model = segment.value_of(MODEL_OPTION)
        argv.push("--#{MODEL_OPTION}", model) if model
        env = { REQUESTER_ENV => @context.commenter_login.to_s }
        $stdout.puts "ai-flow: #{argv.join(" ")}"
        T.unsafe(@executor).stream(*argv, chdir: @workdir, env: env) do |line|
          event = PlanGraph.parse_event(line)
          if event
            yield event
          else
            $stdout.puts line.chomp
          end
        end
      end

      # Render the graph and edit it into the command comment when the
      # render changed; the job summary holds the latest render too.
      #
      # @param segment [CommentParser::Segment]
      # @param graph [AiFlow::PlanGraph]
      # @return [void]
      sig { params(segment: CommentParser::Segment, graph: PlanGraph).void }
      def publish(segment, graph)
        body = PlanPanel.new(graph: graph, headline: "/build").render
        return if body == @last_render

        @last_render = body
        @result_writer.write(@context, [[segment, body]])
        File.write(@summary_path, "#{body}\n") if @summary_path
      end

      # The one notification a build sends: a new comment under the panel,
      # addressed to the requester, with the tally's counts and the failed
      # refs. The panel itself pings nobody.
      #
      # @param tally [AiFlow::PlanGraph::Tally]
      # @return [void]
      sig { params(tally: PlanGraph::Tally).void }
      def notify(tally)
        requester = @context.commenter_login
        address = requester ? "@#{requester} " : ""
        failed = tally.failed.empty? ? "" : " (#{tally.failed.join(", ")})"
        text = "#{address}build of #{tally.plan} finished: #{tally.built.size} built, #{tally.failed.size} failed#{failed}"
        @github.post_issue_comment(@context.owner_repo, @context.number, text)
      end

      # @param text [String]
      # @return [String] the first non-blank line, or a pointer at the log
      sig { params(text: String).returns(String) }
      def first_line(text)
        text.lines.map(&:strip).find { |line| !line.empty? } || "see the job log"
      end
    end
  end
end
