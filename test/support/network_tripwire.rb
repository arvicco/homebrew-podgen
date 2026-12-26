# frozen_string_literal: true

require "socket"

# Gate-tier tests make no network calls. This turns a lost stub into a
# named failure instead of a real request: any TCP connection to a host
# other than loopback is refused before name resolution. Loopback stays
# open for local test servers (the browser tier, TCPServer fixtures).
# Covered: TCPSocket and Socket.tcp, the paths Net::HTTP and the API
# clients take. Not covered: child processes and raw Socket#connect.
module NetworkTripwire
  # Not a StandardError: a `rescue => e` or a retry loop in the code under
  # test must not turn the refusal into a pass.
  class Refused < Exception # rubocop:disable Lint/InheritException
    def initialize(host, port)
      super("gate-tier test tried to connect to #{host}:#{port}; inject a fake, or move the case to test/api")
    end
  end

  LOOPBACK = /\A(localhost|127(\.\d{1,3}){3}|::1|\[::1\]|0\.0\.0\.0)\z/i

  def self.check!(host, port)
    raise Refused.new(host, port) unless host.to_s.match?(LOOPBACK)
  end

  module TCPSocketGuard
    def initialize(host, port, *rest, **opts)
      NetworkTripwire.check!(host, port)
      super
    end
  end

  module SocketTcpGuard
    def tcp(host, port, *rest, **opts, &block)
      NetworkTripwire.check!(host, port)
      super
    end
  end

  def self.arm!
    TCPSocket.prepend(TCPSocketGuard)
    Socket.singleton_class.prepend(SocketTcpGuard)
  end
end

NetworkTripwire.arm!
