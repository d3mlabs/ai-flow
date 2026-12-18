# typed: strict
# frozen_string_literal: true

require "yaml"

module AiFlow
  class Adoption
    # The two lines in dev's files an adopting repo carries for ai-flow:
    # the `ai-flow` dependency pin in `dependencies.rb`, which is how the
    # job's `dev up` puts the dispatcher on the runner (ai-flow is not a
    # standalone tool), and the `agent` runner role in `dev.yml`, which
    # is what `dev runner grant` and `dev runner register --role agent`
    # read from the checkout. Both are dev's files in dev's vocabulary.
    # The pin's row is a placement decision (which group, inside or
    # outside an `image` block) that is the adopter's: adopt reports it,
    # with its text, and never writes it. The pin is checked the way it
    # matters — asking dev whether the dependency is installed — never by
    # reading the Ruby. The role has one spelling, a reference to
    # ai-flow's own declaration, so adopt writes it: appended as a block
    # when the file declares no roles, which keeps the adopter's comments
    # and layout untouched. A file that already declares roles is the
    # adopter's to edit inside, and a role the repo declared differently
    # is never rewritten; both are reported with the line to add.
    class DevLines
      extend T::Sig

      DEPENDENCY = "ai-flow"
      # The asset glob selects the tool's archive alone: a release also
      # carries `ai-flow-roles-<version>.zip`, which `ai-flow-*.zip` would
      # take too.
      PIN_ROW = 'gh "d3mlabs/ai-flow", "^1", assets: "ai-flow-[0-9]*.zip"'
      ROLE_FROM = "d3mlabs/ai-flow"
      ROLE_LINES = T.let("runner_roles:\n  agent: { from: #{ROLE_FROM} }".freeze, String)
      # What is appended to a dev.yml without roles: the reference under a
      # comment naming the two verbs that read it.
      ROLE_BLOCK = T.let(
        "# ai-flow's agent role as this repo's lane: `dev runner grant` admits the repo to\n" \
          "# the pool, `dev runner register --role agent` enrols slots of its own.\n#{ROLE_LINES}\n".freeze,
        String,
      )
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

        manifest = begin
          YAML.safe_load_file(path)
        rescue Psych::SyntaxError => e
          return Outcome::Finding.new(step: step, detail: "#{DEV_YML} is not valid YAML: #{e.message}", remedy: "fix the file")
        end
        return append_role(path, step) unless manifest.is_a?(Hash) && manifest.key?("runner_roles")

        roles = manifest["runner_roles"]
        agent = roles.is_a?(Hash) ? roles["agent"] : nil
        from = agent.is_a?(Hash) ? agent["from"] : nil
        return Outcome::Settled.new(step: step, detail: "agent role referenced from #{ROLE_FROM}") if from == ROLE_FROM
        return Outcome::Settled.new(step: step, detail: "agent role declared here") if agent && from.nil?

        if from
          Outcome::Finding.new(
            step: step, detail: "agent role referenced from #{from}, not #{ROLE_FROM}",
            remedy: "set `from: #{ROLE_FROM}` on it — adopt never rewrites a role the repo declared",
          )
        else
          Outcome::Finding.new(
            step: step, detail: "no agent role under runner_roles:",
            remedy: "add `agent: { from: #{ROLE_FROM} }` under runner_roles: — adopt appends the block only to a #{DEV_YML} declaring no roles",
          )
        end
      end

      # Append the reference after the file's last line, one blank line
      # apart; the file's own text is left as it was.
      #
      # @param path [String] the dev.yml
      # @param step [String]
      # @return [Outcome::Changed]
      sig { params(path: String, step: String).returns(Outcome::Changed) }
      def append_role(path, step)
        head = File.read(path).sub(/\n+\z/, "")
        File.write(path, head.empty? ? ROLE_BLOCK : "#{head}\n\n#{ROLE_BLOCK}")
        Outcome::Changed.new(step: step, detail: "runner_roles: agent: { from: #{ROLE_FROM} } appended — commit and push it")
      end
    end
  end
end
