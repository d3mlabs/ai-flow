# typed: strict
# frozen_string_literal: true

module AiFlow
  class Adoption
    # The one line in dev's files an adopting repo carries for ai-flow:
    # the `ai-flow` dependency pin in `dependencies.rb`, which is how the
    # job's `dev up` puts the dispatcher on the runner (ai-flow is not a
    # standalone tool). The pin's row is a placement decision (which
    # group, inside or outside an `image` block) that is the adopter's:
    # adopt reports it, with its text, and never writes it. The pin is
    # checked the way it matters — asking dev whether the dependency is
    # installed — never by reading the Ruby. Nothing about runners is an
    # adopter's line: the pool that serves a repo is declared in its
    # owner's fleet, by the fleet's owner (plans#105).
    class DependencyPin
      extend T::Sig

      DEPENDENCY = "ai-flow"
      # The asset glob selects the tool's archive alone: a release also
      # carries `ai-flow-roles-<version>.zip`, which `ai-flow-*.zip` would
      # take too.
      PIN_ROW = 'gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-[0-9]*.zip"'
      DEPENDENCIES_RB = "dependencies.rb"

      # @param executor [AiFlow::Executor] runs `dev` in the checkout
      sig { params(executor: Executor).void }
      def initialize(executor:)
        @executor = executor
      end

      # @param checkout [String] the adopting repo's working tree
      # @return [Outcome] settled when dev has ai-flow installed there, a
      #   finding with the row to add otherwise
      sig { params(checkout: String).returns(Outcome) }
      def converge(checkout)
        step = "#{DEPENDENCIES_RB} #{DEPENDENCY} pin"
        out, err, ok = @executor.capture("dev", "deps", "path", DEPENDENCY, chdir: checkout)
        return Outcome::Settled.new(step: step, detail: "installed by dev up at #{out.strip}") if ok

        Outcome::Finding.new(
          step: step,
          detail: "dev does not have #{DEPENDENCY} installed here (#{err.strip})",
          remedy: "add `#{PIN_ROW}` to #{DEPENDENCIES_RB}, in the group the agent host holds, then dev deps update #{DEPENDENCY} && dev up",
        )
      end
    end
  end
end
