# typed: strict
# frozen_string_literal: true

module AiFlow
  # Equips a checkout before an agent pass runs in it: a dev project (one
  # carrying dev.yml) gets its locked toolchain and gems through `dev deps
  # install`, dispatcher-side, so the agent never meets a half-equipped
  # workspace and a missing pin is a `WANTED:` rather than a brew edge the
  # agent no longer has (ai-flow#99, plans#26 scenario G). It runs
  # dispatcher-side, as the runner user — the user whose brew prefix the
  # box was converged for — so the agent's own later `dev up` finds
  # everything installed and has nothing to write. Every command that
  # spawns the agent in a checkout provisions it the same way — /build its
  # worktrees and clones, /edit the job checkout, /learn its worktree and
  # clone (ai-flow#140). A checkout without dev.yml is not a dev project
  # and needs nothing.
  #
  # Under the container strategy the checkout is a container's
  # (AgentIsolation#containerized_checkout?), and the verb is `dev up`:
  # the same one the job runs in its own checkout, idempotent, which
  # brings the checkout's persistent container up — the one the agent is
  # about to be spawned into — and runs the install inside it (plans#61
  # D2). `dev deps install` alone would equip the host side of a tree
  # whose commands run inside.
  class WorkspaceProvisioner
    extend T::Sig

    DEV_PROJECT_FILE = "dev.yml"

    # The verb for a host-side checkout: the locked toolchain and gems,
    # nothing brought up.
    DEPS_INSTALL = T.let(%w[dev deps install].freeze, T::Array[String])

    # The verb for a containerized checkout: the container up, the
    # install inside it.
    UP = T.let(%w[dev up].freeze, T::Array[String])

    # `dev deps install` (or `dev up`) failed; the agent must not run on
    # what is left.
    class ProvisionError < StandardError; end

    # @param executor [AiFlow::Executor] the process boundary
    sig { params(executor: Executor).void }
    def initialize(executor:)
      @executor = executor
    end

    # dev's install output streams to stdout as it happens: the job log is
    # ai-flow's observability surface and the run page follows stdout.
    #
    # @param repo [String] owner/repo, for the error message
    # @param checkout [String]
    # @return [void]
    # @raise [ProvisionError] when the install fails, carrying dev's stderr
    sig { params(repo: String, checkout: String).void }
    def provision(repo, checkout)
      return unless File.exist?(File.join(checkout, DEV_PROJECT_FILE))

      argv = verb
      $stdout.puts "ai-flow provision: #{argv.join(" ")} (#{repo})"
      # T.unsafe: splatting a runtime-chosen argv into stream's rest param
      # is beyond Sorbet's static splat support (srb.help/7019).
      err, ok = T.unsafe(@executor).stream(*argv, chdir: checkout) { |line| $stdout.puts(line) }
      return if ok

      raise ProvisionError, "#{repo} could not be provisioned — #{argv.join(" ")} failed: #{err.strip}"
    end

    private

    # @return [Array<String>] the dev verb the spawn strategy's checkout
    #   wants
    sig { returns(T::Array[String]) }
    def verb
      @executor.isolation&.containerized_checkout? ? UP : DEPS_INSTALL
    end
  end
end
