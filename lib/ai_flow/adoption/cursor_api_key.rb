# typed: strict
# frozen_string_literal: true

require "io/console"
require "stringio"

module AiFlow
  class Adoption
    # The adopter's Cursor API key, the one credential adopt cannot mint:
    # the environment's if set, else the credential store's, else — at a
    # terminal — a hidden paste that is then stored, so the next repo on
    # this machine asks nothing. No terminal means no key, and the
    # caller reports what to run.
    class CursorApiKey
      extend T::Sig

      ENV_VAR = "CURSOR_API_KEY"
      # Where a Cursor account's keys are made.
      CREATE_URL = "https://cursor.com/dashboard?tab=integrations"

      # @param store [CredentialStore]
      # @param env [Hash{String => String}]
      # @param input [IO, StringIO] stdin: a terminal to ask at, or not
      # @param output [IO, StringIO] where the question is written
      sig { params(store: CredentialStore, env: T.untyped, input: T.any(IO, StringIO), output: T.any(IO, StringIO)).void }
      def initialize(store:, env: ENV, input: $stdin, output: $stdout)
        @store = store
        @env = env
        @input = input
        @output = output
      end

      # @return [String, nil] the key, or nil when none is known and no
      #   terminal can be asked
      sig { returns(T.nilable(String)) }
      def resolve
        from_env = @env[ENV_VAR].to_s
        return from_env unless from_env.empty?

        stored = @store.fetch(CredentialStore::CURSOR_API_KEY)
        return stored if stored
        return nil unless @input.tty?

        pasted = ask
        return nil if pasted.empty?

        @store.store(CredentialStore::CURSOR_API_KEY, pasted)
        pasted
      end

      private

      # @return [String] what was typed, echo off, stripped
      sig { returns(String) }
      def ask
        @output.puts("Cursor API key needed (make one at #{CREATE_URL}); it is kept in dev's credential store for the next repo.")
        @output.print("Paste the key: ")
        typed = T.unsafe(@input).noecho(&:gets).to_s.strip
        @output.puts
        typed
      end
    end
  end
end
