# typed: true
# frozen_string_literal: true

require "test_helper"

transform!(RSpock::AST::Transformation)
class AiFlow::DenialsTest < Minitest::Test
  def isolation
    AiFlow::AgentIsolation::HostUser.new(user: "ai-agent", group: "ai")
  end

  # ---- prompt contract ----

  test "prompt contract is empty when isolation is off" do
    Expect "off means empty"
    AiFlow::Denials.prompt_contract(nil) == ""
  end

  test "prompt contract names the agent user and the WANTED line form" do
    Given "an isolation posture"
    contract = AiFlow::Denials.prompt_contract(isolation)

    Expect "the contract carries the user, the form, and the no-workaround rule"
    contract.include?("ai-agent")
    contract.include?("WANTED: <path or capability> — <why it would have helped>")
    contract.match?(/never work around/i)
  end

  # plans#61: the container strategy draws its boundary at the container,
  # not at a uid; the WANTED channel is the same contract. The clause also
  # tells the agent what the wall means for its work — dev's commands are
  # native inside, and there is no engine to want — so a missing docker
  # never becomes a WANTED line or a workaround.
  test "prompt contract under the container strategy names the container and keeps the WANTED line form" do
    Given "a container posture"
    contract = AiFlow::Denials.prompt_contract(AiFlow::AgentIsolation::Container.new)

    Expect "the contract names the container, no OS user, and the same channel"
    contract.include?("inside the project's container")
    contract.include?("dev commands run natively")
    contract.include?("no container engine")
    !contract.include?("unprivileged user")
    contract.include?("WANTED: <path or capability> — <why it would have helped>")
    contract.match?(/never work around/i)
  end

  # ---- declared extraction ----

  test "extracts WANTED lines into wants and strips them from the text" do
    Given "a final text carrying two wants amid the answer"
    text = <<~TEXT
      Implemented the feature; tests green.
      WANTED: /Users/human/notes.md — the issue referenced design notes there
      All segments addressed.
      WANTED: shellcheck — lint pass configured in CI but the binary is missing
    TEXT

    When "extracting"
    wants, remainder = AiFlow::Denials.extract_declared(text)

    Then "both wants parse subject/reason and the remainder keeps only the answer"
    wants.map(&:subject) == ["/Users/human/notes.md", "shellcheck"]
    wants.map(&:reason) == ["the issue referenced design notes there", "lint pass configured in CI but the binary is missing"]
    wants.all? { |want| want.channel == :declared }
    remainder == "Implemented the feature; tests green.\nAll segments addressed.\n"
  end

  test "a WANTED line without a reason separator keeps the whole rest as subject" do
    When "extracting a separator-less line"
    wants, _remainder = AiFlow::Denials.extract_declared("WANTED: docker socket access\n")

    Then "the whole rest is the subject"
    wants.map(&:subject) == ["docker socket access"]
    wants.map(&:reason) == [""]
  end

  test "double-hyphen separates like the em dash" do
    When "extracting an ASCII-separator line"
    wants, _remainder = AiFlow::Denials.extract_declared("WANTED: gh auth -- to read the org board\n")

    Then "it splits like the em dash"
    wants.map(&:subject) == ["gh auth"]
    wants.map(&:reason) == ["to read the org board"]
  end

  test "duplicate WANTED lines dedupe" do
    When "extracting duplicates"
    wants, _remainder = AiFlow::Denials.extract_declared("WANTED: jq — parse\nWANTED: jq — parse\n")

    Then "one want survives"
    wants.length == 1
  end

  test "text without WANTED lines passes through untouched" do
    When "extracting plain text"
    wants, remainder = AiFlow::Denials.extract_declared("plain answer\n")

    Then "nothing collects and nothing changes"
    wants.empty?
    remainder == "plain answer\n"
  end

  # ---- observed extraction ----

  test "denial signatures in tool output become observed wants keyed by path" do
    Given "output with a classic unix denial"
    text = "rm: /Users/Shared/dev/cache/x: Permission denied\nall good otherwise\n"

    When "scanning"
    wants = AiFlow::Denials.observed_in(text)

    Then "the touched path is the subject, channel observed"
    wants.map(&:subject) == ["/Users/Shared/dev/cache/x"]
    wants.map(&:channel) == [:observed]
  end

  test "EACCES and Operation not permitted match too" do
    When "scanning both signatures"
    wants = AiFlow::Denials.observed_in(
      "Error: EACCES: permission denied, open '/etc/foo'\nchmod: /tmp/x: Operation not permitted\n",
    )

    Then
    wants.map(&:subject) == ["/etc/foo", "/tmp/x"]
  end

  test "a slash inside a word is not a path: the subject falls back to the line" do
    Given "a grep hit on a shell comment that mentions EPERM and writes `rm -rf/redeploy` without a space " \
          "(snappy's bin/test-integration.sh, caught live on snappy#189's /build: it rendered a `/redeploy` want)"
    line = "bin/test-integration.sh:28:# group-writable, or the next lane's rm -rf/redeploy fails with EPERM. umask"

    When "scanning"
    wants = AiFlow::Denials.observed_in("#{line}\n")

    Then "no absolute path parses, so the whole line is the subject — never a word torn off at a slash"
    wants.map(&:subject) == [line]
  end

  test "a ruby errno crash names the denied path, not the backtrace frame" do
    Given "a ruby EACCES crash line: the source frame leads, the denied path trails after the dash"
    text = "/opt/homebrew/Cellar/dev-core/0.2.82/libexec/dev/lib/dev/deps/gh_integration.rb:44:in " \
      "'symlink': Permission denied @ rb_file_s_symlink - /Users/Shared/dev/engines/ue5-mac/current " \
      "(Errno::EACCES)\n"

    When "scanning"
    wants = AiFlow::Denials.observed_in(text)

    Then "the subject is what the OS denied — not the code that tripped over it (caught live at the " \
         "plans#36 ceremony: the frame path dodged the category-4/5 classifier and rendered the wrong menu)"
    wants.map(&:subject) == ["/Users/Shared/dev/engines/ue5-mac/current"]
  end

  test "a GitHub-API 403 is by design (plans#25), never an observed want" do
    When "scanning a read-only-token write denial"
    wants = AiFlow::Denials.observed_in(
      "gh: HTTP 403: Resource not accessible by integration (https://api.github.com/repos/x/y/issues)\n",
    )

    Then
    wants.empty?
  end

  test "a pathless denial line falls back to the trimmed line as subject" do
    When
    wants = AiFlow::Denials.observed_in("docker: permission denied while trying to connect\n")

    Then "the line itself carries the story"
    wants.map(&:subject) == ["docker: permission denied while trying to connect"]
  end

  test "repeated denials on one path dedupe" do
    When
    wants = AiFlow::Denials.observed_in("cat: /etc/foo: Permission denied\ncp: /etc/foo: Permission denied\n")

    Then
    wants.length == 1
  end

  test "a denial wrapped by CLI::UI at 80 columns is reassembled: the path on the next line is the subject (ai-flow#111)" do
    Given "dev test's framed, word-wrapped stderr from a passing test that exercises its EACCES rescue " \
          "(the wrap leaves a trailing space on each broken line)"
    text = [
      "┃┃ Progress: |=======================================================dev: Could ",
      "┃┃ not add shadowenv hook to shell profile: Permission denied @ rb_sysopen - ",
      "┃┃ /var/folders/3d/4jk0nzb959972_kx06p2hnbm0000gn/T/shadowenv-hook-test-20261102-65510-mgs72i/.zshrc",
      "┃┃ =============|",
      "",
    ].join("\n")

    When "scanning"
    wants = AiFlow::Denials.observed_in(text)

    Then "one want, keyed by the denied path — so the temporary-path rung applies, not the widening menu"
    wants.map(&:subject) ==
      ["/var/folders/3d/4jk0nzb959972_kx06p2hnbm0000gn/T/shadowenv-hook-test-20261102-65510-mgs72i/.zshrc"]
    AiFlow::Denials.render(wants).fetch(1).include?("a temporary path — nothing to grant")
  end

  test "a wrapped denial on a non-temporary path keeps that path as the subject" do
    When "the denied path wrapped onto its own line"
    wants = AiFlow::Denials.observed_in(
      "┃ cp: cannot create regular file: Permission denied @ rb_sysopen -\n┃ /Users/Shared/dev/cache/x\n",
    )

    Then
    wants.map(&:subject) == ["/Users/Shared/dev/cache/x"]
  end

  test "a framed pathless denial falls back to the line without its frame prefix" do
    When
    wants = AiFlow::Denials.observed_in("┃┃ docker: permission denied while trying to connect\n")

    Then
    wants.map(&:subject) == ["docker: permission denied while trying to connect"]
  end

  # ---- rendering hygiene (agent-authored text lands in GitHub comments) ----

  test "rendered subjects and reasons are sanitized: no code-span breakout, bounded length" do
    Given "a want whose subject tries to escape its backtick span"
    want = AiFlow::Denials::Want.new(
      subject: "x` [click me](https://evil.example) `#{"y" * 300}",
      reason: "b`c",
      channel: :declared,
    )

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "backticks are gone and the line is capped"
    !T.must(lines.first).include?("`x` [")
    !T.must(lines.first).include?("b`c")
    T.must(lines.first).length < 200
  end

  test "rendering caps the want count so a flood cannot drown the panel" do
    Given "far more wants than anyone will triage"
    wants = (1..30).map do |i|
      AiFlow::Denials::Want.new(subject: "/opt/tool-#{i}", reason: "", channel: :observed)
    end

    When "rendering"
    lines = AiFlow::Denials.render(wants)

    Then "ten render, the rest fold into a count"
    lines.count { |line| line.start_with?("- ") } == 11
    T.must(lines.last).include?("20 more")
  end

  # ---- Want value object ----

  test "wants carry value equality" do
    Given "three wants, two equal"
    a = AiFlow::Denials::Want.new(subject: "jq", reason: "parse", channel: :declared)
    b = AiFlow::Denials::Want.new(subject: "jq", reason: "parse", channel: :declared)
    c = AiFlow::Denials::Want.new(subject: "jq", reason: "parse", channel: :observed)

    Expect "equality is memberwise including channel"
    a == b
    a.hash == b.hash
    a != c
  end

  # ---- triage-ladder rendering ----

  test "a tool want renders the class-1/class-2 menu" do
    Given "a tool want"
    want = AiFlow::Denials::Want.new(subject: "shellcheck", reason: "CI lints with it", channel: :declared)

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the want line and the Brewfile/dependencies.rb menu render"
    lines.first&.include?("shellcheck")
    lines.first&.include?("CI lints with it")
    lines.any? { |line| line.include?("Brewfile") && line.include?("dependencies.rb") }
  end

  test "a shared-root path want renders the category-4/5 note, never a widening menu" do
    Given "a shared-root path want"
    want = AiFlow::Denials::Want.new(subject: "/Users/Shared/dev/ddc", reason: "warm cook", channel: :declared)

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the by-design note renders, no menu"
    lines.any? { |line| line.include?("plans#26") }
    lines.none? { |line| line.include?("Brewfile") }
  end

  # plans#59: a Linux agent host's data root is the same by-design subject.
  test "a Linux data-root path want renders the category-4/5 note, never a widening menu" do
    Given "a want under /var/lib/dev"
    want = AiFlow::Denials::Want.new(subject: "/var/lib/dev/cache/x", reason: "warm cache", channel: :declared)

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the by-design note renders, no menu"
    lines.any? { |line| line.include?("plans#26") }
    lines.none? { |line| line.include?("Brewfile") }
  end

  test "a socket want renders the category-4/5 note" do
    Given "a socket want"
    want = AiFlow::Denials::Want.new(subject: "/var/run/docker.sock", reason: "build image", channel: :observed)

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the note names the per-user engine and marks the observed channel"
    lines.any? { |line| line.include?("container engine") }
    lines.first&.include?("observed")
  end

  test "a sudo/sudoers want renders the runner-host note — a dev runner register, never a declarative PR (ai-flow#99)" do
    Given "a want whose reason names the sudoers edge the agent hit"
    want = AiFlow::Denials::Want.new(
      subject: "sudo -n -u jpduchesne brew", reason: "dev up escalates brew writes; sudoers refused", channel: :declared,
    )

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the host-converge note renders, no Brewfile menu"
    lines.any? { |line| line.include?("dev runner register") }
    lines.none? { |line| line.include?("Brewfile") }
  end

  test "a sudoers want is recognized from the reason alone when the subject is a bare capability" do
    Given "a capability subject with the edge named in the reason"
    want = AiFlow::Denials::Want.new(
      subject: "brew write access", reason: "a sudoers rule for the runner user", channel: :declared,
    )

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the host-converge note renders"
    lines.any? { |line| line.include?("dev runner register") }
  end

  test "a temporary-path want renders the nothing-to-grant note, never a widening menu (ai-flow#99)" do
    Given "a want under the agent's own tmpdir"
    want = AiFlow::Denials::Want.new(
      subject: "/private/var/folders/x1/T/tmp123/.zshrc", reason: "shadowenv hook", channel: :observed,
    )

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the temporary-path note renders, no menu"
    lines.any? { |line| line.include?("nothing to grant") }
    lines.none? { |line| line.include?("Brewfile") }
  end

  test "temporary-path roots: /var/folders, /private/var/folders, /tmp, /private/tmp" do
    Given "one path under each root"
    subjects = [
      "/var/folders/ab/cd/T/ai-flow-build-xyz/file",
      "/private/var/folders/ab/cd/T/file",
      "/tmp/scratch/file",
      "/private/tmp/file",
    ]

    Expect "each renders the nothing-to-grant note"
    subjects.all? do |subject|
      AiFlow::Denials.render([AiFlow::Denials::Want.new(subject: subject, reason: "", channel: :observed)])
        .any? { |line| line.include?("nothing to grant") }
    end
  end

  test "a path that merely contains tmp is not a temporary path" do
    Given "a project file with tmp in its name"
    want = AiFlow::Denials::Want.new(subject: "/Users/Shared/src/tmp_parser.rb", reason: "", channel: :observed)

    When "rendering"
    lines = AiFlow::Denials.render([want])

    Then "the declarative menu renders"
    lines.none? { |line| line.include?("nothing to grant") }
    lines.any? { |line| line.include?("Brewfile") }
  end

  test "rendering an empty list is empty" do
    Expect "empty in, empty out"
    AiFlow::Denials.render([]).empty?
  end
end
