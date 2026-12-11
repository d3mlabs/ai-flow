# typed: strict
# frozen_string_literal: true

module AiFlow
  class Adoption
    # The adopter's browser: open one URL in it. The platform's opener
    # (`open` on macOS, `xdg-open` elsewhere) is the one implementation;
    # a machine without one — a headless box — answers false, and the
    # caller says what to do instead.
    class Browser
      extend T::Sig

      # @param executor [AiFlow::Executor]
      # @param platform [String] RUBY_PLATFORM, injectable for the test
      sig { params(executor: Executor, platform: String).void }
      def initialize(executor:, platform: RUBY_PLATFORM)
        @executor = executor
        @platform = platform
      end

      # @param url [String]
      # @return [Boolean] whether the opener ran
      sig { params(url: String).returns(T::Boolean) }
      def open(url)
        _out, _err, ok = @executor.capture(opener, url)
        ok
      end

      private

      sig { returns(String) }
      def opener
        @platform.include?("darwin") ? "open" : "xdg-open"
      end
    end
  end
end
