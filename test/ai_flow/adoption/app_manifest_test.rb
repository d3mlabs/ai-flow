# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "cgi"
require "json"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::AppManifestTest < Minitest::Test
  USER = AiFlow::GitHub::Owner.new(login: "JPDuchesne", kind: AiFlow::GitHub::Owner::Kind::User)
  ORG = AiFlow::GitHub::Owner.new(login: "acme", kind: AiFlow::GitHub::Owner::Kind::Organization)

  test "the manifest names the App after its owner, grants exactly the dispatcher's permissions, subscribes to nothing" do
    Given
    manifest = AiFlow::Adoption::AppManifest.new(owner: USER, redirect_url: "http://127.0.0.1:4000/callback")

    Expect
    manifest.name == "ai-flow-JPDuchesne"
    manifest.to_h == {
      "name" => "ai-flow-JPDuchesne",
      "url" => "https://github.com/d3mlabs/ai-flow",
      "public" => false,
      "redirect_url" => "http://127.0.0.1:4000/callback",
      "default_permissions" => {
        "contents" => "write", "issues" => "write", "pull_requests" => "write", "metadata" => "read", "packages" => "read",
      },
      "default_events" => [],
    }
    !manifest.to_h.fetch("default_permissions").key?("workflows")
    !manifest.to_h.key?("hook_attributes")
  end

  test "the creation page is the owner's settings: a user's own, an organization's under its name" do
    Expect
    AiFlow::Adoption::AppManifest.new(owner: owner, redirect_url: "r").creation_url == url

    Where
    owner | url
    USER  | "https://github.com/settings/apps/new"
    ORG   | "https://github.com/organizations/acme/settings/apps/new"
  end

  test "the form page posts the manifest to the creation url and submits itself" do
    Given
    manifest = AiFlow::Adoption::AppManifest.new(owner: ORG, redirect_url: "http://127.0.0.1:4000/callback")

    When
    page = manifest.form_page

    Then "the manifest rides a hidden field, HTML-escaped, and the script submits the form"
    page.include?('<form method="post" action="https://github.com/organizations/acme/settings/apps/new">')
    page.include?(%(name="manifest" value="#{CGI.escapeHTML(JSON.generate(manifest.to_h))}"))
    page.include?("document.forms[0].submit();")
    page.include?("<button")

    Cleanup
    nil
  end
end
