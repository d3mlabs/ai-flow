# typed: strict
# frozen_string_literal: true

module AiFlow
  class Adoption
    # The ai-flow App the adopting repo's owner holds — found in the
    # credential store, or created through GitHub's App-manifest flow
    # and stored. One App per owner: the second repo under the same
    # owner finds it and opens no browser.
    #
    # A user account has no other way to an App than creating one, so
    # for a user an empty store means the manifest flow. An organization
    # may already run an App adopt never created (d3mlabs' own); its
    # installations listing is the truth there, checked by
    # AppInstallation, and the manifest flow runs only when asked
    # (`--create-app`).
    class OwnerApp
      extend T::Sig

      # What resolving left: the line for the report (none when there is
      # nothing to say — an org deferring to its installations) and the
      # App when it is known.
      class Resolution < T::Struct
        const :outcome, T.nilable(Outcome)
        const :app, T.nilable(GitHub::App)
      end

      # @param github [AiFlow::GitHub] the manifest conversion
      # @param store [CredentialStore] where the owner's App lives
      # @param handoff [LoopbackHandoff] the browser round trip
      # @param browser [Browser] opens the handoff's page
      sig { params(github: GitHub, store: CredentialStore, handoff: LoopbackHandoff, browser: Browser).void }
      def initialize(github:, store:, handoff:, browser:)
        @github = github
        @store = store
        @handoff = handoff
        @browser = browser
      end

      # @param owner [GitHub::Owner] the adopting repo's owner
      # @param create [Boolean] run the manifest flow for an organization
      #   with no stored App (a user needs no asking)
      # @return [Resolution]
      sig { params(owner: GitHub::Owner, create: T::Boolean).returns(Resolution) }
      def converge(owner, create: false)
        step = "#{owner.login}'s App"
        fields = CredentialStore::APP_FIELDS.to_h { |field| [field, @store.fetch(CredentialStore.app_key(owner.login, field))] }
        present = fields.compact

        if present.size == fields.size
          app = app_from(present)
          return Resolution.new(
            outcome: Outcome::Settled.new(step: step, detail: "#{app.slug} (id #{app.id}), from the credential store"), app: app,
          )
        end
        return Resolution.new(outcome: partial_record(step, owner, fields), app: nil) unless present.empty?
        return Resolution.new(outcome: nil, app: nil) unless owner.user? || create

        create_through_manifest(step, owner)
      end

      private

      # @param present [Hash{String => String}] all four fields
      # @return [GitHub::App]
      sig { params(present: T::Hash[String, String]).returns(GitHub::App) }
      def app_from(present)
        GitHub::App.new(
          id: Integer(present.fetch("id"), 10), slug: present.fetch("slug"),
          client_id: present.fetch("client_id"), private_key: present.fetch("private_key"),
        )
      end

      # Some of the four fields and not the rest: a store seeded by hand
      # and half done, never adopt's own doing. Named, not guessed at.
      sig { params(step: String, owner: GitHub::Owner, fields: T::Hash[String, T.nilable(String)]).returns(Outcome::Finding) }
      def partial_record(step, owner, fields)
        missing = fields.select { |_field, value| value.nil? }.keys
        Outcome::Finding.new(
          step: step,
          detail: "the credential store has #{fields.compact.keys.join(", ")} for #{owner.login} but not #{missing.join(", ")}",
          remedy: missing.map { |field| "dev cred set #{CredentialStore::NAMESPACE} #{CredentialStore.app_key(owner.login, field)} < file" }.join("; "),
        )
      end

      # The manifest flow: the handoff listens, the browser opens its
      # page (which posts the manifest to GitHub), the owner confirms on
      # GitHub, GitHub redirects back with a code, the code becomes the
      # App, the App goes to the store. The browser is the one thing
      # this machine may lack.
      sig { params(step: String, owner: GitHub::Owner).returns(Resolution) }
      def create_through_manifest(step, owner)
        @handoff.open
        manifest = AppManifest.new(owner: owner, redirect_url: @handoff.callback_url)
        unless @browser.open(@handoff.url)
          return Resolution.new(outcome: no_browser(step, owner), app: nil)
        end

        code = @handoff.await(page: manifest.form_page)
        app = @github.convert_app_manifest(code)
        remember(owner, app)
        Resolution.new(
          outcome: Outcome::Changed.new(
            step: step,
            detail: "#{app.slug} (id #{app.id}) created through the manifest flow and kept in the credential store " \
              "(dev cred get #{CredentialStore::NAMESPACE} #{CredentialStore.app_key(owner.login, "…")})",
          ),
          app: app,
        )
      rescue LoopbackHandoff::TimeoutError => e
        Resolution.new(
          outcome: Outcome::Finding.new(step: step, detail: e.message, remedy: "re-run adopt and confirm the App on GitHub when the browser opens"),
          app: nil,
        )
      ensure
        @handoff.close
      end

      sig { params(step: String, owner: GitHub::Owner).returns(Outcome::Finding) }
      def no_browser(step, owner)
        Outcome::Finding.new(
          step: step,
          detail: "no browser on this machine to create #{AppManifest.new(owner: owner, redirect_url: "").name} through the manifest flow",
          remedy: "run adopt where a browser is, then copy the four app/#{owner.login}/* credentials here with dev cred get / dev cred set",
        )
      end

      sig { params(owner: GitHub::Owner, app: GitHub::App).void }
      def remember(owner, app)
        {
          "id" => app.id.to_s, "slug" => app.slug, "client_id" => app.client_id, "private_key" => app.private_key,
        }.each { |field, value| @store.store(CredentialStore.app_key(owner.login, field), value) }
      end
    end
  end
end
