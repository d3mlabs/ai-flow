# typed: strict
# frozen_string_literal: true

require "socket"
require "uri"

module AiFlow
  class Adoption
    # One browser round trip through the loopback interface (RFC 8252
    # §7.3, the way CLIs that cannot run a device flow get a code back):
    # a listener on an ephemeral 127.0.0.1 port serves one page at `/`
    # and waits for the browser to come back to `/callback?code=…`. The
    # page is the caller's — here a form that posts an App manifest to
    # GitHub — and the code is GitHub's, so this class knows neither;
    # it carries no ai-flow import and nothing of GitHub's beyond the
    # name of the query parameter.
    class LoopbackHandoff
      extend T::Sig

      # The browser never came back within the time allowed.
      class TimeoutError < StandardError; end

      # The handoff was asked to serve before it was opened.
      class NotOpenError < StandardError; end

      CALLBACK_PATH = "/callback"
      CODE_PARAMETER = "code"

      # The page the browser lands on after the redirect: the code is in
      # the CLI's hands, the tab has nothing more to do.
      DONE_PAGE = "<!doctype html><title>ai-flow</title><p>Done — you can close this tab and return to the terminal.</p>"

      # The first line of an HTTP request, as far as this listener reads
      # it: a path and its query string.
      class Request < T::Struct
        extend T::Sig

        const :path, String
        const :query, T::Hash[String, String]

        class << self
          extend T::Sig

          # @param request_line [String] "GET /callback?code=abc HTTP/1.1"
          # @return [Request]
          sig { params(request_line: String).returns(Request) }
          def parse(request_line)
            target = request_line.split(" ", 3).fetch(1, "/")
            uri = URI.parse(target)
            raw_query = uri.query
            query = raw_query ? URI.decode_www_form(raw_query).to_h : {}
            new(path: uri.path.to_s.empty? ? "/" : uri.path.to_s, query: query)
          end
        end
      end

      # @param timeout_seconds [Integer, Float] how long #await waits for
      #   the callback, across however many requests arrive before it
      sig { params(timeout_seconds: T.any(Integer, Float)).void }
      def initialize(timeout_seconds: 300)
        @timeout_seconds = timeout_seconds
        @server = T.let(nil, T.nilable(TCPServer))
      end

      # Bind the listener. The port is the kernel's pick, read back from
      # the socket — so the redirect URL exists only after this call.
      #
      # @return [void]
      sig { void }
      def open
        @server ||= TCPServer.new("127.0.0.1", 0)
      end

      # @return [Integer] the bound port
      # @raise [NotOpenError]
      sig { returns(Integer) }
      def port
        server.addr.fetch(1)
      end

      # @return [String] where the browser is sent first
      sig { returns(String) }
      def url
        "http://127.0.0.1:#{port}/"
      end

      # @return [String] where the browser is redirected to with the code
      sig { returns(String) }
      def callback_url
        "http://127.0.0.1:#{port}#{CALLBACK_PATH}"
      end

      # Serve until the callback arrives with a code, then answer it.
      # Every other request gets the page (`/`) or a 404 (a favicon,
      # say) and the wait continues; the budget is the whole wait, not
      # per request.
      #
      # @param page [String] the HTML served at `/`
      # @return [String] the `code` query parameter of the callback
      # @raise [TimeoutError] when the budget runs out first
      # @raise [NotOpenError]
      sig { params(page: String).returns(String) }
      def await(page:)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout_seconds
        loop do
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise TimeoutError, "no browser callback within #{@timeout_seconds}s" if remaining <= 0 || IO.select([server], nil, nil, remaining).nil?

          code = serve_one(server.accept, page)
          return code if code
        end
      end

      # @return [void]
      sig { void }
      def close
        @server&.close
        @server = nil
      end

      private

      sig { returns(TCPServer) }
      def server
        @server || raise(NotOpenError, "the loopback handoff is not open")
      end

      # Answer one connection; the code when this was the callback.
      #
      # @param socket [TCPSocket]
      # @param page [String]
      # @return [String, nil]
      sig { params(socket: TCPSocket, page: String).returns(T.nilable(String)) }
      def serve_one(socket, page)
        request_line = socket.gets
        return nil if request_line.nil?

        # The headers are read and dropped: a GET carries nothing else.
        until (header = socket.gets).nil? || header.strip.empty?; end

        request = Request.parse(request_line)
        case request.path
        when "/"
          respond(socket, "200 OK", page)
          nil
        when CALLBACK_PATH
          code = request.query[CODE_PARAMETER]
          if code && !code.empty?
            respond(socket, "200 OK", DONE_PAGE)
            code
          else
            respond(socket, "400 Bad Request", "<!doctype html><p>No code in the callback.</p>")
            nil
          end
        else
          respond(socket, "404 Not Found", "")
          nil
        end
      ensure
        socket.close
      end

      sig { params(socket: TCPSocket, status: String, body: String).void }
      def respond(socket, status, body)
        socket.write(
          "HTTP/1.1 #{status}\r\n" \
            "Content-Type: text/html; charset=utf-8\r\n" \
            "Content-Length: #{body.bytesize}\r\n" \
            "Connection: close\r\n" \
            "\r\n" \
            "#{body}",
        )
      end
    end
  end
end
