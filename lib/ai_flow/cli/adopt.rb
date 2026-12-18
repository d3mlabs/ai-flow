# typed: strict
# frozen_string_literal: true

require "optparse"

module AiFlow
  class Cli
    # `ai-flow adopt <owner/repo>`: parse the adopter's intent, run the
    # adoption, render one line per step. The report's words live here —
    # the outcomes carry facts, the CLI decides how a human reads them.
    class Adopt
      extend T::Sig

      # The acts of adoption that are the repo's, not this command's:
      # printed under every report and in the usage.
      HOST_SIDE = "The `ai-flow` pin in dependencies.rb is the repo's line (reported above when absent). Runner access is dev's, " \
        "read from the `agent` role in dev.yml: `dev runner grant` from this checkout admits the repo to ai-flow's agent pool " \
        "(an organization's repo), or `dev runner register --role agent --slots K` from this checkout on the agent host enrols " \
        "slots of the repo's own."

      USAGE = T.let(<<~USAGE.freeze, String)
        usage: ai-flow adopt <owner/repo> [--checkout DIR] [--knowledge-repo OWNER/REPO] [--app SLUG] [--create-app]

        Run from the adopting repository's checkout (or name it with --checkout),
        after `dev up` has installed ai-flow there. Writes the caller workflow and
        .github/ai-flow.yml when absent, re-pins a caller's `uses:` to this
        release's series tag (`@v<major>`), appends the `agent` runner role
        (`runner_roles: agent: { from: d3mlabs/ai-flow }`) to a dev.yml declaring
        no roles, and wires the identity: for a user account, the owner's App
        (from dev's credential store, or created through GitHub's manifest flow
        with one browser confirm) and the three repository secrets; for an
        organization, the repository on each org secret's selected list. Reports
        what it cannot change: a caller calling another workflow, a secret it
        cannot reach, the App to install (one click), the dev-side lines it does
        not write. Exit 1 when anything was reported.

          --checkout DIR             the adopting repo's working tree (default: the current directory)
          --knowledge-repo OWNER/REPO  pre-fill knowledge_repo: in a generated .github/ai-flow.yml
          --app SLUG                 the ai-flow App's slug in this org (default: the owner's App, or the one installation named ai-flow, plain or prefixed)
          --create-app               for an organization with no App in the store: create one through the manifest flow (a user account needs no asking)

        #{HOST_SIDE}
      USAGE

      # What the first positional must look like: two non-empty names
      # around one slash.
      class NotARepositoryNameError < UsageError; end

      # @param adoption [AiFlow::Adoption]
      # @param stdout [IO, StringIO]
      sig { params(adoption: Adoption, stdout: Stream).void }
      def initialize(adoption:, stdout:)
        @adoption = adoption
        @stdout = stdout
      end

      # @param args [Array<String>] everything after `adopt`
      # @return [Integer] EXIT_OK when every step settled or changed,
      #   EXIT_REPORTED when any step is a finding
      # @raise [UsageError] on unparseable args
      sig { params(args: T::Array[String]).returns(Integer) }
      def run(args)
        checkout = T.let(Dir.pwd, String)
        knowledge_repo = T.let(nil, T.nilable(String))
        app_slug = T.let(nil, T.nilable(String))
        create_app = T.let(false, T::Boolean)
        parser = OptionParser.new do |opts|
          opts.on("--checkout DIR", String) { |dir| checkout = dir }
          opts.on("--knowledge-repo OWNER/REPO", String) { |repo| knowledge_repo = repository_name(repo) }
          opts.on("--app SLUG", String) { |slug| app_slug = slug }
          opts.on("--create-app") { create_app = true }
        end
        positionals = begin
          T.cast(parser.parse(args), T::Array[String])
        rescue OptionParser::ParseError => e
          raise UsageError, "#{e.message}\n#{USAGE}"
        end
        raise UsageError, "adopt takes exactly one <owner/repo>\n#{USAGE}" unless positionals.size == 1

        owner_repo = repository_name(positionals.fetch(0))
        outcomes = @adoption.converge(
          owner_repo: owner_repo, checkout: checkout, knowledge_repo: knowledge_repo, app_slug: app_slug, create_app: create_app,
        )
        render(owner_repo, outcomes)
        outcomes.any?(Adoption::Outcome::Finding) ? EXIT_REPORTED : EXIT_OK
      end

      private

      # @param value [String] what the adopter typed
      # @return [String] the same, once it is an "owner/repo"
      # @raise [NotARepositoryNameError]
      sig { params(value: String).returns(String) }
      def repository_name(value)
        owner, name, extra = value.split("/", 3)
        return value if owner && name && extra.nil? && !owner.empty? && !name.empty?

        raise NotARepositoryNameError, "#{value.inspect} is not an owner/repo\n#{USAGE}"
      end

      # @param owner_repo [String]
      # @param outcomes [Array<Adoption::Outcome>]
      # @return [void]
      sig { params(owner_repo: String, outcomes: T::Array[Adoption::Outcome]).void }
      def render(owner_repo, outcomes)
        @stdout.puts("ai-flow adopt #{owner_repo}")
        outcomes.each do |outcome|
          @stdout.puts("  #{label(outcome)}  #{outcome.step}: #{outcome.detail}")
          next unless outcome.is_a?(Adoption::Outcome::Finding)

          first, *rest = outcome.remedy.lines(chomp: true)
          @stdout.puts("           → #{first}")
          rest.each { |line| @stdout.puts("             #{line}") }
        end
        @stdout.puts(HOST_SIDE)
      end

      # One word per outcome kind, left of each step.
      #
      # @param outcome [Adoption::Outcome]
      # @return [String]
      sig { params(outcome: Adoption::Outcome).returns(String) }
      def label(outcome)
        case outcome
        when Adoption::Outcome::Changed then "changed"
        when Adoption::Outcome::Settled then "settled"
        when Adoption::Outcome::Finding then "finding"
        else T.absurd(outcome)
        end
      end
    end
  end
end
