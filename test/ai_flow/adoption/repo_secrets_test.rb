# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "support/adoption_fakes"
require "stringio"

transform!(RSpock::AST::Transformation)
class AiFlow::Adoption::RepoSecretsTest < Minitest::Test
  REPOSITORY = AiFlow::GitHub::Repository.new(
    id: 1, full_name: "jp/snappy", visibility: "private", owner_kind: AiFlow::GitHub::Owner::Kind::User,
  )
  APP = AiFlow::GitHub::App.new(id: 4242, slug: "ai-flow-jp", client_id: "c", private_key: "pem")

  # The adopter's Cursor key as the resolver answers it: stored, or nowhere.
  def cursor_key(value)
    store = FakeCredentialStore.new(value ? { "cursor_api_key" => value } : {})
    AiFlow::Adoption::CursorApiKey.new(store: store, env: {}, input: StringIO.new, output: StringIO.new)
  end

  test "absent secrets are set from the App and the Cursor key, each a Changed, values going to gh" do
    Given
    github = FakeGitHub.new

    When
    outcomes = AiFlow::Adoption::RepoSecrets.new(github: github).converge(REPOSITORY, app: APP, cursor_api_key: cursor_key("ck"))

    Then
    outcomes == [
      AiFlow::Adoption::Outcome::Changed.new(step: "repo secret CURSOR_API_KEY", detail: "set on jp/snappy"),
      AiFlow::Adoption::Outcome::Changed.new(step: "repo secret AI_FLOW_APP_ID", detail: "set on jp/snappy"),
      AiFlow::Adoption::Outcome::Changed.new(step: "repo secret AI_FLOW_APP_PRIVATE_KEY", detail: "set on jp/snappy"),
    ]
    github.repo_secret_value("jp/snappy", "CURSOR_API_KEY") == "ck"
    github.repo_secret_value("jp/snappy", "AI_FLOW_APP_ID") == "4242"
    github.repo_secret_value("jp/snappy", "AI_FLOW_APP_PRIVATE_KEY") == "pem"

    Cleanup
    nil
  end

  test "a present secret is settled, never overwritten, and its value never asked for" do
    Given "the Cursor secret already on the repo, and a store with no key to give"
    github = FakeGitHub.new
    github.seed_repo_secret("jp/snappy", "CURSOR_API_KEY")
    store = FakeCredentialStore.new
    resolver = AiFlow::Adoption::CursorApiKey.new(store: store, env: {}, input: StringIO.new, output: StringIO.new)

    When
    outcomes = AiFlow::Adoption::RepoSecrets.new(github: github).converge(REPOSITORY, app: APP, cursor_api_key: resolver)

    Then
    outcomes.first == AiFlow::Adoption::Outcome::Settled.new(
      step: "repo secret CURSOR_API_KEY", detail: "present on jp/snappy (left as is; rotate with gh secret set)",
    )
    github.repo_secret_value("jp/snappy", "CURSOR_API_KEY") == :seeded
    !github.calls.include?([:set_repo_secret, "jp/snappy", "CURSOR_API_KEY"])
    store.fetched == []

    Cleanup
    nil
  end

  test "a value adopt does not hold is a finding naming its source, and no secret is set empty" do
    Given
    github = FakeGitHub.new

    When
    outcomes = AiFlow::Adoption::RepoSecrets.new(github: github).converge(REPOSITORY, app: nil, cursor_api_key: cursor_key(nil))

    Then
    outcomes == [
      AiFlow::Adoption::Outcome::Finding.new(
        step: "repo secret CURSOR_API_KEY", detail: "no Cursor API key to set",
        remedy: "export CURSOR_API_KEY or dev cred set ai-flow cursor_api_key < file, then re-run",
      ),
      AiFlow::Adoption::Outcome::Finding.new(
        step: "repo secret AI_FLOW_APP_ID", detail: "no App to take it from", remedy: "resolve the App step above, then re-run",
      ),
      AiFlow::Adoption::Outcome::Finding.new(
        step: "repo secret AI_FLOW_APP_PRIVATE_KEY", detail: "no App to take it from", remedy: "resolve the App step above, then re-run",
      ),
    ]
    github.calls.none? { |call| call.first == :set_repo_secret }

    Cleanup
    nil
  end

  test "gh refusing the write is a finding carrying gh's words and the scope to add" do
    Given "a GitHub whose secret write fails"
    github = Class.new(FakeGitHub) do
      def set_repo_secret(owner_repo, name, _value)
        raise AiFlow::GitHub::Error, "gh secret set #{name} --repo #{owner_repo} failed: HTTP 403"
      end
    end.new

    When
    outcome = AiFlow::Adoption::RepoSecrets.new(github: github).converge(REPOSITORY, app: APP, cursor_api_key: cursor_key("ck")).first

    Then
    outcome == AiFlow::Adoption::Outcome::Finding.new(
      step: "repo secret CURSOR_API_KEY",
      detail: "gh secret set CURSOR_API_KEY --repo jp/snappy failed: HTTP 403",
      remedy: "a gh login with the repo scope administers the repository's secrets (gh auth refresh -s repo)",
    )

    Cleanup
    nil
  end
end
