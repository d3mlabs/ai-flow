# typed: true
# frozen_string_literal: true

require "test_helper"
require "support/fakes"
require "support/adoption_fakes"
require "stringio"
require "support/value_semantics_assertions"
require "fileutils"
require "tmpdir"
require "yaml"

transform!(RSpock::AST::Transformation)
class AiFlow::AdoptionTest < Minitest::Test
  include ValueSemanticsAssertions

  REUSABLE_WORKFLOW = File.join(AI_FLOW_ROOT, ".github", "workflows", "ai-commands.yml")
  CALLER_TEMPLATE = File.join(AI_FLOW_ROOT, AiFlow::Adoption::CALLER_WORKFLOW_TEMPLATE)
  SERIES = AiFlow::Series.of_tree(AI_FLOW_ROOT)

  # An org where everything adopt can converge is one step away, and the
  # App is installed on a selection without the repo.
  def seeded_github
    github = FakeGitHub.new
    github.seed_repository("acme/widgets", id: 777)
    AiFlow::Adoption::SECRETS.each do |name|
      github.seed_org_secret("acme", name, visibility: "selected", repositories: ["acme/other"])
    end
    github.seed_app_installation("acme", id: 55, app_slug: "ai-flow", repository_selection: "selected", repositories: ["acme/other"])
    github
  end

  test "SECRETS names exactly the secrets the reusable workflow declares and the caller template forwards" do
    Given "the two YAML surfaces the names live on"
    # YAML 1.1 reads the `on:` key as the boolean true.
    declared = YAML.safe_load(File.read(REUSABLE_WORKFLOW)).fetch(true).fetch("workflow_call").fetch("secrets").keys
    forwarded = YAML.safe_load(File.read(CALLER_TEMPLATE)).fetch("jobs").fetch("ai-commands").fetch("secrets").keys

    Expect "the documented literal is the same set as both"
    declared.sort == AiFlow::Adoption::SECRETS.sort
    forwarded.sort == AiFlow::Adoption::SECRETS.sort
  end

  # An org where every step adopt reports is already done: the repo on
  # each secret's list, the App installed on every repository.
  def converged_github
    github = FakeGitHub.new
    github.seed_repository("acme/widgets", id: 777)
    AiFlow::Adoption::SECRETS.each do |name|
      github.seed_org_secret("acme", name, visibility: "selected", repositories: ["acme/other", "acme/widgets"])
    end
    github.seed_app_installation("acme", id: 55, app_slug: "ai-flow", repository_selection: "all")
    github
  end

  # A checkout with nothing of ai-flow in it — not even a dev.yml.
  def bare_checkout
    Dir.mktmpdir("ai-flow-adopt-")
  end

  # A dev-managed checkout: a dev.yml of the repo's own.
  def dev_checkout
    checkout = bare_checkout
    File.write(File.join(checkout, "dev.yml"), DEV_YML)
    checkout
  end

  def adoption(github, executor: AdoptionExecutor.new, env: {}, handoff: FakeLoopbackHandoff.new)
    AiFlow::Adoption.new(
      github: github, root: AI_FLOW_ROOT, executor: executor, env: env, input: StringIO.new, output: StringIO.new, handoff: handoff,
    )
  end

  test "a first run on a bare checkout writes both files, shares every secret, and reports the App — in step order" do
    Given "an empty checkout and the seeded org"
    checkout = bare_checkout
    github = seeded_github

    When "converging"
    outcomes = adoption(github, executor: AdoptionExecutor.new(ai_flow_installed: false))
      .converge(owner_repo: "acme/widgets", checkout: checkout, knowledge_repo: "acme/knowledge")

    Then "files first, then the three secrets, then the App, then dev's pin; the repo was resolved once up front"
    outcomes.map(&:class) == [
      AiFlow::Adoption::Outcome::Changed, AiFlow::Adoption::Outcome::Changed,
      AiFlow::Adoption::Outcome::Changed, AiFlow::Adoption::Outcome::Changed, AiFlow::Adoption::Outcome::Changed,
      AiFlow::Adoption::Outcome::Finding,
      AiFlow::Adoption::Outcome::Finding,
    ]
    outcomes.map(&:step) == [
      ".github/workflows/ai-commands.yml", ".github/ai-flow.yml",
      "org secret CURSOR_API_KEY", "org secret AI_FLOW_APP_ID", "org secret AI_FLOW_APP_PRIVATE_KEY",
      "ai-flow App",
      "dependencies.rb ai-flow pin",
    ]
    github.calls.first == [:repository, "acme/widgets"]
    File.read(File.join(checkout, AiFlow::Adoption::CALLER_WORKFLOW_PATH)) == File.read(CALLER_TEMPLATE)
    Dir.children(checkout).sort == [".github"]
    AiFlow::RepoConfig.load(checkout).knowledge_repo == "acme/knowledge"
    AiFlow::Adoption::SECRETS.all? { |name| github.org_secret_repositories("acme", name).include?("acme/widgets") }

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "a second run over the same checkout and org settles every step it converged and repeats only the finding" do
    Given "a checkout and org adopt already ran on"
    checkout = dev_checkout
    github = seeded_github
    adoption = adoption(github)
    adoption.converge(owner_repo: "acme/widgets", checkout: checkout)

    When "converging again"
    outcomes = adoption.converge(owner_repo: "acme/widgets", checkout: checkout)

    Then "nothing changed; the App is still the human's to install"
    outcomes.map(&:class) == [
      AiFlow::Adoption::Outcome::Settled, AiFlow::Adoption::Outcome::Settled,
      AiFlow::Adoption::Outcome::Settled, AiFlow::Adoption::Outcome::Settled, AiFlow::Adoption::Outcome::Settled,
      AiFlow::Adoption::Outcome::Finding,
      AiFlow::Adoption::Outcome::Settled,
    ]
    github.third_args(:add_org_secret_repository).size == AiFlow::Adoption::SECRETS.size

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "adopt writes nothing about runners: a dev.yml declaring no roles is left as it was, and no step names it" do
    Given "a dev-managed checkout whose dev.yml declares no runner_roles:"
    checkout = dev_checkout

    When "converging"
    outcomes = adoption(converged_github).converge(owner_repo: "acme/widgets", checkout: checkout)

    Then "the file is byte-for-byte the adopter's, without a runner_roles: key, and dev.yml is no step's"
    File.read(File.join(checkout, "dev.yml")) == DEV_YML
    !YAML.safe_load(DEV_YML).key?("runner_roles")
    outcomes.none? { |outcome| outcome.step.include?("dev.yml") }

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "a caller at @main is re-pinned to the series tag, and nothing of the adopter's manifest is touched" do
    Given "an adopter from before the series: a caller at @main, its own manifest, the org converged"
    checkout = dev_checkout
    FileUtils.mkdir_p(File.join(checkout, ".github", "workflows"))
    File.write(
      File.join(checkout, AiFlow::Adoption::CALLER_WORKFLOW_PATH),
      File.read(CALLER_TEMPLATE).sub("ai-commands.yml@#{SERIES.tag}", "ai-commands.yml@main"),
    )
    manifest = "require \"dev/deps\"\n\nDev::Deps.define do\n  ruby \"4.0.6\"\nend\n"
    File.write(File.join(checkout, "dependencies.rb"), manifest)

    When "converging"
    outcomes = adoption(converged_github).converge(owner_repo: "acme/widgets", checkout: checkout)

    Then "the ref moved, nothing else was reported, and the manifest is the adopter's as it was"
    outcomes.first == AiFlow::Adoption::Outcome::Changed.new(
      step: ".github/workflows/ai-commands.yml", detail: "re-pinned from @main to @#{SERIES.tag} — commit and push it",
    )
    outcomes.none?(AiFlow::Adoption::Outcome::Finding)
    File.read(File.join(checkout, AiFlow::Adoption::CALLER_WORKFLOW_PATH)) == File.read(CALLER_TEMPLATE)
    File.read(File.join(checkout, "dependencies.rb")) == manifest

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "a converged repo produces no finding, and a second run changes nothing" do
    Given "an adopter adopt already converged, in an org that is converged too"
    checkout = dev_checkout
    adoption = adoption(converged_github)
    adoption.converge(owner_repo: "acme/widgets", checkout: checkout)

    When "converging again"
    outcomes = adoption.converge(owner_repo: "acme/widgets", checkout: checkout)

    Then
    outcomes.all?(AiFlow::Adoption::Outcome::Settled)

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "the App slug is the adopter's to name" do
    Given "an org whose App carries its own slug"
    checkout = bare_checkout
    github = seeded_github
    github.seed_app_installation("acme", id: 56, app_slug: "acme-ai-flow", repository_selection: "all")

    When "converging under that slug"
    outcomes = adoption(github).converge(owner_repo: "acme/widgets", checkout: checkout, app_slug: "acme-ai-flow")

    Then
    outcomes.find { |outcome| outcome.step.end_with?(" App") } ==
      AiFlow::Adoption::Outcome::Settled.new(step: "acme-ai-flow App", detail: "installed on every repository in acme")

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  APP = AiFlow::GitHub::App.new(id: 4242, slug: "ai-flow-jp", client_id: "Iv1.abc", private_key: "pem")
  JP_STORE = {
    "ai-flow app/jp/id" => "4242", "ai-flow app/jp/slug" => "ai-flow-jp", "ai-flow app/jp/client_id" => "Iv1.abc",
    "ai-flow app/jp/private_key" => "pem", "ai-flow cursor_api_key" => "ck",
  }.freeze

  # A user account's private repo, nothing of ai-flow on it yet.
  def user_github
    github = FakeGitHub.new
    github.seed_repository("jp/snappy", id: 778, owner_kind: "User")
    github
  end

  test "a user account's first repo: App created through the manifest flow and stored, files written, secrets set, one click left" do
    Given "a dev checkout, an empty store, a browser whose code GitHub converts, the Cursor key exported"
    checkout = dev_checkout
    github = user_github
    github.seed_app_conversion("tempcode", APP)
    executor = AdoptionExecutor.new
    adoption = adoption(github, executor: executor, env: { "CURSOR_API_KEY" => "ck" }, handoff: FakeLoopbackHandoff.new(code: "tempcode"))

    When "converging"
    outcomes = adoption.converge(owner_repo: "jp/snappy", checkout: checkout)

    Then "the owner's App was created and remembered, the config names it, the three repo secrets are set, the install link is the one finding"
    outcomes.map { |outcome| [outcome.class.name.split("::").last, outcome.step] } == [
      ["Changed", ".github/workflows/ai-commands.yml"],
      ["Changed", "jp's App"],
      ["Changed", ".github/ai-flow.yml"],
      ["Changed", "repo secret CURSOR_API_KEY"],
      ["Changed", "repo secret AI_FLOW_APP_ID"],
      ["Changed", "repo secret AI_FLOW_APP_PRIVATE_KEY"],
      ["Finding", "ai-flow-jp App"],
      ["Settled", "dependencies.rb ai-flow pin"],
    ]
    executor.opened == ["http://127.0.0.1:4000/"]
    executor.credentials.slice(*JP_STORE.keys.grep(/app/)) == JP_STORE.except("ai-flow cursor_api_key")
    AiFlow::RepoConfig.load(checkout).app_slug == "ai-flow-jp"
    github.repo_secret_value("jp/snappy", "CURSOR_API_KEY") == "ck"
    github.repo_secret_value("jp/snappy", "AI_FLOW_APP_ID") == "4242"
    github.repo_secret_value("jp/snappy", "AI_FLOW_APP_PRIVATE_KEY") == "pem"
    outcomes.fetch(6).remedy == "install it on jp/snappy (one click): https://github.com/apps/ai-flow-jp/installations/new"
    github.calls.none? { |call| call.first == :org_app_installations || call.first == :org_secret }

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "a user account's second repo: the store answers, no browser, secrets set, the install click is the one finding" do
    Given "the owner's App and Cursor key already in the store"
    checkout = dev_checkout
    github = user_github
    executor = AdoptionExecutor.new(credentials: JP_STORE)

    When
    outcomes = adoption(github, executor: executor).converge(owner_repo: "jp/snappy", checkout: checkout)

    Then
    executor.opened == []
    outcomes.map { |outcome| [outcome.class.name.split("::").last, outcome.step] } == [
      ["Changed", ".github/workflows/ai-commands.yml"],
      ["Settled", "jp's App"],
      ["Changed", ".github/ai-flow.yml"],
      ["Changed", "repo secret CURSOR_API_KEY"],
      ["Changed", "repo secret AI_FLOW_APP_ID"],
      ["Changed", "repo secret AI_FLOW_APP_PRIVATE_KEY"],
      ["Finding", "ai-flow-jp App"],
      ["Settled", "dependencies.rb ai-flow pin"],
    ]
    github.repo_secret_value("jp/snappy", "AI_FLOW_APP_PRIVATE_KEY") == "pem"

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "a user account's repo run twice settles everything but the install click" do
    Given
    checkout = dev_checkout
    adoption = adoption(user_github, executor: AdoptionExecutor.new(credentials: JP_STORE))
    adoption.converge(owner_repo: "jp/snappy", checkout: checkout)

    When
    outcomes = adoption.converge(owner_repo: "jp/snappy", checkout: checkout)

    Then
    outcomes.map(&:class).tally == { AiFlow::Adoption::Outcome::Settled => 7, AiFlow::Adoption::Outcome::Finding => 1 }
    outcomes.find { |outcome| outcome.is_a?(AiFlow::Adoption::Outcome::Finding) }&.step == "ai-flow-jp App"

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "a checkout that is not a directory is refused before anything is read or written" do
    Given
    github = seeded_github

    When "converging on a path that does not exist"
    adoption(github).converge(owner_repo: "acme/widgets", checkout: "/nonexistent/checkout")

    Then
    raises AiFlow::Adoption::NoCheckoutError
    github.calls.empty?
  end

  test "a repository GitHub does not know fails before any file is written" do
    Given "an empty checkout and a repo the fake has not seeded"
    checkout = Dir.mktmpdir("ai-flow-adopt-")

    When
    adoption(FakeGitHub.new).converge(owner_repo: "acme/typo", checkout: checkout)

    Then
    raises AiFlow::GitHub::NotFound
    Dir.children(checkout).empty?

    Cleanup
    FileUtils.rm_rf(checkout)
  end

  test "outcomes are values: equal by kind and members" do
    Expect
    assert_value_semantics(
      AiFlow::Adoption::Outcome::Changed.new(step: "a", detail: "b"),
      equal_to: AiFlow::Adoption::Outcome::Changed.new(step: "a", detail: "b"),
      unequal_to: [
        AiFlow::Adoption::Outcome::Changed.new(step: "a", detail: "c"),
        AiFlow::Adoption::Outcome::Settled.new(step: "a", detail: "b"),
      ],
    )
    assert_value_semantics(
      AiFlow::Adoption::Outcome::Settled.new(step: "a", detail: "b"),
      equal_to: AiFlow::Adoption::Outcome::Settled.new(step: "a", detail: "b"),
      unequal_to: [AiFlow::Adoption::Outcome::Settled.new(step: "x", detail: "b")],
    )
    assert_value_semantics(
      AiFlow::Adoption::Outcome::Finding.new(step: "a", detail: "b", remedy: "c"),
      equal_to: AiFlow::Adoption::Outcome::Finding.new(step: "a", detail: "b", remedy: "c"),
      unequal_to: [AiFlow::Adoption::Outcome::Finding.new(step: "a", detail: "b", remedy: "d")],
    )
  end
end
