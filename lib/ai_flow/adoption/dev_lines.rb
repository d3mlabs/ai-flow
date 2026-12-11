# typed: strict
# frozen_string_literal: true

require "yaml"

module AiFlow
  class Adoption
    # The two lines in dev's files an adopting repo carries for ai-flow:
    # the `ai-flow` dependency pin in `dependencies.rb`, which is how the
    # job's `dev up` puts the dispatcher on the runner (ai-flow is not a
    # standalone tool), and the `agent` runner role in `dev.yml`, which
    # is what `dev runner register --role agent` enrols. Both are dev's
    # files in dev's vocabulary, and the pin's row is a placement
    # decision (which group, inside or outside an `image` block) that is
    # the adopter's: adopt reports each line, with its text, and writes
    # neither. The pin is checked the way it matters — asking dev whether
    # the dependency is installed — never by reading the Ruby.
    class DevLines
      extend T::Sig

      DEPENDENCY = "ai-flow"
      PIN_ROW = 'gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-*.zip"'
      ROLE_LINES = "runner_roles:\n  agent: { from: d3mlabs/ai-flow }"
      ROLE_FROM = "d3mlabs/ai-flow"
      DEV_YML = "dev.yml"
      DEPENDENCIES_RB = "dependencies.rb"

      # @param executor [AiFlow::Executor] runs `dev` in the checkout
      sig { params(executor: Executor).void }
      def initialize(executor:)
        @executor = executor
      end

      # @param checkout [String] the adopting repo's working tree
      # @return [Array<Outcome>] the pin's, then the role's
      sig { params(checkout: String).returns(T::Array[Outcome]) }
      def converge(checkout)
        [pin(checkout), role(checkout)]
      end

      private

      sig { params(checkout: String).returns(Outcome) }
      def pin(checkout)
        step = "#{DEPENDENCIES_RB} #{DEPENDENCY} pin"
        out, err, ok = @executor.capture("dev", "deps", "path", DEPENDENCY, chdir: checkout)
        return Outcome::Settled.new(step: step, detail: "installed by dev up at #{out.strip}") if ok

        Outcome::Finding.new(
          step: step,
          detail: "dev does not have #{DEPENDENCY} installed here (#{err.strip})",
          remedy: "add `#{PIN_ROW}` to #{DEPENDENCIES_RB}, in the group the agent host holds, then dev deps update #{DEPENDENCY} && dev up",
        )
      end

      sig { params(checkout: String).returns(Outcome) }
      def role(checkout)
        step = "#{DEV_YML} agent role"
        path = File.join(checkout, DEV_YML)
        return Outcome::Finding.new(step: step, detail: "no #{DEV_YML}", remedy: "the repo is not dev-managed; ai-flow's jobs run dev up") unless File.exist?(path)

        from = begin
          manifest = YAML.safe_load_file(path)
          manifest.is_a?(Hash) ? manifest.dig("runner_roles", "agent", "from") : nil
        rescue Psych::SyntaxError => e
          return Outcome::Finding.new(step: step, detail: "#{DEV_YML} is not valid YAML: #{e.message}", remedy: "fix the file")
        end
        return Outcome::Settled.new(step: step, detail: "agent role referenced from #{ROLE_FROM}") if from == ROLE_FROM

        Outcome::Finding.new(
          step: step,
          detail: from ? "agent role referenced from #{from}, not #{ROLE_FROM}" : "no agent runner role",
          remedy: "add to #{DEV_YML}:\n#{ROLE_LINES}\nthen dev runner register --role agent --slots K from this checkout on the agent host",
        )
      end
    end
  end
end
