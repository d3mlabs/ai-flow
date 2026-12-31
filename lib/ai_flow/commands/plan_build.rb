# typed: strict
# frozen_string_literal: true

module AiFlow
  module Commands
    # /build on an issue — a plan or one of its nodes. Nothing is built
    # from here: a plan is driven by the identity it is assigned to
    # (plans#139, *the driver is the assignee*), and handing it to the
    # org's relays is the act of assigning the build user — in the web UI,
    # with `gh`, or through `dev plan open`. A `/build` comment that
    # performed the same act would be a second spelling of it, and a
    # comment the panel then has to find itself under (plans#139, *`/build`
    # leaves the issue surface*). So the command answers with the one line
    # naming the assignment to make, in place on the command comment, and
    # writes nothing else: no driver runs, nothing is dispatched, no hold
    # is lifted. Whatever rides on the command — `--split`, `--model`, an
    # instruction, a quote — gets the same answer.
    #
    # /build on a pull request is Build's, and unchanged.
    class PlanBuild
      extend T::Sig

      # The org's build user: the login a plan is assigned to so the org's
      # relays drive it — dev's `Dev::Plan::DriverIdentity::BUILD_USER_LOGIN`.
      # A constant, as dev's is: a deployment that drives as another
      # identity still hands work to the org's agent.
      BUILD_USER_LOGIN = "d3mlabs-buildhost"

      # The answer, the login its one variable part.
      REPLY = T.let("assign @#{BUILD_USER_LOGIN} to drive this plan".freeze, String)

      # @param context [AiFlow::Context]
      # @param result_writer [AiFlow::ResultWriter]
      sig { params(context: Context, result_writer: ResultWriter).void }
      def initialize(context:, result_writer:)
        @context = context
        @result_writer = result_writer
      end

      # @param segment [CommentParser::Segment]
      # @return [void]
      sig { params(segment: CommentParser::Segment).void }
      def run(segment)
        @result_writer.write(@context, [[segment, "ℹ️ **/build** — #{REPLY}"]])
      end
    end
  end
end
