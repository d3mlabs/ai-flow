# typed: true
# frozen_string_literal: true

require "test_helper"

transform!(RSpock::AST::Transformation)
class AiFlow::CommitIdentityTest < Minitest::Test
  ALICE = "Co-authored-by: alice <1+alice@users.noreply.github.com>"
  BOB = "Co-authored-by: bob <2+bob@users.noreply.github.com>"

  test "squashed_message keeps the first commit's message as it is when the folded commits credit no one new" do
    Expect "the first message, whitespace-trimmed, and nothing else"
    AiFlow::CommitIdentity.squashed_message(["first\n\n#{ALICE}\n", "second\n\n#{ALICE}\n"]) == "first\n\n#{ALICE}"
    AiFlow::CommitIdentity.squashed_message(["first\n", "second\n"]) == "first"
  end

  test "squashed_message appends the folded commits' co-author trailers the first message lacks to its trailer block" do
    Expect "each requester once, in landing order, after the first message's own trailer"
    AiFlow::CommitIdentity.squashed_message(["first\n\n#{ALICE}", "second\n\n#{BOB}", "third\n\n#{BOB}"]) ==
      "first\n\n#{ALICE}\n#{BOB}"
  end

  test "squashed_message starts a trailer block when the first message has none" do
    Expect "a blank line separates the body from the trailers, as git reads a trailer block"
    AiFlow::CommitIdentity.squashed_message(["first\n\nA body paragraph.", "second\n\n#{BOB}"]) ==
      "first\n\nA body paragraph.\n\n#{BOB}"
  end

  test "co_author_trailers reads the trailer lines of a message, and nothing else" do
    Expect "the trailer lines in order; a mid-line mention is not one"
    AiFlow::CommitIdentity.co_author_trailers("subject\n\nbody mentions Co-authored-by: nobody mid-line\n\n#{ALICE}\n#{BOB}\n") ==
      [ALICE, BOB]
    AiFlow::CommitIdentity.co_author_trailers("subject only").empty?
  end
end
