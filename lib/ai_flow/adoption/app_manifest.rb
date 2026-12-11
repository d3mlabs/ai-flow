# typed: strict
# frozen_string_literal: true

require "cgi"
require "json"

module AiFlow
  class Adoption
    # The ai-flow App as a GitHub App manifest, for the owner about to
    # create it: the permissions the dispatcher's token mint checks for
    # (contents, issues, pull requests — write; packages — read, for
    # `image` floors; never `workflows`, the security wall), no webhook
    # events (the repo's own Actions triggers drive ai-flow), private to
    # its owner. GitHub's manifest flow takes the manifest as a form
    # POST, so the manifest also renders as the page that posts itself.
    class AppManifest
      extend T::Sig

      NAME_PREFIX = "ai-flow-"
      HOMEPAGE = "https://github.com/d3mlabs/ai-flow"

      # The grants, in GitHub's manifest vocabulary. The token mint
      # (TokenProvider) checks the installation holds the three writes;
      # metadata is implied by any installation and listed for the
      # reader; packages read is the optional grant the README names.
      PERMISSIONS = T.let(
        {
          "contents" => "write",
          "issues" => "write",
          "pull_requests" => "write",
          "metadata" => "read",
          "packages" => "read",
        }.freeze,
        T::Hash[String, String],
      )

      # @param owner [GitHub::Owner] who will own the App
      # @param redirect_url [String] where GitHub sends the browser, with
      #   the temporary code, once the owner confirms
      sig { params(owner: GitHub::Owner, redirect_url: String).void }
      def initialize(owner:, redirect_url:)
        @owner = owner
        @redirect_url = redirect_url
      end

      # @return [String] the App's name as asked for; GitHub derives the
      #   slug from it and may suffix it when the name is taken — the
      #   conversion's answer is the slug of record
      sig { returns(String) }
      def name
        "#{NAME_PREFIX}#{@owner.login}"
      end

      # @return [String] the page the manifest is posted to: a user's
      #   settings, or the organization's
      sig { returns(String) }
      def creation_url
        return "https://github.com/settings/apps/new" if @owner.user?

        "https://github.com/organizations/#{@owner.login}/settings/apps/new"
      end

      # @return [Hash] the manifest, as GitHub's flow reads it. No
      #   `hook_attributes`: the App subscribes to no events. `public:
      #   false` keeps the App installable by its owner alone.
      sig { returns(T::Hash[String, T.untyped]) }
      def to_h
        {
          "name" => name,
          "url" => HOMEPAGE,
          "public" => false,
          "redirect_url" => @redirect_url,
          "default_permissions" => PERMISSIONS,
          "default_events" => [],
        }
      end

      # The page the loopback handoff serves: a form carrying the
      # manifest, posted to GitHub as soon as it loads (the button is the
      # no-script fallback). GitHub then shows its own confirmation —
      # the one click — and redirects to the handoff with the code.
      #
      # @return [String] HTML
      sig { returns(String) }
      def form_page
        manifest = CGI.escapeHTML(JSON.generate(to_h))
        <<~HTML
          <!doctype html>
          <title>ai-flow: create the #{CGI.escapeHTML(name)} App</title>
          <p>Sending the <code>#{CGI.escapeHTML(name)}</code> App manifest to GitHub. Confirm there; this tab returns on its own.</p>
          <form method="post" action="#{CGI.escapeHTML(creation_url)}">
            <input type="hidden" name="manifest" value="#{manifest}">
            <button type="submit">Continue to GitHub</button>
          </form>
          <script>document.forms[0].submit();</script>
        HTML
      end
    end
  end
end
