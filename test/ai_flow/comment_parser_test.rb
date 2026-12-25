# typed: false — rspock Where tables are load-time rewritten and have no static typing.
# frozen_string_literal: true

require "test_helper"

transform!(RSpock::AST::Transformation)
class AiFlow::CommentParserTest < Minitest::Test
  def parse(body, prefix: "")
    AiFlow::CommentParser.new(prefix: prefix).parse(body)
  end

  test "a standalone command with an inline instruction parses" do
    Given "a bare /ask comment"
    segments = parse("/ask why is the carve system split into two phases?")

    Expect "one unscoped segment with the instruction"
    segments.size == 1
    segments.first.command == AiFlow::Command::Ask.new
    segments.first.quote.nil?
    segments.first.instruction == "why is the carve system split into two phases?"

    Cleanup
    nil
  end

  test "a quote binds to the command immediately below it" do
    Given "GitHub's quote-reply shape (quote, blank line, command)"
    body = <<~COMMENT
      > The carve system uses LOD0 only.

      /edit expand this to cover LOD1 streaming too
    COMMENT

    When "parsing"
    segments = parse(body)

    Then "the quote is the de-quoted anchor"
    segments.size == 1
    segments.first.quote == "The carve system uses LOD0 only."
    segments.first.instruction == "expand this to cover LOD1 streaming too"

    Cleanup
    nil
  end

  test "a batch of quote+command pairs parses segment by segment" do
    Given "the review work unit: several highlight+r pairs in one comment"
    body = <<~COMMENT
      > Section A text.

      /edit tighten this

      > Section B text.

      /ask is this still true?
      More context for the question,
      spanning two lines.

      > Section C text.

      /edit rewrite for clarity
    COMMENT

    When "parsing"
    segments = parse(body)

    Then "three segments, each with its own quote and owned free text"
    segments.map(&:command) == [AiFlow::Command::Edit.new, AiFlow::Command::Ask.new, AiFlow::Command::Edit.new]
    segments[0].quote == "Section A text."
    segments[1].quote == "Section B text."
    segments[1].instruction == "is this still true?\nMore context for the question,\nspanning two lines."
    segments[2].quote == "Section C text."

    Cleanup
    nil
  end

  test "commands are recognized only at the start of a line" do
    Given "prose mentioning a command mid-line"
    segments = parse("I think the /build passes fine, and /edit is unrelated here.")

    Expect "no segments"
    segments.empty?

    Cleanup
    nil
  end

  test "/build --split parses flags apart from the instruction" do
    Given
    segments = parse("/build --split focus on the server-side subtasks first")

    Expect
    segments.first.command == AiFlow::Command::Build.new
    segments.first.flags == ["--split"]
    segments.first.instruction == "focus on the server-side subtasks first"

    Cleanup
    nil
  end

  # The orchestrator's child commands carry values, not just switches
  # (ai-flow#115): `--base=<url>,<url>` and `--for=<login>`. The `=` form
  # keeps a valued flag one token, so the instruction grammar is unchanged.
  test "a valued flag is one token, read back by name" do
    Given
    segments = parse("/build --base=https://github.com/d/x/pull/1,https://github.com/d/x/pull/2 --for=jane stack it")
    segment = segments.first

    Expect
    segment.flags == ["--base=https://github.com/d/x/pull/1,https://github.com/d/x/pull/2", "--for=jane"]
    segment.option("base") == "https://github.com/d/x/pull/1,https://github.com/d/x/pull/2"
    segment.option("for") == "jane"
    segment.option("split").nil?
    segment.instruction == "stack it"

    Cleanup
    nil
  end

  test "a configured prefix shifts the command tokens" do
    Given "an adopter running with the ai- prefix"
    segments = parse("/ai-ask what changed?", prefix: "ai-")
    unprefixed = parse("/ask what changed?", prefix: "ai-")

    Expect "/ai-ask matches and bare /ask does not"
    segments.size == 1
    segments.first.command == AiFlow::Command::Ask.new
    unprefixed.empty?

    Cleanup
    nil
  end

  test "lifecycle commands must be a comment's only command" do
    Given "a batch mixing /edit with /build"
    body = <<~COMMENT
      > Section A.

      /edit tighten

      /build
    COMMENT

    When "parsing"
    parse(body)

    Then
    raises AiFlow::CommentParser::ParseError

    Cleanup
    nil
  end

  test "/learn is a lifecycle command — it cannot share a comment with another" do
    Given "a batch mixing /ask with /learn"
    body = <<~COMMENT
      /ask why?

      /learn prefer factories over class methods
    COMMENT

    When "parsing"
    parse(body)

    Then
    raises AiFlow::CommentParser::ParseError

    Cleanup
    nil
  end

  test "/learn --scan extracts only the flag, leaving the rest as instruction context" do
    Given "a scan with targets and steering as free text"
    segments = parse("/learn --scan the backend and its clients, focus on error handling")

    Expect "one segment carrying the flag; targets/steering stay verbatim in the instruction"
    segments.size == 1
    segments.first.command == AiFlow::Command::Learn.new
    segments.first.flags == ["--scan"]
    segments.first.instruction == "the backend and its clients, focus on error handling"

    Cleanup
    nil
  end

  test "multi-line quotes are captured whole" do
    Given "a quote block spanning lines"
    body = <<~COMMENT
      > First quoted line.
      > Second quoted line.

      /ask does this hold?
    COMMENT

    When "parsing"
    segments = parse(body)

    Then
    segments.first.quote == "First quoted line.\nSecond quoted line."

    Cleanup
    nil
  end

  test "end_line marks the last line each segment owns" do
    Given "a batch where a command owns trailing free text"
    body = "> Q1\n\n/edit tighten\nplus this line\n\n> Q2\n\n/ask why?"

    When "parsing"
    segments = parse(body)

    Then "results insert after each segment's owned region"
    segments[0].end_line == 3
    segments[1].end_line == 7

    Cleanup
    nil
  end

  test "plain quoted comments (deferred feedback) parse to no segments" do
    Given "a quote with no command — the deferred-feedback backlog"
    segments = parse("> This section worries me.\n\nLet's discuss at standup.")

    Expect
    segments.empty?

    Cleanup
    nil
  end

  test "a valued flag reads in either spelling, and the instruction is what is left: #{body.inspect}" do
    Given "a /build with a model flag"
    segment = parse(body).fetch(0)

    Expect
    [segment.value_of("model"), segment.instruction_after("model")] == [model, rest]

    Where
    body                                          | model           | rest
    "/build --model=claude-4"                     | "claude-4"      | ""
    "/build --model claude-4"                     | "claude-4"      | ""
    "/build --model claude-4 and hurry"           | "claude-4"      | "and hurry"
    "/build --model=claude-4 and hurry"           | "claude-4"      | "and hurry"
    "/build --split --model claude-4"             | "claude-4"      | ""
    "/build --model"                              | nil             | ""
    "/build"                                      | nil             | ""
    "/build hurry"                                | nil             | "hurry"
  end

  test "word_for inverts the vocabulary table" do
    Expect "every command in the table maps back to its comment word"
    AiFlow::CommentParser::COMMAND_WORDS.all? do |word, command|
      AiFlow::CommentParser.word_for(command) == word
    end

    Cleanup
    nil
  end
end
