# typed: strict
# frozen_string_literal: true

module AiFlow
  # Reads a plan's graph from dev — `dev plan graph <ref> --json`, with
  # `--deep` for a root's sub-plan descendants and `--check` for the
  # findings — through the Executor seam. dev prints the graph on stdout
  # whatever the checks found (a failure is the exit status and a stderr
  # line), so the snapshot is read regardless and its `checks` carry the
  # verdict.
  class PlanGraphReader
    extend T::Sig

    # dev printed no graph: the verb is missing (an older dev), the ref
    # did not resolve, or dev could not read the issue.
    class ReadError < StandardError; end

    # @param executor [AiFlow::Executor]
    # @param workdir [String] a git checkout with an `origin` remote —
    #   dev resolves refs relative to it
    sig { params(executor: Executor, workdir: String).void }
    def initialize(executor:, workdir:)
      @executor = executor
      @workdir = workdir
    end

    # @param ref [String] a full `owner/repo#n`
    # @param deep [Boolean] include sub-plan descendants
    # @param check [Boolean] run the checks
    # @return [AiFlow::PlanGraph]
    # @raise [ReadError] when dev printed no graph
    sig { params(ref: String, deep: T::Boolean, check: T::Boolean).returns(PlanGraph) }
    def snapshot(ref, deep: false, check: false)
      argv = ["dev", "plan", "graph", ref, "--json"]
      argv << "--deep" if deep
      argv << "--check" if check
      out, err, ok = @executor.capture(*argv, chdir: @workdir)
      parse(argv, out, err, ok)
    end

    private

    # @param argv [Array<String>] the command, for the error
    # @param out [String] dev's stdout
    # @param err [String] dev's stderr
    # @param ok [Boolean] dev's exit status
    # @return [AiFlow::PlanGraph]
    # @raise [ReadError]
    sig { params(argv: T::Array[String], out: String, err: String, ok: T::Boolean).returns(PlanGraph) }
    def parse(argv, out, err, ok)
      PlanGraph.parse(out)
    rescue PlanGraph::SchemaError => e
      detail = err.strip.empty? ? e.message : err.strip
      raise ReadError, "`#{argv.join(" ")}` #{ok ? "printed no graph" : "failed"}: #{detail}"
    end
  end
end
