# typed: true
# frozen_string_literal: true

# In-memory stand-ins for the network/process boundaries, so command flows are
# exercised end to end with real parsing/diffing and only gh/agent faked.

# Cans one capture result for the `dev learnings invariants` shell-out
# OrgInvariants makes (the dev CLI is a subprocess boundary, same standing as
# gh/git); records every argv it was asked for.
class FakeInvariantsExecutor < AiFlow::Executor
  attr_reader :argvs

  # @param on_capture [Proc, nil] called with the argv on every capture —
  #   for tests placing the read on another executor's timeline
  def initialize(stdout: "", stderr: "", ok: true, &on_capture)
    @result = [stdout, stderr, ok]
    @argvs = []
    @on_capture = on_capture
  end

  def capture(*argv, stdin: nil, chdir: nil, env: {})
    @argvs << argv
    @on_capture&.call(argv)
    @result
  end
end

# Records every GitHub call; issues are seeded and mutated in memory.
# Subclasses the real class so sorbet-runtime's sig checks accept it at the
# injection seams; every method the tests reach is overridden here.
class FakeGitHub < AiFlow::GitHub
  attr_reader :calls, :comments, :comment_edits, :comment_edit_history

  def initialize
    @issues = {}
    @sub_issues = {}
    @calls = []
    @comments = []
    @comment_edits = {}
    @comment_edit_history = []
    @next_number = 100
    # Declared non-nil in the real class's initializer (never called here),
    # so the fake owns the same invariant.
    @owner_repos = {}
  end

  def seed_issue(owner_repo, number, title:, body:, state: "open", author: "jpduchesne", assignees: [])
    @issues[[owner_repo, number]] = AiFlow::GitHub::Issue.new(
      number: number, title: title, body: body, author: author, assignees: assignees,
      html_url: "https://github.com/#{owner_repo}/issues/#{number}", state: state, repo: owner_repo,
    )
  end

  def seed_sub_issues(owner_repo, number, subs)
    @sub_issues[[owner_repo, number]] = subs
  end

  # Native dependency edges: `blockers` are Issues (seeded or not) that
  # block `owner_repo#number`.
  def seed_blocked_by(owner_repo, number, blockers)
    blocked_by_edges[[owner_repo, number]] = blockers
  end

  def blocked_by(owner_repo, number)
    @calls << [:blocked_by, owner_repo, number]
    blocked_by_edges.fetch([owner_repo, number], []).map(&:dup)
  end

  # The blocking issue must exist in the fake (seeded, created through it,
  # or listed as someone's sub-issue) — the real endpoint resolves it by
  # id the same way.
  def add_blocked_by(owner_repo, number, blocking_repo:, blocking_number:)
    @calls << [:add_blocked_by, owner_repo, number, "#{blocking_repo}##{blocking_number}"]
    blocking = @issues[[blocking_repo, blocking_number]] ||
      @sub_issues.values.flatten.find { |sub| sub.repo == blocking_repo && sub.number == blocking_number }
    raise AiFlow::GitHub::Error, "gh api repos/#{blocking_repo}/issues/#{blocking_number} failed: HTTP 404" unless blocking
    if (@unlinkable_blockers || []).include?("#{blocking_repo}##{blocking_number}")
      raise AiFlow::GitHub::Error, "gh api repos/#{owner_repo}/issues/#{number}/dependencies/blocked_by failed: HTTP 422"
    end

    (blocked_by_edges[[owner_repo, number]] ||= []) << blocking
  end

  # Blockers GitHub refuses to link (another owner's issue, one the App
  # cannot read); tests opt specific refs into that.
  def refuse_blocked_by(ref)
    @unlinkable_blockers ||= []
    @unlinkable_blockers << ref
  end

  # @return [Hash{Array(String, Integer) => Array<AiFlow::GitHub::Issue>}]
  def blocked_by_edges
    @blocked_by_edges ||= {}
  end

  # Logins the repo refuses to assign (an App bot, a user without access);
  # the real API answers 422 for those.
  def refuse_assignee(login)
    @unassignable ||= []
    @unassignable << login
  end

  def assign_issue(owner_repo, number, assignees:)
    @calls << [:assign_issue, owner_repo, number, assignees]
    refused = assignees & (@unassignable || [])
    unless refused.empty?
      raise AiFlow::GitHub::Error,
        "gh api repos/#{owner_repo}/issues/#{number}/assignees failed: Validation Failed (HTTP 422)"
    end

    issue = @issues.fetch([owner_repo, number])
    issue.assignees = (issue.assignees + assignees).uniq
    # Sub-issue listings carry their own objects; keep them in step.
    @sub_issues.each_value do |subs|
      subs.each { |sub| sub.assignees = issue.assignees if sub.repo == owner_repo && sub.number == number }
    end
  end

  def issue(owner_repo, number)
    @issues.fetch([owner_repo, number]).dup
  end

  def update_issue_body(owner_repo, number, body:)
    @calls << [:update_issue_body, owner_repo, number]
    issue = @issues.fetch([owner_repo, number])
    issue.body = body
    issue.dup
  end

  def create_issue(owner_repo, title:, body:)
    number = (@next_number += 1)
    @calls << [:create_issue, owner_repo, title]
    seed_issue(owner_repo, number, title: title, body: body)
  end

  def close_issue(owner_repo, number, comment: nil)
    @calls << [:close_issue, owner_repo, number, comment]
    @issues.fetch([owner_repo, number]).state = "closed"
  end

  # Posted comments get ids from 1001 up and are readable back through
  # issue_comment — the --split orchestrator's child commands (ai-flow#115).
  def post_issue_comment(owner_repo, number, body)
    @calls << [:post_issue_comment, owner_repo, number]
    @comments << body
    id = 1000 + posted_comments.size + 1
    posted_comments[id] = [owner_repo, number, body]
    AiFlow::GitHub::Comment.new(
      id: id, author: "ai-flow", body: body,
      html_url: "https://github.com/#{owner_repo}/issues/#{number}#issuecomment-#{id}",
      created_at: Time.now,
    )
  end

  # The third element of every recorded call of one kind (the issue number
  # of a post, the comment id of a read), in call order. Lives here, not in
  # a test file: RSpock rewrites every block in a transformed file,
  # destructuring block parameters, so an inline `|call|` over `calls`
  # never sees the arrays.
  def third_args(kind)
    @calls.select { |call| call.is_a?(Array) && call.first == kind }.map { |call| call[2] }
  end

  # @return [Hash{Integer => Array(String, Integer, String)}] id => repo,
  #   issue number, body as posted
  def posted_comments
    @posted_comments ||= {}
  end

  # Plays the children: the block gets (repo, number, posted body, how
  # many times this comment has been read) and returns the Trailer the
  # child's panel carries by now, or nil while it is still running.
  def script_children(&block)
    @child_script = block
  end

  def issue_comment(owner_repo, comment_id)
    @calls << [:issue_comment, owner_repo, comment_id]
    repo, number, body = posted_comments.fetch(comment_id)
    @comment_reads ||= Hash.new(0)
    reads = (@comment_reads[comment_id] += 1)
    trailer = @child_script&.call(repo, number, body, reads)
    # Once read, the child's dispatcher has written in place: the ⏳
    # running line (announce) while it runs, the ✅ panel with the run
    # footer once it reports.
    footer = "⚙️ [workflow run](#{child_run_url(repo, number)})"
    panel = trailer ? "> ✅ **/build**\n>\n> #{trailer}\n>\n> #{footer}" : "> #{AiFlow::ResultWriter.running_line(child_run_url(repo, number))}"
    AiFlow::GitHub::Comment.new(
      id: comment_id, author: "ai-flow", body: "#{body}\n\n#{panel}",
      html_url: "https://github.com/#{repo}/issues/#{number}#issuecomment-#{comment_id}",
      created_at: Time.now,
    )
  end

  # The Actions run a child's dispatcher reports in its panel footer.
  def child_run_url(repo, number)
    "https://github.com/#{repo}/actions/runs/#{9000 + number}"
  end

  def seed_issue_comment(owner_repo, number, id:, body:, login: "jpduchesne")
    @issue_comments ||= {}
    (@issue_comments[[owner_repo, number]] ||= []) << AiFlow::GitHub::Comment.new(
      id: id, author: login, body: body,
      html_url: "https://github.com/#{owner_repo}/issues/#{number}#issuecomment-#{id}",
      created_at: Time.now,
    )
  end

  def issue_comments(owner_repo, number)
    @calls << [:issue_comments, owner_repo, number]
    (@issue_comments || {})[[owner_repo, number]] || []
  end

  def update_issue_comment(owner_repo, comment_id, body:)
    @calls << [:update_issue_comment, owner_repo, comment_id]
    @comment_edits[comment_id] = body
    @comment_edit_history << body
  end

  def update_review_comment(owner_repo, comment_id, body:)
    @calls << [:update_review_comment, owner_repo, comment_id]
    @comment_edits[comment_id] = body
    @comment_edit_history << body
  end

  def reply_to_review_comment(owner_repo, pull_number, comment_id, body)
    @calls << [:reply_to_review_comment, owner_repo, pull_number, comment_id]
    @comments << body
  end

  def seed_owner_repos(owner, names)
    @owner_repos[owner] = names
  end

  def owner_repos(owner)
    @calls << [:owner_repos, owner]
    @owner_repos[owner] || []
  end

  def seed_app_installed_repos(names)
    @app_installed = names
  end

  def app_installed_repos
    @app_installed || []
  end

  def open_issues(owner_repo, limit: 50)
    @calls << [:open_issues, owner_repo]
    @issues.values.select { |issue| issue.repo == owner_repo && issue.open? }.first(limit)
  end

  def seed_permission(login, permission)
    @permissions ||= {}
    @permissions[login] = permission
  end

  def collaborator_permission(owner_repo, login)
    @calls << [:collaborator_permission, owner_repo, login]
    (@permissions || {})[login] || "none"
  end

  def seed_review_comments(owner_repo, number, review_id, comments)
    @review_comments ||= {}
    @review_comments[[owner_repo, number, review_id]] = comments
  end

  def review_comments(owner_repo, number, review_id)
    @calls << [:review_comments, owner_repo, number, review_id]
    (@review_comments || {})[[owner_repo, number, review_id]] || []
  end

  def seed_review_threads(owner_repo, number, threads)
    @review_threads ||= {}
    @review_threads[[owner_repo, number]] = threads
  end

  # What `repos/<repo>/pulls/<n>` answers about the PR's mergeability,
  # base and body — the iterate path reads them before touching the head
  # branch (the body for the /build marker's recorded fork point).
  def seed_pull_request_state(owner_repo, number, mergeable: nil, base_ref: "main", head_ref: "feature-branch", body: "")
    @pull_states ||= {}
    @pull_states[[owner_repo, number]] = {
      "mergeable" => mergeable, "base" => { "ref" => base_ref }, "head" => { "ref" => head_ref }, "body" => body,
    }
  end

  def unresolved_review_threads(owner_repo, number)
    @calls << [:unresolved_review_threads, owner_repo, number]
    (@review_threads || {})[[owner_repo, number]] || []
  end

  def react_to_comment(owner_repo, comment_id, reaction, review_comment: false)
    @calls << [:react_to_comment, comment_id, reaction]
  end

  def sub_issues(owner_repo, number)
    (@sub_issues[[owner_repo, number]] || []).map(&:dup)
  end

  def seed_parent(owner_repo, number, parent)
    @parents ||= {}
    @parents[[owner_repo, number]] = parent
  end

  # The child's parent is unreadable when the App is not installed on the
  # child's repo; tests opt specific issues into that.
  def fail_parent_issue_for(owner_repo, number)
    @unreadable_parents ||= []
    @unreadable_parents << [owner_repo, number]
  end

  def parent_issue(owner_repo, number)
    @calls << [:parent_issue, owner_repo, number]
    if (@unreadable_parents || []).include?([owner_repo, number])
      raise AiFlow::GitHub::Error, "Resource not accessible by integration"
    end

    (@parents || {})[[owner_repo, number]]&.dup
  end

  # Adoption of an issue already owned by another parent fails on the real
  # API (one parent per issue); tests opt specific rest ids into that.
  def fail_add_sub_issue_for(sub_issue_id)
    @unadoptable ||= []
    @unadoptable << sub_issue_id
  end

  def add_sub_issue(owner_repo, parent_number, sub_issue_id)
    if (@unadoptable || []).include?(sub_issue_id)
      raise AiFlow::GitHub::Error, "issue already has a parent"
    end

    @calls << [:add_sub_issue, owner_repo, parent_number, sub_issue_id]
  end

  def create_pull_request(owner_repo, title:, body:, head:, base:, draft: false)
    @calls << [:create_pull_request, owner_repo, head, base]
    @pull_request_bodies ||= []
    @pull_request_bodies << body
    @pull_request_titles ||= []
    @pull_request_titles << title
    @pull_request_drafts ||= []
    @pull_request_drafts << draft
    AiFlow::GitHub::PullRequest.new(
      number: 900, html_url: "https://github.com/#{owner_repo}/pull/900",
      repo: owner_repo, head_ref: head, base_ref: base,
    )
  end

  def pull_request_bodies
    @pull_request_bodies || []
  end

  def pull_request_titles
    @pull_request_titles || []
  end

  def pull_request_drafts
    @pull_request_drafts || []
  end

  def seed_open_pull_request_for_head(branch, pr)
    @open_prs_by_head ||= {}
    @open_prs_by_head[branch] = pr
  end

  def open_pull_request_for_head(owner_repo, branch)
    @calls << [:open_pull_request_for_head, owner_repo, branch]
    (@open_prs_by_head || {})[branch]
  end

  def seed_pull_request(owner_repo, number, head_ref:, base_ref: "main", merged_at: nil)
    @pull_requests ||= {}
    @pull_requests[[owner_repo, number]] = AiFlow::GitHub::PullRequest.new(
      number: number, html_url: "https://github.com/#{owner_repo}/pull/#{number}", repo: owner_repo,
      head_ref: head_ref, base_ref: base_ref, merged_at: merged_at,
    )
  end

  # What a human merging the PR mid-run looks like to the next read: merged,
  # its head branch gone (GitHub deletes it on merge by default).
  def merge_pull_request!(owner_repo, number)
    pr = pull_request(owner_repo, number)
    seed_pull_request(owner_repo, number, head_ref: pr.head_ref, base_ref: pr.base_ref, merged_at: "2026-11-18T18:35:55Z")
  end

  # Unseeded PRs synthesize (head `ai/<n>-branch`): the orchestrator fetches
  # its children's PRs by url, and the children here are scripted.
  def pull_request(owner_repo, number)
    @calls << [:pull_request, owner_repo, number]
    (@pull_requests || {}).fetch([owner_repo, number]) do
      AiFlow::GitHub::PullRequest.new(
        number: number, html_url: "https://github.com/#{owner_repo}/pull/#{number}", repo: owner_repo,
        head_ref: "ai/#{number}-branch", base_ref: "main",
      )
    end
  end

  def seed_user(login, id)
    @users ||= {}
    @users[login] = id
  end

  def user_id(login)
    @calls << [:user_id, login]
    (@users || {}).fetch(login) { raise AiFlow::GitHub::Error, "no such user #{login}" }
  end

  def close_pull_request(owner_repo, number)
    @calls << [:close_pull_request, owner_repo, number]
  end

  def add_assignees(owner_repo, number, logins)
    @calls << [:add_assignees, owner_repo, number, logins]
  end

  def default_branch(owner_repo)
    "main"
  end

  # The org-side adoption reads (ai-flow#160): repositories, org secrets
  # and App installations are seeded; unseeded ones answer NotFound the
  # way gh does.
  def seed_repository(owner_repo, id:, visibility: "private", owner_kind: "Organization")
    @repositories ||= {}
    @repositories[owner_repo] = AiFlow::GitHub::Repository.new(
      id: id, full_name: owner_repo, visibility: visibility, owner_kind: AiFlow::GitHub::Owner::Kind.deserialize(owner_kind),
    )
  end

  def repository(owner_repo)
    @calls << [:repository, owner_repo]
    (@repositories || {}).fetch(owner_repo) { raise AiFlow::GitHub::NotFound, "gh api repos/#{owner_repo} failed: HTTP 404" }
  end

  def seed_org_secret(org, name, visibility:, repositories: [])
    @org_secrets ||= {}
    @org_secrets[[org, name]] = AiFlow::GitHub::OrgSecret.new(
      name: name, visibility: AiFlow::GitHub::OrgSecret::Visibility.deserialize(visibility),
    )
    @org_secret_repositories ||= {}
    @org_secret_repositories[[org, name]] = repositories.dup
  end

  def org_secret(org, name)
    @calls << [:org_secret, org, name]
    (@org_secrets || {}).fetch([org, name]) do
      raise AiFlow::GitHub::NotFound, "gh api orgs/#{org}/actions/secrets/#{name} failed: HTTP 404"
    end
  end

  def org_secret_repositories(org, name)
    @calls << [:org_secret_repositories, org, name]
    (@org_secret_repositories || {}).fetch([org, name])
  end

  def add_org_secret_repository(org, name, repository_id)
    @calls << [:add_org_secret_repository, org, name, repository_id]
    repo = (@repositories || {}).values.find { |candidate| candidate.id == repository_id }
    (@org_secret_repositories || {}).fetch([org, name]) << repo.full_name if repo
  end

  def seed_app_installation(org, id:, app_slug:, repository_selection:, repositories: [])
    @app_installations ||= Hash.new { |hash, key| hash[key] = [] }
    @app_installations[org] << AiFlow::GitHub::AppInstallation.new(
      id: id, app_slug: app_slug,
      repository_selection: AiFlow::GitHub::AppInstallation::RepositorySelection.deserialize(repository_selection),
    )
    @installation_repositories ||= {}
    @installation_repositories[id] = repositories
  end

  # An org the fake knows about answers an empty list; an unknown owner
  # answers NotFound, as the endpoint does for a user account.
  def seed_org(org)
    @app_installations ||= Hash.new { |hash, key| hash[key] = [] }
    @app_installations[org]
  end

  def org_app_installations(org)
    @calls << [:org_app_installations, org]
    installations = @app_installations || {}
    raise AiFlow::GitHub::NotFound, "gh api orgs/#{org}/installations failed: HTTP 404" unless installations.key?(org)

    installations.fetch(org)
  end

  # An installation seeded with `repositories: nil` is one whose list this
  # login may not read, as `user/installations/{id}/repositories` answers
  # gh's OAuth token (ai-flow#190).
  def installation_repositories(installation_id)
    @calls << [:installation_repositories, installation_id]
    repositories = (@installation_repositories || {}).fetch(installation_id)
    return repositories if repositories

    raise AiFlow::GitHub::Forbidden,
      "gh api user/installations/#{installation_id}/repositories failed: gh: You must authenticate with an access token " \
        "authorized to a GitHub App, a personal access token, or basic auth in order to list repositories for an installation. (HTTP 403)"
  end

  # The personal-account adoption writes (plans#89): the App a manifest
  # code converts to, and repository secrets by name (values kept, so a
  # test can see they went in; never read back, as GitHub never does).
  def seed_app_conversion(code, app)
    @app_conversions ||= {}
    @app_conversions[code] = app
  end

  def convert_app_manifest(code)
    @calls << [:convert_app_manifest, code]
    (@app_conversions || {}).fetch(code) { raise AiFlow::GitHub::NotFound, "gh api app-manifests/#{code}/conversions failed: HTTP 404" }
  end

  def seed_repo_secret(owner_repo, name)
    @repo_secrets ||= {}
    @repo_secrets[[owner_repo, name]] = :seeded
  end

  def repo_secret?(owner_repo, name)
    @calls << [:repo_secret?, owner_repo, name]
    (@repo_secrets || {}).key?([owner_repo, name])
  end

  def set_repo_secret(owner_repo, name, value)
    @calls << [:set_repo_secret, owner_repo, name]
    @repo_secrets ||= {}
    @repo_secrets[[owner_repo, name]] = value
  end

  # @return [String, Symbol, nil] what a repo secret was set to (:seeded when only seeded)
  def repo_secret_value(owner_repo, name)
    (@repo_secrets || {})[[owner_repo, name]]
  end

  def api(path, method: nil, payload: nil)
    @calls << [:api, path, method]
    # Payloads ride a separate log: @calls keeps its triple shape, which
    # existing assertions match exactly.
    if payload
      @api_payloads ||= []
      @api_payloads << [path, method, payload]
    end
    # Rest-id lookups on specific issues resolve per issue (adoption needs
    # distinct ids and a real miss for unseeded refs); everything else keeps
    # the generic bot-identity shape.
    if method.nil? && (match = path.match(%r{\Arepos/([^/]+/[^/]+)/issues/(\d+)\z}))
      repo, number = match[1], Integer(match[2])
      raise AiFlow::GitHub::Error, "gh api #{path} failed: HTTP 404" unless @issues.key?([repo, number])

      { "id" => 400_000 + number }
    elsif method.nil? && (match = path.match(%r{\Arepos/([^/]+/[^/]+)/pulls/(\d+)\z})) &&
          (state = (@pull_states || {})[[match[1], Integer(match[2])]])
      { "id" => 424_242, "head" => { "ref" => "feature-branch" } }.merge(state)
    else
      { "id" => 424_242, "head" => { "ref" => "feature-branch" } }
    end
  end

  def api_payloads
    @api_payloads || []
  end

  def graphql(query, variables = {})
    @calls << [:graphql, variables]
    if query.include?("createIssue")
      # The repository node id round-trips through the fake ("REPO:<repo>"),
      # so created issues land in the repo the mutation targeted.
      repo = variables[:repositoryId].to_s.sub("REPO:", "")
      repo = "d3mlabs/demo" if repo.empty?
      number = (@next_number += 1)
      seed_issue(repo, number, title: variables[:title], body: variables[:body] || "")
      { "createIssue" => { "issue" => { "number" => number, "url" => "https://github.com/#{repo}/issues/#{number}" } } }
    elsif query.include?("issue(number:")
      { "repository" => { "issue" => { "id" => "ISSUE_NODE" } } }
    else
      { "repository" => { "id" => "REPO:#{variables[:owner]}/#{variables[:name]}" } }
    end
  end
end unless defined?(FakeGitHub)

# Replays canned agent outputs and records prompts. The optional block runs
# on each launch (receiving the prompt) — file-based tests use it to edit the
# plan file exactly like the real agent would. Subclasses the real class so
# sorbet-runtime's sig checks accept it at the injection seams.
class FakeAgent < AiFlow::Agent
  attr_reader :prompts, :launches, :models_used, :knowledge_applied, :wants, :transport_resumes

  # @param models_by_command [Hash{AiFlow::Command => String}, nil]
  #   per-command model handles, for tests exercising which policy a pass
  #   launches under; `model` is the flat answer otherwise
  # @param knowledge_applied [Array<String>] canned skill/rule reads, for
  #   tests exercising the dispatcher's step-summary telemetry
  # @param wants [Array<AiFlow::Denials::Want>] canned boundary wants, for
  #   tests exercising the two denial-surfacing render surfaces (plans#33)
  # @param transport_resumes [Array<String>] canned CLI error lines a
  #   launch resumed from, for tests exercising the footer's count
  def initialize(outputs, model: "fake-model", models_by_command: nil, knowledge_applied: [], wants: [],
                 transport_resumes: [], &on_launch)
    @outputs = outputs
    @model = model
    @models_by_command = models_by_command
    @on_launch = on_launch
    @prompts = []
    @launches = []
    @models_used = {}
    @knowledge_applied = knowledge_applied
    @wants = wants
    @transport_resumes = transport_resumes
  end

  def launch(prompt:, workdir:, command:, force: false, policy_root: workdir)
    @prompts << prompt
    @launches << { command: command, force: force, workdir: workdir, policy_root: policy_root }
    (@models_used[command] ||= []) << model_for(command, policy_root)
    # The block also receives the launch workdir so file-writing fakes can
    # target per-run worktrees; existing narrower blocks ignore the extra arg.
    @on_launch&.call(prompt, workdir)
    @outputs.shift or raise AiFlow::Agent::Error, "no canned output left"
  end

  # Mirrors Agent#model_for's contract: always a ModelSelection. The fake's
  # constructor stays string-based for test ergonomics; coercion happens
  # here, at the same seam the real resolver owns.
  def model_for(command, _workdir)
    handle = @models_by_command ? @models_by_command[command] : @model
    handle ? AiFlow::ModelSelection::Named.new(handle) : AiFlow::ModelSelection::AccountDefault.new
  end
end unless defined?(FakeAgent)

# Builds a Context from a synthetic webhook payload. env defaults to {} (not
# ENV) so tests stay hermetic — running the suite inside Actions must not
# leak the real GITHUB_RUN_ID into contexts that expect a local run.
module ContextBuilder
  module_function

  # `app_id` makes the comment one a GitHub App performed (the payload's
  # performed_via_github_app node), authored by that App's bot user.
  def issue_comment(owner_repo: "d3mlabs/demo", number: 7, comment_id: 55, body:, association: "OWNER", pull_request: false,
    env: {}, app_id: nil)
    issue = { "number" => number }
    issue["pull_request"] = { "url" => "x" } if pull_request
    comment = T.let(
      {
        "id" => comment_id, "body" => body, "author_association" => association,
        "html_url" => "https://github.com/#{owner_repo}/issues/#{number}#issuecomment-#{comment_id}",
        "user" => { "login" => "jpduchesne", "id" => 111 },
      },
      T::Hash[String, T.untyped],
    )
    if app_id
      comment["user"] = { "login" => "ai-flow[bot]", "id" => 424_242, "type" => "Bot" }
      comment["performed_via_github_app"] = { "id" => app_id, "slug" => "ai-flow" }
    end
    AiFlow::Context.from_event(
      event_name: "issue_comment",
      payload: { "repository" => { "full_name" => owner_repo }, "issue" => issue, "comment" => comment },
      env: env,
    )
  end

  def review_summary(owner_repo: "d3mlabs/demo", number: 3, review_id: 77, body:, association: "OWNER", env: {})
    AiFlow::Context.from_event(
      event_name: "pull_request_review",
      payload: {
        "repository" => { "full_name" => owner_repo },
        "pull_request" => { "number" => number, "head" => { "ref" => "feature-branch" } },
        "review" => {
          "id" => review_id, "body" => body, "author_association" => association,
          "html_url" => "https://github.com/#{owner_repo}/pull/#{number}#pullrequestreview-#{review_id}",
          "user" => { "login" => "jpduchesne", "id" => 111 },
        },
      },
      env: env,
    )
  end

  def review_comment(owner_repo: "d3mlabs/demo", number: 3, comment_id: 9, body:, association: "OWNER", env: {})
    AiFlow::Context.from_event(
      event_name: "pull_request_review_comment",
      payload: {
        "repository" => { "full_name" => owner_repo },
        "pull_request" => { "number" => number, "head" => { "ref" => "feature-branch" } },
        "comment" => {
          "id" => comment_id, "body" => body, "author_association" => association,
          "html_url" => "https://github.com/#{owner_repo}/pull/#{number}#discussion_r#{comment_id}",
          "diff_hunk" => "@@ -1 +1 @@\n-old\n+new", "path" => "lib/thing.rb",
          "user" => { "login" => "jpduchesne", "id" => 111 },
        },
      },
      env: env,
    )
  end
end unless defined?(ContextBuilder)
