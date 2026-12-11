# typed: strict
# frozen_string_literal: true

require "json"
require "time"

module AiFlow
  # GitHub API access via the `gh` CLI (authenticated with the workflow's
  # GH_TOKEN). JSON payloads go through `--input -` so bodies never hit argv.
  class GitHub
    extend T::Sig

    class Error < StandardError; end

    # The endpoint answered 404: the resource does not exist, or this
    # token cannot see it (GitHub hides both behind one status). Typed
    # apart from Error because `adopt` reads absence as a fact to report —
    # a secret not created, an App not installed — never as a crash.
    class NotFound < Error; end
    # GitHub refused the call for this credential (HTTP 403): the thing
    # exists, this login may not read or write it.
    class Forbidden < Error; end

    PULL_REQUEST_URL = %r{\Ahttps://github\.com/(?<repo>[\w.-]+/[\w.-]+)/pull/(?<number>\d+)\z}

    # How gh spells a 404 on stderr (`gh: Not Found (HTTP 404)`).
    NOT_FOUND_STATUS = "HTTP 404"
    # How gh spells a 403 on stderr (`gh: … (HTTP 403)`).
    FORBIDDEN_STATUS = "HTTP 403"

    # The title GitHub accepts for a pull request: at most LIMIT characters
    # (the REST API answers 422 Validation Failed above it). Issue titles
    # are not bound the same way, and /build opens a PR under the issue's
    # title verbatim — so a title born in /split has to fit a PR, and a
    # title that reaches /build too long is clipped rather than failing a
    # finished build at its last step (ai-flow#156).
    module Title
      extend T::Sig

      LIMIT = 256
      ELLIPSIS = "…"

      class << self
        extend T::Sig

        # @param title [String]
        # @return [Boolean] whether a PR may carry this title as is
        sig { params(title: String).returns(T::Boolean) }
        def fits?(title)
          title.length <= LIMIT
        end

        # @param title [String]
        # @return [String] the title unchanged when it fits, else clipped
        #   to within LIMIT characters and ended with an ellipsis
        sig { params(title: String).returns(String) }
        def fit(title)
          return title if fits?(title)

          "#{T.must(title[0, LIMIT - ELLIPSIS.length]).rstrip}#{ELLIPSIS}"
        end
      end
    end

    # `repo` is the "owner/repo" the issue lives in (derived from
    # repository_url) — sub-issues may live in a different repo than their
    # parent, so it can't be assumed from context. `body` and `state` are
    # props: the in-memory test fake mutates them on update_issue_body and
    # close_issue. Every field is non-nilable: both builders (the REST
    # to_issue and the GraphQL parent_issue) receive fully hydrated issue
    # objects, so there is no partial shape to represent.
    class Issue < T::Struct
      extend T::Sig

      const :number, Integer
      const :title, String
      prop :body, String
      const :html_url, String
      prop :state, String
      const :repo, String
      # The issue author's login, "" for ghost/deleted users — the
      # provenance gate's input when a body is ingested without a human
      # pointing a command at it (parent plans, origin replays).
      const :author, String, default: ""
      # Assignee logins. GitHub assigns only user accounts with repository
      # access — never an App's bot identity — so an assignee is a human,
      # and on a sub-issue of a split plan it means the step is theirs
      # (/build --split holds it). A prop: the fake mutates it on assign.
      prop :assignees, T::Array[String], default: []

      # @return [Boolean] whether the issue is open
      sig { returns(T::Boolean) }
      def open?
        state == "open"
      end

      # @return [Boolean] whether a human holds the issue
      sig { returns(T::Boolean) }
      def assigned?
        !assignees.empty?
      end

      # @return [String] "owner/repo#n" — the issue's qualified reference
      sig { returns(String) }
      def ref
        "#{repo}##{number}"
      end
    end

    # One conversation comment (issues and PR conversations share the REST
    # issues namespace). `author` is the login, "" for ghost/deleted users.
    # `created_at` is parsed at the boundary — no consumer re-parses strings.
    class Comment < T::Struct
      extend T::Sig

      const :id, Integer
      const :author, String
      const :body, String
      const :html_url, String
      const :created_at, Time

      # A copy with the body replaced — consumers strip noise (collapsed
      # <details> diffs) without mutating a shared collection.
      #
      # @param body [String]
      # @return [Comment]
      sig { params(body: String).returns(Comment) }
      def with_body(body)
        Comment.new(id: id, author: author, body: body, html_url: html_url, created_at: created_at)
      end
    end

    # One unresolved PR review thread — /build's feedback sweep unit. The
    # GraphQL node is flattened at the boundary: the hunk and the REST id of
    # the first comment (the replies API anchors on it) are hoisted off the
    # comment page, which can be empty — hence the nilable id and "" hunk.
    class ReviewThread < T::Struct
      # One comment in the thread's conversation. `author` is the login,
      # "" for ghost/deleted users.
      class Comment < T::Struct
        extend T::Sig

        const :author, String
        const :body, String
        const :url, String

        # A copy with the body replaced — consumers rewrite a comment's text
        # (a refused command reduced to its instruction) without mutating a
        # shared collection.
        #
        # @param body [String]
        # @return [Comment]
        sig { params(body: String).returns(Comment) }
        def with_body(body)
          Comment.new(author: author, body: body, url: url)
        end
      end

      const :path, String
      const :diff_hunk, String
      const :first_comment_id, T.nilable(Integer)
      const :comments, T::Array[Comment]
    end

    # A pull request, as the commands consume it: the number anchors API
    # calls (close, assign), the URL lands in result comments, and the
    # repo/head pair is what a stacked follow-up build cuts its branch from
    # (--split builds dependents on their dependencies' PR heads).
    # `merged_at` is nil until the PR merges; a merged PR's head branch is
    # ordinarily gone (GitHub deletes it on merge), so anything that would
    # fetch or target the head must look at `merged?` first and use
    # `base_ref` instead — the work is on that branch now.
    class PullRequest < T::Struct
      extend T::Sig

      const :number, Integer
      const :html_url, String
      const :repo, String
      const :head_ref, String
      const :base_ref, String
      const :merged_at, T.nilable(String), default: nil

      # @return [Boolean] whether the PR has merged
      sig { returns(T::Boolean) }
      def merged?
        !merged_at.nil?
      end

      # @return [String] the branch a build should sit on today: the head
      #   while the PR is open, its base once it has merged into it
      sig { returns(String) }
      def current_ref
        merged? ? base_ref : head_ref
      end
    end

    # A repository as the org-side adoption steps need it: the numeric id
    # is what the org-secret selected-repositories API keys on, and the
    # visibility decides whether a `private` org secret can reach it.
    # The account a repository belongs to. GitHub's two kinds of owner —
    # a user and an organization — are one noun to the App model (either
    # owns Apps and installs them) and two to adoption: an org has
    # org-level secrets and an installations listing its owner can read,
    # a user has neither.
    class Owner < T::Struct
      extend T::Sig

      # GitHub's `type` on an owner object.
      class Kind < T::Enum
        enums do
          User = new("User")
          Organization = new("Organization")
        end
      end

      const :login, String
      const :kind, Kind

      # @return [Boolean] whether the owner is a user account
      sig { returns(T::Boolean) }
      def user?
        kind == Kind::User
      end
    end

    class Repository < T::Struct
      extend T::Sig

      const :id, Integer
      const :full_name, String
      # GitHub's word: "public", "private", or "internal" (enterprise).
      const :visibility, String
      const :owner_kind, Owner::Kind

      # @return [Owner] the account the full_name is under
      sig { returns(Owner) }
      def owner
        Owner.new(login: full_name.split("/", 2).fetch(0), kind: owner_kind)
      end

      # @return [Boolean] whether the repo is public
      sig { returns(T::Boolean) }
      def public?
        visibility == "public"
      end
    end

    # A GitHub App as its owner holds it: what the App-manifest conversion
    # answers with and what a job needs to mint installation tokens. The
    # private key is the PEM text; the client id is the App's newer
    # identifier (`actions/create-github-app-token` is moving to it,
    # ai-flow#78).
    class App < T::Struct
      const :id, Integer
      const :slug, String
      const :client_id, String
      const :private_key, String
    end

    # An organization Actions secret: its name and which repos see it.
    class OrgSecret < T::Struct
      # GitHub's three visibilities for an org secret.
      class Visibility < T::Enum
        enums do
          All = new("all")
          Private = new("private")
          Selected = new("selected")
        end
      end

      const :name, String
      const :visibility, Visibility
    end

    # One GitHub App installed in an organization, as the org's owner sees
    # it: which App (by slug), and whether it covers every repo or a
    # selected list.
    class AppInstallation < T::Struct
      # GitHub's two repository selections for an installation.
      class RepositorySelection < T::Enum
        enums do
          All = new("all")
          Selected = new("selected")
        end
      end

      const :id, Integer
      const :app_slug, String
      const :repository_selection, RepositorySelection
    end

    class << self
      extend T::Sig

      # The repo and number a PR url names.
      #
      # @param url [String] https://github.com/<owner>/<repo>/pull/<n>
      # @return [Array(String, Integer)] "owner/repo" and the number
      # @raise [Error] when the url is not a PR's
      sig { params(url: String).returns([String, Integer]) }
      def parse_pull_request_url(url)
        match = PULL_REQUEST_URL.match(url)
        raise Error, "not a pull request url: #{url.inspect}" unless match

        [T.must(match[:repo]), Integer(T.must(match[:number]), 10)]
      end
    end

    # @param executor [AiFlow::Executor]
    sig { params(executor: Executor).void }
    def initialize(executor: Executor.new)
      @executor = executor
      # Memoization stores for the routing menus (see owner_repos /
      # app_installed_repos) — read several times per run.
      @owner_repos = T.let({}, T::Hash[String, T::Array[String]])
      @app_installed_repos = T.let(nil, T.nilable(T::Array[String]))
    end

    # @param path [String] REST path, e.g. "repos/o/r/issues/1"
    # @param method [String, nil] HTTP method (nil = GET)
    # @param payload [Hash, nil] JSON body
    # @return [Object] parsed JSON response (nil for empty responses)
    sig do
      params(path: String, method: T.nilable(String), payload: T.nilable(T::Hash[T.untyped, T.untyped]))
        .returns(T.untyped)
    end
    def api(path, method: nil, payload: nil)
      argv = ["gh", "api"]
      argv += ["-X", method] if method
      argv += ["--input", "-"] if payload
      argv << path
      # T.unsafe: splatting a runtime-built argv into capture's rest param
      # is beyond Sorbet's static splat support (srb.help/7019).
      out, err, ok = T.unsafe(@executor).capture(*argv, stdin: payload && JSON.generate(payload))
      raise_api_error(path, err) unless ok

      out.empty? ? nil : JSON.parse(out)
    end

    # Every element of a list endpoint, across pages. One page is 30 by
    # default and a plan's sub-issues grow past it (ai-flow#130); gh walks
    # the Link headers (--paginate) and --slurp wraps the pages in one
    # array so the output stays one JSON document.
    #
    # @param path [String] the endpoint, without a per_page parameter
    # @return [Array<Hash>] the pages, flattened, in order
    sig { params(path: String).returns(T::Array[T::Hash[String, T.untyped]]) }
    def api_list(path)
      separator = path.include?("?") ? "&" : "?"
      out, err, ok = @executor.capture("gh", "api", "--paginate", "--slurp", "#{path}#{separator}per_page=100")
      raise_api_error(path, err) unless ok
      return [] if out.empty?

      T.cast(JSON.parse(out), T::Array[T::Array[T::Hash[String, T.untyped]]]).flatten(1)
    end

    # Every element of a list endpoint whose pages are objects carrying the
    # list under one key (`{total_count, repositories: [...]}` — the shape
    # of the secrets and installations listings), across pages. Same
    # --paginate --slurp walk as api_list; the pages are unwrapped here.
    #
    # @param path [String] the endpoint, without a per_page parameter
    # @param key [String] the list's key inside each page
    # @return [Array<Hash>] the pages' lists, concatenated in order
    sig { params(path: String, key: String).returns(T::Array[T::Hash[String, T.untyped]]) }
    def api_keyed_list(path, key)
      separator = path.include?("?") ? "&" : "?"
      out, err, ok = @executor.capture("gh", "api", "--paginate", "--slurp", "#{path}#{separator}per_page=100")
      raise_api_error(path, err) unless ok
      return [] if out.empty?

      pages = T.cast(JSON.parse(out), T::Array[T::Hash[String, T.untyped]])
      pages.flat_map { |page| T.cast(page.fetch(key), T::Array[T::Hash[String, T.untyped]]) }
    end

    # @param query [String] GraphQL query/mutation with $variables
    # @param variables [Hash]
    # @return [Hash] the "data" object
    sig do
      params(query: String, variables: T::Hash[Symbol, T.untyped])
        .returns(T::Hash[String, T.untyped])
    end
    def graphql(query, variables = {})
      argv = ["gh", "api", "graphql"]
      argv += ["-f", "query=#{query}"]
      variables.each do |key, value|
        flag = value.is_a?(String) ? "-f" : "-F"
        argv += [flag, "#{key}=#{value}"]
      end
      # T.unsafe: same runtime-built argv splat as api (srb.help/7019).
      out, err, ok = T.unsafe(@executor).capture(*argv)
      raise Error, "gh graphql failed: #{err.strip}" unless ok

      JSON.parse(out).fetch("data")
    end

    # @param owner_repo [String]
    # @param number [Integer]
    # @return [Issue]
    sig { params(owner_repo: String, number: Integer).returns(Issue) }
    def issue(owner_repo, number)
      to_issue(api("repos/#{owner_repo}/issues/#{number}"))
    end

    # @return [Issue] the created issue
    sig { params(owner_repo: String, title: String, body: String).returns(Issue) }
    def create_issue(owner_repo, title:, body:)
      to_issue(api("repos/#{owner_repo}/issues", method: "POST", payload: { title: title, body: body }))
    end

    # @return [Issue] the updated issue
    sig { params(owner_repo: String, number: Integer, body: String).returns(Issue) }
    def update_issue_body(owner_repo, number, body:)
      to_issue(api("repos/#{owner_repo}/issues/#{number}", method: "PATCH", payload: { body: body }))
    end

    # @param owner_repo [String]
    # @param number [Integer]
    # @param comment [String, nil] posted before closing, when given
    # @return [void]
    sig { params(owner_repo: String, number: Integer, comment: T.nilable(String)).void }
    def close_issue(owner_repo, number, comment: nil)
      post_issue_comment(owner_repo, number, comment) if comment
      api("repos/#{owner_repo}/issues/#{number}", method: "PATCH", payload: { state: "closed" })
    end

    # @return [Comment] the created comment
    sig { params(owner_repo: String, number: Integer, body: String).returns(Comment) }
    def post_issue_comment(owner_repo, number, body)
      to_comment(api("repos/#{owner_repo}/issues/#{number}/comments", method: "POST", payload: { body: body }))
    end

    # One comment by id — how the --split orchestrator reads a child
    # /build's panel back off the comment it posted (ai-flow#115).
    #
    # @return [Comment]
    sig { params(owner_repo: String, comment_id: Integer).returns(Comment) }
    def issue_comment(owner_repo, comment_id)
      to_comment(api("repos/#{owner_repo}/issues/comments/#{comment_id}"))
    end

    # The issue's conversation, oldest first. One page of 100 covers our
    # review threads; quote-context resolution degrades gracefully (verbatim
    # fallback) if a source comment ever falls past the cap.
    #
    # @return [Array<Comment>]
    sig { params(owner_repo: String, number: Integer).returns(T::Array[Comment]) }
    def issue_comments(owner_repo, number)
      list = api("repos/#{owner_repo}/issues/#{number}/comments?per_page=100") || []
      list.map { |data| to_comment(data) }
    end

    # Edit an issue/PR-conversation comment in place (the noise-minimization
    # protocol: results append into the command comment, no reply comments).
    #
    # @return [void]
    sig { params(owner_repo: String, comment_id: Integer, body: String).void }
    def update_issue_comment(owner_repo, comment_id, body:)
      api("repos/#{owner_repo}/issues/comments/#{comment_id}", method: "PATCH", payload: { body: body })
    end

    # Same, for line-anchored PR review comments (different REST namespace).
    #
    # @return [void]
    sig { params(owner_repo: String, comment_id: Integer, body: String).void }
    def update_review_comment(owner_repo, comment_id, body:)
      api("repos/#{owner_repo}/pulls/comments/#{comment_id}", method: "PATCH", payload: { body: body })
    end

    # Reply in a PR review comment thread.
    #
    # @return [void]
    sig { params(owner_repo: String, pull_number: Integer, comment_id: Integer, body: String).void }
    def reply_to_review_comment(owner_repo, pull_number, comment_id, body)
      api(
        "repos/#{owner_repo}/pulls/#{pull_number}/comments/#{comment_id}/replies",
        method: "POST", payload: { body: body },
      )
    end

    # A submitted review's own line-anchored comments, in review order —
    # the review-unit dispatch's enumeration (ai-flow#73). Event-sourced by
    # review id, never "the PR's latest review". Returned as raw REST nodes
    # (the same shape the pull_request_review_comment webhook carries under
    # "comment"): Context::ReviewComment is the coercion boundary, and it
    # consumes exactly this shape.
    #
    # @return [Array<Hash>] raw review-comment payload nodes
    sig do
      params(owner_repo: String, pull_number: Integer, review_id: Integer)
        .returns(T::Array[T::Hash[String, T.untyped]])
    end
    def review_comments(owner_repo, pull_number, review_id)
      api("repos/#{owner_repo}/pulls/#{pull_number}/reviews/#{review_id}/comments?per_page=100") || []
    end

    # Thread resolution state only exists in GraphQL, not REST.
    UNRESOLVED_THREADS_QUERY = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          pullRequest(number: $number) {
            reviewThreads(first: 100) {
              nodes {
                isResolved
                path
                comments(first: 50) {
                  nodes { databaseId body diffHunk url author { login __typename } }
                }
              }
            }
          }
        }
      }
    GRAPHQL

    # The PR's unresolved review threads — /build's feedback sweep.
    #
    # @return [Array<ReviewThread>]
    sig { params(owner_repo: String, number: Integer).returns(T::Array[ReviewThread]) }
    def unresolved_review_threads(owner_repo, number)
      owner, name = owner_repo.split("/", 2)
      data = graphql(UNRESOLVED_THREADS_QUERY, owner: owner, name: name, number: number)
      threads = data.dig("repository", "pullRequest", "reviewThreads", "nodes") || []
      threads.reject { |thread| thread["isResolved"] }.map { |thread| to_review_thread(thread) }
    end

    # The native sub-issue relationship, from the child side (only GraphQL
    # exposes it).
    PARENT_ISSUE_QUERY = <<~GRAPHQL
      query($owner: String!, $name: String!, $number: Int!) {
        repository(owner: $owner, name: $name) {
          issue(number: $number) {
            parent { number title body url state author { login } repository { nameWithOwner } }
          }
        }
      }
    GRAPHQL

    # The plan a sub-issue belongs to — how /build reconstructs a subtask's
    # scope (sub-issues carry thin bodies; the parent plan is the spec).
    # Works for adopted issues too, since adoption creates the same native
    # relationship.
    #
    # @return [Issue, nil] nil when the issue has no parent
    sig { params(owner_repo: String, number: Integer).returns(T.nilable(Issue)) }
    def parent_issue(owner_repo, number)
      owner, name = owner_repo.split("/", 2)
      data = graphql(PARENT_ISSUE_QUERY, owner: owner, name: name, number: number)
      parent = data.dig("repository", "issue", "parent")
      return nil unless parent

      Issue.new(
        number: parent.fetch("number"),
        title: parent.fetch("title"),
        body: parent["body"] || "",
        html_url: parent.fetch("url"),
        state: parent.fetch("state").downcase,
        # dig: ghost/deleted users surface as a null author object.
        author: parent.dig("author", "login").to_s,
        repo: parent.fetch("repository").fetch("nameWithOwner"),
      )
    end

    # Acknowledge a command with a reaction (👀 while running) — never a
    # status comment.
    #
    # @return [void]
    sig do
      params(owner_repo: String, comment_id: Integer, reaction: String, review_comment: T::Boolean).void
    end
    def react_to_comment(owner_repo, comment_id, reaction, review_comment: false)
      namespace = review_comment ? "pulls" : "issues"
      api(
        "repos/#{owner_repo}/#{namespace}/comments/#{comment_id}/reactions",
        method: "POST", payload: { content: reaction },
      )
    end

    # @return [Array<Issue>] the issue's native sub-issues
    sig { params(owner_repo: String, number: Integer).returns(T::Array[Issue]) }
    def sub_issues(owner_repo, number)
      api_list("repos/#{owner_repo}/issues/#{number}/sub_issues").map { |data| to_issue(data) }
    end

    # The issues this one is blocked by — GitHub's native dependency edge,
    # what /split --apply writes for a `depends_on` and /build --split
    # orders waves from.
    #
    # @return [Array<Issue>] the blocking issues
    sig { params(owner_repo: String, number: Integer).returns(T::Array[Issue]) }
    def blocked_by(owner_repo, number)
      api_list("repos/#{owner_repo}/issues/#{number}/dependencies/blocked_by").map { |data| to_issue(data) }
    end

    # Record that `owner_repo#number` is blocked by `blocking_repo#blocking_number`.
    # The endpoint takes the blocking issue's REST id, read here so callers
    # speak in references.
    #
    # @return [void]
    sig { params(owner_repo: String, number: Integer, blocking_repo: String, blocking_number: Integer).void }
    def add_blocked_by(owner_repo, number, blocking_repo:, blocking_number:)
      blocking_id = api("repos/#{blocking_repo}/issues/#{blocking_number}").fetch("id")
      api(
        "repos/#{owner_repo}/issues/#{number}/dependencies/blocked_by",
        method: "POST", payload: { issue_id: blocking_id },
      )
    end

    # Add assignees to an issue (additive; existing assignees stay).
    #
    # @return [void]
    sig { params(owner_repo: String, number: Integer, assignees: T::Array[String]).void }
    def assign_issue(owner_repo, number, assignees:)
      api("repos/#{owner_repo}/issues/#{number}/assignees", method: "POST", payload: { assignees: assignees })
    end

    # Attach an existing issue as a sub-issue of the parent (native sub-issue
    # API; the sub-issue may live in another repo of the same owner).
    #
    # @return [void]
    sig { params(owner_repo: String, parent_number: Integer, sub_issue_id: Integer).void }
    def add_sub_issue(owner_repo, parent_number, sub_issue_id)
      api(
        "repos/#{owner_repo}/issues/#{parent_number}/sub_issues",
        method: "POST", payload: { sub_issue_id: sub_issue_id },
      )
    end

    # @param draft [Boolean] open in GitHub's draft state (unused by the
    #   learning pipeline — proposals open as ordinary PRs so review requests
    #   are not muted; held in reserve as a noise throttle)
    # @return [PullRequest] the created PR
    sig do
      params(owner_repo: String, title: String, body: String, head: String, base: String, draft: T::Boolean)
        .returns(PullRequest)
    end
    def create_pull_request(owner_repo, title:, body:, head:, base:, draft: false)
      to_pull_request(api(
        "repos/#{owner_repo}/pulls",
        method: "POST", payload: { title: title, body: body, head: head, base: base, draft: draft },
      ))
    end

    # The open PR whose head is this branch, or nil — how /learn finds a
    # source surface's existing draft to refine instead of duplicating (the
    # branch convention ai/learn-<source> is the discovery key). The head
    # filter is `owner:branch`; owner is the repo's owner.
    #
    # @return [PullRequest, nil] nil when no PR is open on the branch
    sig { params(owner_repo: String, branch: String).returns(T.nilable(PullRequest)) }
    def open_pull_request_for_head(owner_repo, branch)
      owner = owner_repo.split("/", 2).first
      list = api("repos/#{owner_repo}/pulls?state=open&head=#{owner}:#{branch}") || []
      first = list.first
      return nil if first.nil?

      to_pull_request(first)
    end

    # Close a PR without merging — how a later pass retires a dissolved
    # learning proposal PR.
    #
    # @return [void]
    sig { params(owner_repo: String, number: Integer).void }
    def close_pull_request(owner_repo, number)
      api("repos/#{owner_repo}/pulls/#{number}", method: "PATCH", payload: { state: "closed" })
    end

    # Assign users to an issue or PR (PRs share the issues namespace).
    #
    # @return [void]
    sig { params(owner_repo: String, number: Integer, logins: T::Array[String]).void }
    def add_assignees(owner_repo, number, logins)
      api(
        "repos/#{owner_repo}/issues/#{number}/assignees",
        method: "POST", payload: { assignees: logins },
      )
    end

    # @return [String] the repo's default branch
    sig { params(owner_repo: String).returns(String) }
    def default_branch(owner_repo)
      api("repos/#{owner_repo}").fetch("default_branch")
    end

    # @param owner_repo [String]
    # @return [Repository]
    # @raise [NotFound] when the repo does not exist or is out of reach
    sig { params(owner_repo: String).returns(Repository) }
    def repository(owner_repo)
      data = api("repos/#{owner_repo}")
      Repository.new(
        id: data.fetch("id"), full_name: data.fetch("full_name"), visibility: data.fetch("visibility"),
        owner_kind: Owner::Kind.deserialize(data.fetch("owner").fetch("type")),
      )
    end

    # Finish GitHub's App-manifest flow: the temporary code the browser
    # was redirected with, exchanged once (within an hour) for the App it
    # created. The one call that ever returns the App's private key.
    #
    # @param code [String] the `code` query parameter of the redirect
    # @return [App]
    sig { params(code: String).returns(App) }
    def convert_app_manifest(code)
      data = api("app-manifests/#{code}/conversions", method: "POST")
      App.new(
        id: data.fetch("id"), slug: data.fetch("slug"), client_id: data.fetch("client_id"), private_key: data.fetch("pem"),
      )
    end

    # Whether a repository Actions secret exists (its value is never
    # readable — the API answers name and timestamps only).
    #
    # @param owner_repo [String]
    # @param name [String]
    # @return [Boolean]
    sig { params(owner_repo: String, name: String).returns(T::Boolean) }
    def repo_secret?(owner_repo, name)
      api("repos/#{owner_repo}/actions/secrets/#{name}")
      true
    rescue NotFound
      false
    end

    # Set a repository Actions secret. `gh secret set` does the libsodium
    # sealing the REST write needs; the value goes in on stdin, never argv.
    #
    # @param owner_repo [String]
    # @param name [String]
    # @param value [String]
    # @return [void]
    # @raise [Error] when gh refuses (no `repo` scope on this login, say)
    sig { params(owner_repo: String, name: String, value: String).void }
    def set_repo_secret(owner_repo, name, value)
      _out, err, ok = @executor.capture("gh", "secret", "set", name, "--repo", owner_repo, stdin: value)
      raise Error, "gh secret set #{name} --repo #{owner_repo} failed: #{err.strip}" unless ok
    end

    # An organization Actions secret's metadata (never its value — the API
    # has no read for that). Org-owner auth.
    #
    # @param org [String]
    # @param name [String] the secret's name
    # @return [OrgSecret]
    # @raise [NotFound] when the org has no secret by that name (or the
    #   owner is not an organization)
    sig { params(org: String, name: String).returns(OrgSecret) }
    def org_secret(org, name)
      data = api("orgs/#{org}/actions/secrets/#{name}")
      OrgSecret.new(
        name: data.fetch("name"),
        visibility: OrgSecret::Visibility.deserialize(data.fetch("visibility")),
      )
    end

    # The repositories a `selected`-visibility org secret is shared with.
    #
    # @param org [String]
    # @param name [String] the secret's name
    # @return [Array<String>] "owner/repo" names
    sig { params(org: String, name: String).returns(T::Array[String]) }
    def org_secret_repositories(org, name)
      api_keyed_list("orgs/#{org}/actions/secrets/#{name}/repositories", "repositories")
        .map { |repo| repo.fetch("full_name") }
    end

    # Share a `selected`-visibility org secret with one more repository.
    # Idempotent on GitHub's side: re-adding a selected repo is a 204.
    #
    # @param org [String]
    # @param name [String] the secret's name
    # @param repository_id [Integer] the repo's numeric id
    # @return [void]
    sig { params(org: String, name: String, repository_id: Integer).void }
    def add_org_secret_repository(org, name, repository_id)
      api("orgs/#{org}/actions/secrets/#{name}/repositories/#{repository_id}", method: "PUT")
    end

    # The GitHub Apps installed in an organization, as its owner sees them.
    # The App's own `repos/<r>/installation` lookup needs the App's JWT;
    # this is the read a human's org-admin token has.
    #
    # @param org [String]
    # @return [Array<AppInstallation>]
    # @raise [NotFound] when the owner is not an organization this token
    #   administers
    sig { params(org: String).returns(T::Array[AppInstallation]) }
    def org_app_installations(org)
      api_keyed_list("orgs/#{org}/installations", "installations").map do |data|
        AppInstallation.new(
          id: data.fetch("id"),
          app_slug: data.fetch("app_slug"),
          repository_selection: AppInstallation::RepositorySelection.deserialize(data.fetch("repository_selection")),
        )
      end
    end

    # The repositories one installation grants access to, among those the
    # authenticated user can see — for an org owner, the installation's
    # whole selected list.
    #
    # @param installation_id [Integer]
    # @return [Array<String>] "owner/repo" names
    sig { params(installation_id: Integer).returns(T::Array[String]) }
    def installation_repositories(installation_id)
      api_keyed_list("user/installations/#{installation_id}/repositories", "repositories")
        .map { |repo| repo.fetch("full_name") }
    end

    # @return [PullRequest]
    sig { params(owner_repo: String, number: Integer).returns(PullRequest) }
    def pull_request(owner_repo, number)
      to_pull_request(api("repos/#{owner_repo}/pulls/#{number}"))
    end

    # @return [Integer] the user's id (the stable half of the noreply
    #   credit address)
    sig { params(login: String).returns(Integer) }
    def user_id(login)
      api("users/#{login}").fetch("id")
    end

    # @return [String] the user's effective permission on the repo:
    #   "admin", "write", "read", or "none"
    sig { params(owner_repo: String, login: String).returns(String) }
    def collaborator_permission(owner_repo, login)
      api("repos/#{owner_repo}/collaborators/#{login}/permission").fetch("permission")
    end

    # The owner's repositories — /split's routing menu. One page of 100
    # covers the org; personal accounts (ai-flow on JPDuchesne/**) use the
    # users endpoint instead. Memoized: the menu is read several times per
    # run.
    #
    # @return [Array<String>] "owner/repo" names
    sig { params(owner: String).returns(T::Array[String]) }
    def owner_repos(owner)
      @owner_repos[owner] ||= begin
        list = begin
          api("orgs/#{owner}/repos?per_page=100")
        rescue Error
          api("users/#{owner}/repos?per_page=100")
        end
        (list || []).map { |repo| repo.fetch("full_name") }
      end
    end

    # Repos this token's App installation can act on — exactly the repos
    # /split may create sub-issues in. Empty under a plain token (local
    # runs), which makes every cross-repo route fall back to the parent's
    # repo: conservative, never over-permissive.
    #
    # @return [Array<String>] "owner/repo" names
    sig { returns(T::Array[String]) }
    def app_installed_repos
      @app_installed_repos ||= (api("installation/repositories?per_page=100") || {})
                               .fetch("repositories", [])
                               .map { |repo| repo.fetch("full_name") }
    rescue Error
      @app_installed_repos = []
    end

    # Open issues (never PRs — the shared REST namespace mixes them in) —
    # /split's discovery pool for existing-issue matching.
    #
    # @return [Array<Issue>]
    sig { params(owner_repo: String, limit: Integer).returns(T::Array[Issue]) }
    def open_issues(owner_repo, limit: 50)
      list = api("repos/#{owner_repo}/issues?state=open&per_page=#{limit}") || []
      list.reject { |data| data.key?("pull_request") }.map { |data| to_issue(data) }
    end

    private

    # The one place a failed `gh api` becomes a typed error, so a 404 is
    # distinguishable from every other failure at every call site.
    #
    # @param path [String] the REST path that failed
    # @param err [String] gh's stderr
    # @return [void]
    # @raise [NotFound] on a 404
    # @raise [Error] on any other failure
    sig { params(path: String, err: String).void }
    def raise_api_error(path, err)
      message = "gh api #{path} failed: #{err.strip}"
      raise NotFound, message if err.include?(NOT_FOUND_STATUS)
      raise Forbidden, message if err.include?(FORBIDDEN_STATUS)

      raise Error, message
    end

    # @param thread [Hash] a GraphQL reviewThreads node
    # @return [ReviewThread]
    sig { params(thread: T::Hash[String, T.untyped]).returns(ReviewThread) }
    def to_review_thread(thread)
      comments = thread.dig("comments", "nodes") || []
      ReviewThread.new(
        path: thread.fetch("path"),
        diff_hunk: comments.first&.dig("diffHunk").to_s,
        first_comment_id: comments.first&.dig("databaseId"),
        comments: comments.map do |comment|
          ReviewThread::Comment.new(
            author: rest_login(comment["author"]),
            body: comment.fetch("body"),
            url: comment.fetch("url"),
          )
        end,
      )
    end

    # GraphQL reports an App's login bare ("d3mlabs-ai-flow") where REST
    # says "d3mlabs-ai-flow[bot]"; every consumer compares authors against
    # CommitIdentity.bot_login, which is the REST form, so the boundary
    # renders one form.
    #
    # @param author [Hash, nil] a GraphQL actor with login and __typename —
    #   nil for ghost/deleted users
    # @return [String] the REST-form login, "" for a missing actor
    sig { params(author: T.nilable(T::Hash[String, T.untyped])).returns(String) }
    def rest_login(author)
      return "" unless author

      login = author["login"].to_s
      author["__typename"] == "Bot" ? "#{login}[bot]" : login
    end

    # @param data [Hash] a REST pull-request object
    # @return [PullRequest]
    sig { params(data: T::Hash[String, T.untyped]).returns(PullRequest) }
    def to_pull_request(data)
      PullRequest.new(
        number: data.fetch("number"),
        html_url: data.fetch("html_url"),
        # The base side names the repo the PR lives in — the head side may
        # be a fork.
        repo: data.fetch("base").fetch("repo").fetch("full_name"),
        head_ref: data.fetch("head").fetch("ref"),
        base_ref: data.fetch("base").fetch("ref"),
        merged_at: data["merged_at"],
      )
    end

    # @param data [Hash] a REST issue-comment object
    # @return [Comment]
    sig { params(data: T::Hash[String, T.untyped]).returns(Comment) }
    def to_comment(data)
      Comment.new(
        id: data.fetch("id"),
        # dig: ghost/deleted users surface as a null user object.
        author: data.dig("user", "login").to_s,
        body: data.fetch("body").to_s,
        html_url: data.fetch("html_url"),
        created_at: Time.parse(data.fetch("created_at")),
      )
    end

    # @param data [Hash] a REST issue object
    # @return [Issue]
    sig { params(data: T::Hash[String, T.untyped]).returns(Issue) }
    def to_issue(data)
      Issue.new(
        number: data.fetch("number"),
        title: data.fetch("title"),
        body: data["body"] || "",
        html_url: data.fetch("html_url"),
        state: data.fetch("state"),
        # dig: ghost/deleted users surface as a null user object.
        author: data.dig("user", "login").to_s,
        assignees: (data["assignees"] || []).map { |user| user.fetch("login").to_s },
        repo: data.fetch("repository_url").split("/repos/").fetch(-1),
      )
    end
  end
end
