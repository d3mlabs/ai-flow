# typed: strict
# frozen_string_literal: true

module AiFlow
  class Adoption
    # The three secrets as repository secrets — a user account has no
    # other level. Their values are the owner's: the App's id and key
    # from OwnerApp, the Cursor key from CursorApiKey; adopt sets a
    # secret that is absent and leaves one that is present (GitHub never
    # reads a value back, so "the same" cannot be checked — rotation is
    # the owner's `gh secret set`). A value adopt does not hold is a
    # finding naming where it comes from, never a secret set empty.
    class RepoSecrets
      extend T::Sig

      # @param github [AiFlow::GitHub]
      sig { params(github: GitHub).void }
      def initialize(github:)
        @github = github
      end

      # @param repository [GitHub::Repository] the adopting repo
      # @param app [GitHub::App, nil] the owner's App, when resolved
      # @param cursor_api_key [CursorApiKey] the adopter's Cursor key,
      #   asked for only when its secret is absent (a present secret
      #   never prompts)
      # @return [Array<Outcome>] one per secret, in SECRETS order
      sig { params(repository: GitHub::Repository, app: T.nilable(GitHub::App), cursor_api_key: CursorApiKey).returns(T::Array[Outcome]) }
      def converge(repository, app:, cursor_api_key:)
        values = {
          "CURSOR_API_KEY" => -> { cursor_api_key.resolve },
          "AI_FLOW_APP_ID" => -> { app&.id&.to_s },
          "AI_FLOW_APP_PRIVATE_KEY" => -> { app&.private_key },
        }
        SECRETS.map { |name| converge_one(repository, name, values.fetch(name)) }
      end

      private

      sig { params(repository: GitHub::Repository, name: String, value: T.proc.returns(T.nilable(String))).returns(Outcome) }
      def converge_one(repository, name, value)
        step = "repo secret #{name}"
        begin
          return Outcome::Settled.new(step: step, detail: "present on #{repository.full_name} (left as is; rotate with gh secret set)") if @github.repo_secret?(repository.full_name, name)

          secret = value.call
          return without_value(step, name) if secret.nil?

          @github.set_repo_secret(repository.full_name, name, secret)
          Outcome::Changed.new(step: step, detail: "set on #{repository.full_name}")
        rescue GitHub::Error => e
          Outcome::Finding.new(step: step, detail: e.message, remedy: "a gh login with the repo scope administers the repository's secrets (gh auth refresh -s repo)")
        end
      end

      sig { params(step: String, name: String).returns(Outcome::Finding) }
      def without_value(step, name)
        if name == "CURSOR_API_KEY"
          Outcome::Finding.new(
            step: step,
            detail: "no Cursor API key to set",
            remedy: "export #{CursorApiKey::ENV_VAR} or dev cred set #{CredentialStore::NAMESPACE} #{CredentialStore::CURSOR_API_KEY} < file, then re-run",
          )
        else
          Outcome::Finding.new(step: step, detail: "no App to take it from", remedy: "resolve the App step above, then re-run")
        end
      end
    end
  end
end
