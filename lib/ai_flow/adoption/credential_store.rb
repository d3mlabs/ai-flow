# typed: strict
# frozen_string_literal: true

module AiFlow
  class Adoption
    # The adopter's credentials on this machine: the owner's App (id,
    # slug, client id, private key) and the Cursor API key, kept between
    # adoptions so the owner's second repo needs neither a browser nor a
    # paste. The store is dev's (`dev cred`: the macOS keychain, or the
    # 0600 credentials file elsewhere) — credentials are a dev feature,
    # and ai-flow reaches dev's features the one way it does everything
    # of dev's, through the CLI. Values travel on stdin and stdout only.
    class CredentialStore
      extend T::Sig

      # `dev cred` refused or is absent — anything but a plain miss.
      class Error < StandardError; end

      # Every ai-flow credential lives in this namespace of the store.
      NAMESPACE = "ai-flow"

      # The adopter's Cursor API key: one per machine, not per repo.
      CURSOR_API_KEY = "cursor_api_key"

      # The four facts the manifest conversion answers with, kept per
      # owner; see .app_key.
      APP_FIELDS = T.let(%w[id slug client_id private_key].freeze, T::Array[String])

      # How dev spells a credential that is not there, when no terminal
      # can be asked (a captured run has none): its typed error's name on
      # stderr. Any other failure is not a miss.
      MISSING = "MissingCredentialError"

      # @param owner [String] the App owner's login
      # @param field [String] one of APP_FIELDS
      # @return [String] the store key
      class << self
        extend T::Sig

        sig { params(owner: String, field: String).returns(String) }
        def app_key(owner, field)
          "app/#{owner}/#{field}"
        end
      end

      # @param executor [AiFlow::Executor] runs `dev`
      sig { params(executor: Executor).void }
      def initialize(executor:)
        @executor = executor
      end

      # @param key [String] the key within NAMESPACE
      # @return [String, nil] the value, or nil when the store has none
      # @raise [Error] when `dev cred get` fails for another reason
      sig { params(key: String).returns(T.nilable(String)) }
      def fetch(key)
        out, err, ok = @executor.capture("dev", "cred", "get", NAMESPACE, key)
        return out.chomp if ok
        return nil if err.include?(MISSING)

        raise Error, "dev cred get #{NAMESPACE} #{key} failed: #{err.strip}"
      end

      # @param key [String] the key within NAMESPACE
      # @param value [String] what to keep; goes to dev on stdin
      # @return [void]
      # @raise [Error] when `dev cred set` fails
      sig { params(key: String, value: String).void }
      def store(key, value)
        _out, err, ok = @executor.capture("dev", "cred", "set", NAMESPACE, key, stdin: value)
        raise Error, "dev cred set #{NAMESPACE} #{key} failed: #{err.strip}" unless ok
      end
    end
  end
end
