# typed: strict
# frozen_string_literal: true

module AiFlow
  # The org invariants block a /build or /learn prompt carries into fresh
  # checkouts.
  #
  # In IDE sessions and long-lived checkouts, dev renders the always-on
  # invariants into .cursor/rules/org-invariants.mdc (dev's hooks own that
  # render). A /build worktree is created fresh — gitignored files don't
  # ride `git worktree add` — so the rendered rule is never there; the
  # prompt is the one surface we fully control, and this class splices the
  # block in.
  #
  # The block comes from `dev learnings invariants` — the read path's
  # command seam. Where invariants live (a git cache today, a derived cache
  # tomorrow) is dev's concern; ai-flow never reads dev's cache layout.
  #
  # The command is run once per pass, at `read!`, and the answer kept: in
  # dev's own repo `dev` is the checkout (dev#689), so the read must happen
  # before anything puts the working tree into a state dev cannot load — a
  # rebase stopped on conflict markers in lib/ (dev#860). A pass reads
  # before it rebases and the prompt builder takes the kept answer.
  #
  # A command that fails injects nothing, and the pass goes on — a machine
  # without the knowledge repo has no invariants to carry — but the failure
  # is kept as `failure` for the result panel to show the human: a pass
  # that ran without its invariants is never silent about it.
  class OrgInvariants
    extend T::Sig

    # @param executor [AiFlow::Executor] the subprocess boundary the dev CLI
    #   is driven through (same standing as gh/git/agent)
    sig { params(executor: Executor).void }
    def initialize(executor: Executor.new)
      @executor = executor
      @read = T.let(false, T::Boolean)
      @block = T.let(nil, T.nilable(String))
      @failure = T.let(nil, T.nilable(String))
    end

    # Run `dev learnings invariants` and keep its answer; later calls are
    # no-ops. Called by a pass before it changes the checkout.
    #
    # @return [void]
    sig { void }
    def read!
      return if @read

      @read = true
      out, err, ok = @executor.capture("dev", "learnings", "invariants")
      unless ok
        detail = err.strip.lines.first.to_s.strip
        detail = "exited without a message" if detail.empty?
        @failure = detail
        # Named in the run log too, so genuine breakage is visible from
        # Actions beside the panel line.
        $stderr.puts "ai-flow: org invariants not injected — `dev learnings invariants` failed: #{err.strip}"
        return
      end

      body = out.strip
      return if body.empty?

      @block = <<~BLOCK.strip
        ORG INVARIANTS — always-on engineering rules for this organization (this fresh checkout has no generated .cursor/rules/org-invariants.mdc render):

        #{body}

        Each → pointer is an on-demand skill installed under ~/.cursor/skills/ — read it before working in that entry's territory.
      BLOCK
    end

    # @return [String, nil] the prompt section carrying the invariants, nil
    #   when the command reports there is nothing to inject or failed
    sig { returns(T.nilable(String)) }
    def prompt_block
      read!
      @block
    end

    # @return [String, nil] why the invariants were not injected — the
    #   command's first stderr line — nil when it succeeded or was never read
    sig { returns(T.nilable(String)) }
    def failure
      @failure
    end
  end
end
