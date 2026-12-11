# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "support/adoption_fakes"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::OwnerAppTest < Minitest::Test
  USER = AiFlow::GitHub::Owner.new(login: "jp", kind: AiFlow::GitHub::Owner::Kind::User)
  ORG = AiFlow::GitHub::Owner.new(login: "acme", kind: AiFlow::GitHub::Owner::Kind::Organization)
  APP = AiFlow::GitHub::App.new(id: 4242, slug: "ai-flow-jp", client_id: "Iv1.abc", private_key: "pem")
  STORED = {
    "app/jp/id" => "4242", "app/jp/slug" => "ai-flow-jp", "app/jp/client_id" => "Iv1.abc", "app/jp/private_key" => "pem",
  }.freeze

  def owner_app(github: FakeGitHub.new, store: FakeCredentialStore.new, handoff: FakeLoopbackHandoff.new, browser: FakeBrowser.new)
    AiFlow::Adoption::OwnerApp.new(github: github, store: store, handoff: handoff, browser: browser)
  end

  test "an owner whose App is in the credential store is settled, the App read back, no browser opened" do
    Given
    store = FakeCredentialStore.new(STORED)
    browser = FakeBrowser.new

    When
    resolution = owner_app(store: store, browser: browser).converge(USER)

    Then
    resolution.outcome == AiFlow::Adoption::Outcome::Settled.new(step: "jp's App", detail: "ai-flow-jp (id 4242), from the credential store")
    resolution.app.id == 4242
    resolution.app.slug == "ai-flow-jp"
    resolution.app.client_id == "Iv1.abc"
    resolution.app.private_key == "pem"
    browser.opened == []
    store.fetched.sort == STORED.keys.sort

    Cleanup
    nil
  end

  test "a user with no stored App goes through the manifest flow: page served, code converted, App stored" do
    Given "an empty store, a browser, and GitHub ready to convert the code the browser brings back"
    store = FakeCredentialStore.new
    handoff = FakeLoopbackHandoff.new(code: "tempcode")
    browser = FakeBrowser.new
    github = FakeGitHub.new
    github.seed_app_conversion("tempcode", APP)

    When
    resolution = owner_app(github: github, store: store, handoff: handoff, browser: browser).converge(USER)

    Then "the browser was sent to the handoff, the page posts the manifest, the App came back and was remembered"
    handoff.opened
    browser.opened == ["http://127.0.0.1:4000/"]
    handoff.pages.size == 1
    handoff.pages.first.include?('action="https://github.com/settings/apps/new"')
    handoff.pages.first.include?("http://127.0.0.1:4000/callback")
    github.calls.include?([:convert_app_manifest, "tempcode"])
    resolution.app.equal?(APP)
    store.values == STORED
    resolution.outcome == AiFlow::Adoption::Outcome::Changed.new(
      step: "jp's App",
      detail: "ai-flow-jp (id 4242) created through the manifest flow and kept in the credential store (dev cred get ai-flow app/jp/…)",
    )
    handoff.closed

    Cleanup
    nil
  end

  test "an organization with no stored App defers to its installations unless asked to create" do
    Given
    store = FakeCredentialStore.new
    browser = FakeBrowser.new

    When
    resolution = owner_app(store: store, browser: browser).converge(ORG)

    Then "nothing to report here, nothing opened"
    resolution.outcome.nil?
    resolution.app.nil?
    browser.opened == []

    Cleanup
    nil
  end

  test "an organization asked to create goes through the manifest flow at the organization's settings" do
    Given
    handoff = FakeLoopbackHandoff.new(code: "orgcode")
    github = FakeGitHub.new
    github.seed_app_conversion("orgcode", AiFlow::GitHub::App.new(id: 7, slug: "ai-flow-acme", client_id: "c", private_key: "p"))
    store = FakeCredentialStore.new

    When
    resolution = owner_app(github: github, store: store, handoff: handoff).converge(ORG, create: true)

    Then
    handoff.pages.first.include?('action="https://github.com/organizations/acme/settings/apps/new"')
    resolution.app.slug == "ai-flow-acme"
    store.values["app/acme/slug"] == "ai-flow-acme"

    Cleanup
    nil
  end

  test "no browser on the machine is a finding naming where to run adopt and how to carry the credentials over" do
    Given
    handoff = FakeLoopbackHandoff.new(code: "never-reached")
    github = FakeGitHub.new

    When
    resolution = owner_app(github: github, handoff: handoff, browser: FakeBrowser.new(ok: false)).converge(USER)

    Then "no page was awaited, no conversion attempted, the handoff is closed"
    handoff.pages == []
    github.calls == []
    handoff.closed
    resolution.app.nil?
    resolution.outcome == AiFlow::Adoption::Outcome::Finding.new(
      step: "jp's App",
      detail: "no browser on this machine to create ai-flow-jp through the manifest flow",
      remedy: "run adopt where a browser is, then copy the four app/jp/* credentials here with dev cred get / dev cred set",
    )

    Cleanup
    nil
  end

  test "a browser that never comes back is a finding with the timeout's words, and nothing is stored" do
    Given
    store = FakeCredentialStore.new
    handoff = FakeLoopbackHandoff.new(code: nil)

    When
    resolution = owner_app(store: store, handoff: handoff).converge(USER)

    Then
    resolution.outcome == AiFlow::Adoption::Outcome::Finding.new(
      step: "jp's App",
      detail: "no browser callback within 300s",
      remedy: "re-run adopt and confirm the App on GitHub when the browser opens",
    )
    store.values == {}
    handoff.closed

    Cleanup
    nil
  end

  test "a store with some of the App's fields is a finding naming the missing ones, and no browser opens" do
    Given "a store seeded by hand with the slug and id only"
    store = FakeCredentialStore.new("app/jp/id" => "4242", "app/jp/slug" => "ai-flow-jp")
    browser = FakeBrowser.new

    When
    resolution = owner_app(store: store, browser: browser).converge(USER)

    Then
    browser.opened == []
    resolution.outcome == AiFlow::Adoption::Outcome::Finding.new(
      step: "jp's App",
      detail: "the credential store has id, slug for jp but not client_id, private_key",
      remedy: "dev cred set ai-flow app/jp/client_id < file; dev cred set ai-flow app/jp/private_key < file",
    )

    Cleanup
    nil
  end
end
