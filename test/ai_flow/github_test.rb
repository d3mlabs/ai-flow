# typed: true
# frozen_string_literal: true

require "test_helper"
require "json"

transform!(RSpock::AST::Transformation)
class AiFlow::GitHubTest < Minitest::Test
  # Plays back one canned `gh` response; GitHub's real argv construction and
  # JSON parsing run for real (the executor is the class's one seam).
  # Subclasses the real class so sorbet-runtime's sig checks accept it.
  class CannedExecutor < AiFlow::Executor
    attr_reader :command_lines, :stdins

    def initialize(out: "")
      @out = out
      @command_lines = []
      @stdins = []
    end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      @command_lines << argv.join(" ")
      @stdins << stdin
      [@out, "", true]
    end
  end

  test "open_pull_request_for_head filters by owner:branch and returns the first open PR" do
    Given "one open PR on the branch"
    executor = CannedExecutor.new(out: JSON.generate([{
      "number" => 12, "html_url" => "u",
      "head" => { "ref" => "ai/learn-pr-7" },
      "base" => { "ref" => "main", "repo" => { "full_name" => "d3mlabs/demo" } },
    }]))
    github = AiFlow::GitHub.new(executor: executor)

    When "looking the branch up"
    pr = github.open_pull_request_for_head("d3mlabs/demo", "ai/learn-pr-7")

    Then "the query carried the owner-qualified head filter and a typed PR came back"
    executor.command_lines.first == "gh api repos/d3mlabs/demo/pulls?state=open&head=d3mlabs:ai/learn-pr-7"
    T.must(pr).number == 12
    T.must(pr).html_url == "u"
    T.must(pr).repo == "d3mlabs/demo"
    T.must(pr).head_ref == "ai/learn-pr-7"

    Cleanup
    nil
  end

  test "sub_issues reads every page — a plan can grow past one (ai-flow#130)" do
    Given "a parent whose sub-issues span two pages, the integration issue on the second"
    issue = lambda do |number, title|
      { "number" => number, "title" => title, "body" => "", "html_url" => "u#{number}", "state" => "open",
        "repository_url" => "https://api.github.com/repos/d3mlabs/demo" }
    end
    pages = [[issue.call(1, "A"), issue.call(2, "B")], [issue.call(3, "Integration: Parent")]]
    executor = CannedExecutor.new(out: JSON.generate(pages))
    github = AiFlow::GitHub.new(executor: executor)

    When "listing the sub-issues"
    numbers = github.sub_issues("d3mlabs/demo", 7).map(&:number)

    Then "gh paginated and slurped at the largest page, and every page's issues came back in order"
    executor.command_lines.first == "gh api --paginate --slurp repos/d3mlabs/demo/issues/7/sub_issues?per_page=100"
    numbers == [1, 2, 3]

    Cleanup
    nil
  end

  test "an issue's assignees ride into the Issue value — a held sub-issue is a human's step (ai-flow#200)" do
    Given "a REST issue with one assignee"
    executor = CannedExecutor.new(out: JSON.generate({
      "number" => 2, "title" => "Ruleset", "body" => "", "html_url" => "u2", "state" => "open",
      "user" => { "login" => "ai-flow[bot]" }, "assignees" => [{ "login" => "jpduchesne" }],
      "repository_url" => "https://api.github.com/repos/d3mlabs/demo",
    }))
    github = AiFlow::GitHub.new(executor: executor)

    When "reading it"
    issue = github.issue("d3mlabs/demo", 2)

    Then "the logins are there and the issue reads as assigned"
    issue.assignees == ["jpduchesne"]
    issue.assigned?
    issue.ref == "d3mlabs/demo#2"

    Cleanup
    nil
  end

  test "blocked_by lists the native dependency edge, paginated like sub_issues" do
    Given "one blocker"
    executor = CannedExecutor.new(out: JSON.generate([[{
      "number" => 1, "title" => "Server API", "body" => "", "html_url" => "u1", "state" => "closed",
      "repository_url" => "https://api.github.com/repos/d3mlabs/demo",
    }]]))
    github = AiFlow::GitHub.new(executor: executor)

    When "reading the edges"
    blockers = github.blocked_by("d3mlabs/demo", 3)

    Then "the dependencies endpoint was walked and the blocker came back with its state"
    executor.command_lines.first == "gh api --paginate --slurp repos/d3mlabs/demo/issues/3/dependencies/blocked_by?per_page=100"
    blockers.map(&:ref) == ["d3mlabs/demo#1"]
    !T.must(blockers.first).open?

    Cleanup
    nil
  end

  test "add_blocked_by resolves the blocker's REST id, then POSTs it to the dependent's blocked_by" do
    Given "an executor answering every call with the blocker's id"
    executor = CannedExecutor.new(out: JSON.generate({ "id" => 400_001 }))
    github = AiFlow::GitHub.new(executor: executor)

    When "recording the edge across repos"
    github.add_blocked_by("d3mlabs/demo", 3, blocking_repo: "d3mlabs/other", blocking_number: 1)

    Then "the blocker was read first, then the edge posted with its id"
    executor.command_lines.fetch(0) == "gh api repos/d3mlabs/other/issues/1"
    executor.command_lines.fetch(1) == "gh api -X POST --input - repos/d3mlabs/demo/issues/3/dependencies/blocked_by"
    JSON.parse(T.must(executor.stdins.fetch(1))) == { "issue_id" => 400_001 }

    Cleanup
    nil
  end

  test "assign_issue POSTs the logins to the issue's assignees" do
    Given "an executor"
    executor = CannedExecutor.new(out: "{}")
    github = AiFlow::GitHub.new(executor: executor)

    When "assigning"
    github.assign_issue("d3mlabs/demo", 2, assignees: ["jpduchesne"])

    Then "the assignees endpoint got the list"
    executor.command_lines.fetch(0) == "gh api -X POST --input - repos/d3mlabs/demo/issues/2/assignees"
    JSON.parse(T.must(executor.stdins.fetch(0))) == { "assignees" => ["jpduchesne"] }

    Cleanup
    nil
  end

  test "review_comments hits the event-sourced review endpoint and returns raw nodes" do
    Given "one comment on the review"
    node = { "id" => 9, "body" => "/ask why?", "user" => { "login" => "jpduchesne" } }
    executor = CannedExecutor.new(out: JSON.generate([node]))
    github = AiFlow::GitHub.new(executor: executor)

    When "listing the review's comments"
    comments = github.review_comments("d3mlabs/demo", 3, 77)

    Then "the path is keyed by the review id (never 'latest review') and nodes come back raw"
    executor.command_lines.first == "gh api repos/d3mlabs/demo/pulls/3/reviews/77/comments?per_page=100"
    comments == [node]

    Cleanup
    nil
  end

  test "review_comments returns [] for a review with no line comments" do
    Given "an empty listing"
    github = AiFlow::GitHub.new(executor: CannedExecutor.new(out: "[]"))

    Expect
    github.review_comments("d3mlabs/demo", 3, 77).empty?

    Cleanup
    nil
  end

  test "open_pull_request_for_head returns nil when no PR is open on the branch" do
    Given "an empty listing"
    github = AiFlow::GitHub.new(executor: CannedExecutor.new(out: "[]"))

    Expect
    github.open_pull_request_for_head("d3mlabs/demo", "ai/learn-scan").nil?

    Cleanup
    nil
  end

  test "close_pull_request patches the PR state to closed" do
    Given "a PR to retire"
    executor = CannedExecutor.new
    github = AiFlow::GitHub.new(executor: executor)

    When "closing"
    github.close_pull_request("d3mlabs/demo", 500)

    Then "a PATCH with the closed state went to the pulls endpoint"
    executor.command_lines.first == "gh api -X PATCH --input - repos/d3mlabs/demo/pulls/500"
    executor.stdins.first == JSON.generate({ state: "closed" })

    Cleanup
    nil
  end

  test "create_pull_request POSTs the branch pair and returns the created PR" do
    Given "an API that answers with the created PR"
    executor = CannedExecutor.new(out: JSON.generate({
      "number" => 7, "html_url" => "u",
      "head" => { "ref" => "ai/7-x" },
      "base" => { "ref" => "main", "repo" => { "full_name" => "d3mlabs/demo" } },
    }))
    github = AiFlow::GitHub.new(executor: executor)

    When "opening a PR"
    pr = github.create_pull_request(
      "d3mlabs/demo", title: "t", body: "b", head: "ai/7-x", base: "main",
    )

    Then "the payload carried the branch pair and a typed PR came back"
    executor.command_lines.first == "gh api -X POST --input - repos/d3mlabs/demo/pulls"
    executor.stdins.first ==
      JSON.generate({ title: "t", body: "b", head: "ai/7-x", base: "main", draft: false })
    pr.number == 7
    pr.repo == "d3mlabs/demo"
    pr.head_ref == "ai/7-x"

    Cleanup
    nil
  end

  test "issue_comments coerces the REST page into Comment values at the boundary" do
    Given "one page with a signed and a ghost-authored comment"
    executor = CannedExecutor.new(out: JSON.generate([
      { "id" => 42, "body" => "earlier question", "user" => { "login" => "jpduchesne" },
        "html_url" => "https://github.com/d3mlabs/demo/issues/7#issuecomment-42",
        "created_at" => "2026-07-30T12:00:00Z" },
      { "id" => 43, "body" => "orphaned", "user" => nil,
        "html_url" => "https://github.com/d3mlabs/demo/issues/7#issuecomment-43",
        "created_at" => "2026-07-30T13:00:00Z" },
    ]))
    github = AiFlow::GitHub.new(executor: executor)

    When "listing the conversation"
    comments = github.issue_comments("d3mlabs/demo", 7)

    Then "typed comments came back, timestamp parsed and ghost author coerced to empty"
    first = T.must(comments.first)
    first.id == 42
    first.author == "jpduchesne"
    first.body == "earlier question"
    first.html_url == "https://github.com/d3mlabs/demo/issues/7#issuecomment-42"
    first.created_at == Time.utc(2026, 7, 30, 12)
    T.must(comments.last).author == ""

    Cleanup
    nil
  end

  test "post_issue_comment returns the created Comment" do
    Given "an API that answers with the created comment"
    executor = CannedExecutor.new(out: JSON.generate(
      { "id" => 9, "body" => "posted", "user" => { "login" => "ai-flow[bot]" },
        "html_url" => "https://github.com/d3mlabs/demo/issues/7#issuecomment-9",
        "created_at" => "2026-07-30T12:00:00Z" },
    ))
    github = AiFlow::GitHub.new(executor: executor)

    When "posting"
    comment = github.post_issue_comment("d3mlabs/demo", 7, "posted")

    Then "the typed comment came back"
    comment.id == 9
    comment.author == "ai-flow[bot]"
    comment.body == "posted"

    Cleanup
    nil
  end

  test "issue_comment fetches one comment by id and coerces it" do
    Given "an API that answers with the comment"
    executor = CannedExecutor.new(out: JSON.generate(
      { "id" => 1001, "body" => "> ✅ **/build**", "user" => { "login" => "ai-flow[bot]" },
        "html_url" => "https://github.com/d3mlabs/demo/issues/7#issuecomment-1001",
        "created_at" => "2026-07-30T12:00:00Z" },
    ))
    github = AiFlow::GitHub.new(executor: executor)

    When "reading it back"
    comment = github.issue_comment("d3mlabs/demo", 1001)

    Then "the comments endpoint was hit and a typed comment came back"
    executor.command_lines.first == "gh api repos/d3mlabs/demo/issues/comments/1001"
    comment.id == 1001
    comment.body == "> ✅ **/build**"

    Cleanup
    nil
  end

  test "pull_request fetches one PR by number and coerces it" do
    Given "an API that answers with the PR"
    executor = CannedExecutor.new(out: JSON.generate({
      "number" => 12, "html_url" => "https://github.com/d3mlabs/demo/pull/12",
      "head" => { "ref" => "ai/12-x" },
      "base" => { "ref" => "main", "repo" => { "full_name" => "d3mlabs/demo" } },
    }))
    github = AiFlow::GitHub.new(executor: executor)

    When "fetching it"
    pr = github.pull_request("d3mlabs/demo", 12)

    Then "the pulls endpoint was hit and a typed PR came back"
    executor.command_lines.first == "gh api repos/d3mlabs/demo/pulls/12"
    pr.number == 12
    pr.repo == "d3mlabs/demo"
    pr.head_ref == "ai/12-x"

    Cleanup
    nil
  end

  test "user_id resolves a login to its numeric id" do
    Given "an API that answers with the user"
    executor = CannedExecutor.new(out: JSON.generate({ "login" => "jane", "id" => 777 }))
    github = AiFlow::GitHub.new(executor: executor)

    When "resolving"
    id = github.user_id("jane")

    Then "the users endpoint was hit and the id came back"
    executor.command_lines.first == "gh api users/jane"
    id == 777

    Cleanup
    nil
  end

  test "Comment#with_body returns a copy, leaving the original untouched" do
    Given "a comment whose body carries noise to strip"
    comment = AiFlow::GitHub::Comment.new(
      id: 1, author: "jpduchesne", body: "original <details>diff</details>",
      html_url: "u", created_at: Time.utc(2026, 7, 30),
    )

    When "replacing the body"
    stripped = comment.with_body("original (collapsed diff omitted)")

    Then "the copy carries the new body and everything else; the original is unchanged"
    stripped.body == "original (collapsed diff omitted)"
    stripped.id == 1
    stripped.author == "jpduchesne"
    comment.body == "original <details>diff</details>"

    Cleanup
    nil
  end

  test "unresolved_review_threads flattens GraphQL nodes into ReviewThread values" do
    Given "one resolved and one unresolved thread, the latter with a ghost-authored reply"
    executor = CannedExecutor.new(out: JSON.generate(
      { "data" => { "repository" => { "pullRequest" => { "reviewThreads" => { "nodes" => [
        { "isResolved" => true, "path" => "done.rb",
          "comments" => { "nodes" => [
            { "databaseId" => 1, "body" => "old", "diffHunk" => "@@", "url" => "u",
              "author" => { "login" => "a" } },
          ] } },
        { "isResolved" => false, "path" => "lib/thing.rb",
          "comments" => { "nodes" => [
            { "databaseId" => 91, "body" => "this walk is O(n^2)", "diffHunk" => "@@ -1 +1 @@",
              "url" => "https://github.com/d3mlabs/demo/pull/7#discussion_r91",
              "author" => { "login" => "jpduchesne" } },
            { "databaseId" => 92, "body" => "agreed", "diffHunk" => "@@ -1 +1 @@", "url" => "u2",
              "author" => nil },
          ] } },
      ] } } } } },
    ))
    github = AiFlow::GitHub.new(executor: executor)

    When "sweeping the PR"
    threads = github.unresolved_review_threads("d3mlabs/demo", 7)

    Then "only the unresolved thread came back, flattened into typed values"
    threads.size == 1
    thread = T.must(threads.first)
    thread.path == "lib/thing.rb"
    thread.diff_hunk == "@@ -1 +1 @@"
    thread.first_comment_id == 91
    thread.comments.map(&:author) == ["jpduchesne", ""]
    T.must(thread.comments.first).body == "this walk is O(n^2)"
    T.must(thread.comments.first).url == "https://github.com/d3mlabs/demo/pull/7#discussion_r91"

    Cleanup
    nil
  end

  test "unresolved_review_threads renders a Bot author in the REST login form" do
    Given "a thread where the App replied — GraphQL reports Bot logins without the [bot] suffix"
    executor = CannedExecutor.new(out: JSON.generate(
      { "data" => { "repository" => { "pullRequest" => { "reviewThreads" => { "nodes" => [
        { "isResolved" => false, "path" => "lib/thing.rb",
          "comments" => { "nodes" => [
            { "databaseId" => 91, "body" => "/ask why?", "diffHunk" => "@@", "url" => "u",
              "author" => { "login" => "jpduchesne", "__typename" => "User" } },
            { "databaseId" => 92, "body" => "Because.", "diffHunk" => "@@", "url" => "u2",
              "author" => { "login" => "d3mlabs-ai-flow", "__typename" => "Bot" } },
          ] } },
      ] } } } } },
    ))
    github = AiFlow::GitHub.new(executor: executor)

    When "sweeping the PR"
    thread = T.must(github.unresolved_review_threads("d3mlabs/demo", 7).first)

    Then "the bot's login matches what REST (and CommitIdentity.bot_login) would say"
    thread.comments.map(&:author) == ["jpduchesne", "d3mlabs-ai-flow[bot]"]

    Cleanup
    nil
  end

  test "react_to_comment posts the reaction to the surface's namespace" do
    Given "a plain issue comment to acknowledge"
    executor = CannedExecutor.new
    github = AiFlow::GitHub.new(executor: executor)

    When "reacting"
    github.react_to_comment("d3mlabs/demo", 55, "eyes")

    Then "the reaction went to the issues namespace"
    executor.command_lines.first == "gh api -X POST --input - repos/d3mlabs/demo/issues/comments/55/reactions"
    executor.stdins.first == JSON.generate({ content: "eyes" })

    Cleanup
    nil
  end

  test "graphql flags string variables -f and non-strings -F, returning data" do
    Given "an API that answers a mutation"
    executor = CannedExecutor.new(out: JSON.generate({ "data" => { "ok" => true } }))
    github = AiFlow::GitHub.new(executor: executor)

    When "running a query with mixed variable types"
    data = github.graphql("query($id: Int!, $name: String!) {}", id: 12, name: "x")

    Then "typed flags per variable, and the data object came back"
    executor.command_lines.first ==
      "gh api graphql -f query=query($id: Int!, $name: String!) {} -F id=12 -f name=x"
    data == { "ok" => true }

    Cleanup
    nil
  end

  test "Title.fit passes a title GitHub accepts through unchanged" do
    Given "titles at and under the limit"
    short = "Carve system"
    at_limit = "x" * AiFlow::GitHub::Title::LIMIT

    Expect
    AiFlow::GitHub::Title.fit(short) == short
    AiFlow::GitHub::Title.fit(at_limit) == at_limit
    AiFlow::GitHub::Title.fits?(at_limit)
  end

  test "Title.fit clips a title GitHub would refuse to within the limit, ending in an ellipsis" do
    Given "titles past the limit, one breaking on a space"
    over = "x" * (AiFlow::GitHub::Title::LIMIT + 1)
    wordy = "#{"word " * 100}tail"

    When "fitting them"
    fitted_over = AiFlow::GitHub::Title.fit(over)
    fitted_wordy = AiFlow::GitHub::Title.fit(wordy)

    Then "exactly the limit for the solid one; no trailing space before the ellipsis for the wordy one"
    fitted_over == "#{"x" * (AiFlow::GitHub::Title::LIMIT - 1)}…"
    fitted_wordy.end_with?("word…")
    AiFlow::GitHub::Title.fits?(fitted_wordy)
    wordy.start_with?(fitted_wordy.delete_suffix("…"))

    Cleanup
    nil
  end

  # Fails every gh call the way gh reports an HTTP error on stderr.
  class FailingExecutor < AiFlow::Executor
    def initialize(stderr:)
      @stderr = stderr
    end

    def capture(*argv, stdin: nil, chdir: nil, env: {})
      ["", @stderr, false]
    end
  end

  test "a gh 404 is a NotFound carrying gh's words" do
    Given "gh answering Not Found"
    github = AiFlow::GitHub.new(executor: FailingExecutor.new(stderr: "gh: Not Found (HTTP 404)\n"))

    When "reading a repository"
    read = -> { github.repository("acme/widgets") }

    Then "the typed error carries gh's words"
    error = assert_raises(AiFlow::GitHub::NotFound) { read.call }
    error.message == "gh api repos/acme/widgets failed: gh: Not Found (HTTP 404)"
  end

  test "a gh 403 is a Forbidden carrying gh's words — a refusal, not an absence" do
    Given "gh answering Forbidden"
    github = AiFlow::GitHub.new(executor: FailingExecutor.new(stderr: "gh: Resource not accessible by integration (HTTP 403)\n"))

    When "reading a repository"
    read = -> { github.repository("acme/widgets") }

    Then
    error = assert_raises(AiFlow::GitHub::Forbidden) { read.call }
    !error.is_a?(AiFlow::GitHub::NotFound)
    error.message == "gh api repos/acme/widgets failed: gh: Resource not accessible by integration (HTTP 403)"
  end

  test "any other gh failure stays the plain Error" do
    Given "gh answering a server error"
    github = AiFlow::GitHub.new(executor: FailingExecutor.new(stderr: "gh: Server Error (HTTP 502)\n"))

    When "reading a repository"
    error = begin
      github.repository("acme/widgets")
    rescue AiFlow::GitHub::Error => e
      e
    end

    Then
    error.instance_of?(AiFlow::GitHub::Error)

    Cleanup
    nil
  end

  test "repository reads the id, visibility and owner kind the adoption steps key on" do
    Given
    executor = CannedExecutor.new(out: JSON.generate({
      "id" => 777, "full_name" => "acme/widgets", "visibility" => "public", "owner" => { "login" => "acme", "type" => "Organization" },
    }))

    When
    repository = AiFlow::GitHub.new(executor: executor).repository("acme/widgets")

    Then
    executor.command_lines == ["gh api repos/acme/widgets"]
    repository.id == 777
    repository.owner.login == "acme"
    repository.owner.kind == AiFlow::GitHub::Owner::Kind::Organization
    !repository.owner.user?
    repository.public?

    Cleanup
    nil
  end

  test "convert_app_manifest POSTs the code to the conversion endpoint and reads the App, its key included" do
    Given "GitHub's conversion answer"
    executor = CannedExecutor.new(out: JSON.generate({
      "id" => 4242, "slug" => "ai-flow-jp", "client_id" => "Iv1.abc", "pem" => "-----BEGIN RSA PRIVATE KEY-----\nk\n",
      "webhook_secret" => "ignored", "client_secret" => "ignored",
    }))

    When
    app = AiFlow::GitHub.new(executor: executor).convert_app_manifest("tempcode")

    Then
    executor.command_lines == ["gh api -X POST app-manifests/tempcode/conversions"]
    app.id == 4242
    app.slug == "ai-flow-jp"
    app.client_id == "Iv1.abc"
    app.private_key == "-----BEGIN RSA PRIVATE KEY-----\nk\n"

    Cleanup
    nil
  end

  test "repo_secret? is true when the secret's metadata reads, false on gh's 404" do
    Given "a present secret and an absent one"
    present = AiFlow::GitHub.new(executor: CannedExecutor.new(out: JSON.generate({ "name" => "CURSOR_API_KEY" })))
    absent = AiFlow::GitHub.new(executor: FailingExecutor.new(stderr: "gh: Not Found (HTTP 404)\n"))

    Expect
    present.repo_secret?("jp/snappy", "CURSOR_API_KEY") == true
    absent.repo_secret?("jp/snappy", "CURSOR_API_KEY") == false
  end

  test "set_repo_secret runs gh secret set with the value on stdin, never in argv" do
    Given
    executor = CannedExecutor.new

    When
    AiFlow::GitHub.new(executor: executor).set_repo_secret("jp/snappy", "AI_FLOW_APP_PRIVATE_KEY", "pem-text")

    Then
    executor.command_lines == ["gh secret set AI_FLOW_APP_PRIVATE_KEY --repo jp/snappy"]
    executor.stdins == ["pem-text"]

    Cleanup
    nil
  end

  test "set_repo_secret raises a typed Error carrying gh's words when gh refuses" do
    Given
    github = AiFlow::GitHub.new(executor: FailingExecutor.new(stderr: "gh: HTTP 403: Resource not accessible by integration\n"))

    When
    write = -> { github.set_repo_secret("jp/snappy", "CURSOR_API_KEY", "v") }

    Then
    error = assert_raises(AiFlow::GitHub::Error) { write.call }
    error.message.include?("gh secret set CURSOR_API_KEY --repo jp/snappy failed")
    error.message.include?("HTTP 403")

    Cleanup
    nil
  end

  test "org_secret reads an org secret's visibility as the typed enum" do
    Given
    executor = CannedExecutor.new(out: JSON.generate({ "name" => "CURSOR_API_KEY", "visibility" => "selected" }))

    When
    secret = AiFlow::GitHub.new(executor: executor).org_secret("acme", "CURSOR_API_KEY")

    Then
    executor.command_lines == ["gh api orgs/acme/actions/secrets/CURSOR_API_KEY"]
    secret.visibility == AiFlow::GitHub::OrgSecret::Visibility::Selected

    Cleanup
    nil
  end

  test "org_secret_repositories unwraps the keyed pages the secrets listing paginates in" do
    Given "two pages, each an object carrying its repositories"
    pages = [
      { "total_count" => 3, "repositories" => [{ "full_name" => "acme/a" }, { "full_name" => "acme/b" }] },
      { "total_count" => 3, "repositories" => [{ "full_name" => "acme/c" }] },
    ]
    executor = CannedExecutor.new(out: JSON.generate(pages))

    When
    names = AiFlow::GitHub.new(executor: executor).org_secret_repositories("acme", "CURSOR_API_KEY")

    Then
    executor.command_lines == ["gh api --paginate --slurp orgs/acme/actions/secrets/CURSOR_API_KEY/repositories?per_page=100"]
    names == ["acme/a", "acme/b", "acme/c"]

    Cleanup
    nil
  end

  test "add_org_secret_repository PUTs the repo by id, with no body" do
    Given
    executor = CannedExecutor.new(out: "")

    When
    AiFlow::GitHub.new(executor: executor).add_org_secret_repository("acme", "CURSOR_API_KEY", 777)

    Then
    executor.command_lines == ["gh api -X PUT orgs/acme/actions/secrets/CURSOR_API_KEY/repositories/777"]
    executor.stdins == [nil]

    Cleanup
    nil
  end

  test "org_app_installations lists the org's installations with their selection, typed" do
    Given
    pages = [{ "total_count" => 1, "installations" => [
      { "id" => 55, "app_slug" => "ai-flow", "repository_selection" => "selected" },
    ] }]
    executor = CannedExecutor.new(out: JSON.generate(pages))

    When
    installations = AiFlow::GitHub.new(executor: executor).org_app_installations("acme")

    Then
    executor.command_lines == ["gh api --paginate --slurp orgs/acme/installations?per_page=100"]
    installations.map(&:id) == [55]
    installations.map(&:app_slug) == ["ai-flow"]
    installations.map(&:repository_selection) == [AiFlow::GitHub::AppInstallation::RepositorySelection::Selected]

    Cleanup
    nil
  end

  test "installation_repositories reads the user-visible repos of one installation" do
    Given
    pages = [{ "total_count" => 1, "repositories" => [{ "full_name" => "acme/widgets" }] }]
    executor = CannedExecutor.new(out: JSON.generate(pages))

    When
    names = AiFlow::GitHub.new(executor: executor).installation_repositories(55)

    Then
    executor.command_lines == ["gh api --paginate --slurp user/installations/55/repositories?per_page=100"]
    names == ["acme/widgets"]

    Cleanup
    nil
  end
end
