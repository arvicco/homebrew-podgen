# frozen_string_literal: true

require_relative "../test_helper"
require "net/http"
require "socket"

# P32-3: the gate tiers run without real credentials and cannot open an
# outbound connection. Only a run that includes test/api loads .env and
# runs without the tripwire.
class TestGateIsolation < Minitest::Test
  SECRETS = %w[ANTHROPIC_API_KEY OPENAI_API_KEY ELEVENLABS_API_KEY EXA_API_KEY GROQ_API_KEY
    LINGQ_API_KEY SOCIALDATA_API_KEY BLUESKY_APP_PASSWORD TELEGRAM_BOT_TOKEN].freeze

  def setup
    skip "keyed run: .env is loaded on purpose" if defined?(KEYED_TEST_RUN) && KEYED_TEST_RUN
  end

  def test_helper_placeholder_keys_under_gate
    real = SECRETS.select { |k| ENV[k] && !ENV[k].empty? && !ENV[k].match?(PLACEHOLDER_ENV_VALUE) }

    assert_empty real, "real credentials in a gate-tier process, from an env file or the shell (names only)"
  end

  def test_network_tripwire_refuses_external_host
    error = assert_raises(NetworkTripwire::Refused) { Net::HTTP.get(URI("http://example.invalid/")) }

    assert_includes error.message, "example.invalid"
  end

  def test_network_tripwire_refuses_socket_tcp
    assert_raises(NetworkTripwire::Refused) { Socket.tcp("example.invalid", 443) }
  end

  def test_network_tripwire_is_not_swallowed_by_a_bare_rescue
    reached = begin
      TCPSocket.new("example.invalid", 80)
    rescue
      :swallowed
    end
    flunk "a bare rescue swallowed the refusal: #{reached.inspect}"
  rescue NetworkTripwire::Refused
    pass
  end

  def test_network_tripwire_allows_loopback
    server = TCPServer.new("127.0.0.1", 0)
    client = TCPSocket.new("127.0.0.1", server.addr[1])

    assert_kind_of TCPSocket, client
    Socket.tcp("localhost", server.addr[1]).close
  ensure
    client&.close
    server&.close
  end
end
