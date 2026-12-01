# frozen_string_literal: true

require 'openssl'
require 'socket'
require 'timeout'
require 'websocket/driver'

module ElevenRb
  module HTTP
    # A synchronous full-duplex Scribe connection. Read transcript events with
    # #read_event and write PCM audio with #send_audio from a separate producer.
    class RealtimeTranscription
      attr_reader :url

      def initialize(config, query)
        uri = URI("#{config.base_url.delete_suffix('/')}/speech-to-text/realtime")
        @timeout = config.timeout
        @write_lock = Mutex.new
        @events = []
        @socket = Socket.tcp(uri.host, uri.port, connect_timeout: config.open_timeout)
        Timeout.timeout(config.open_timeout, Errors::TimeoutError) do
          start_tls(uri.host) if uri.scheme == 'https'
          uri.query = URI.encode_www_form(query.compact)
          @url = uri.to_s.sub(/\Ahttp/, 'ws')
          start_driver(config.api_key)
          read_frame until @driver.state == :open
        end
      rescue StandardError
        @socket&.close
        raise
      end

      # Transport method used by websocket-driver for data and control frames.
      def write(bytes)
        @write_lock.synchronize { @socket.write(bytes) }
      end

      def send_audio(bytes, sample_rate: 16_000, commit: false, previous_text: nil)
        frame = { 'message_type' => 'input_audio_chunk', 'audio_base_64' => Base64.strict_encode64(bytes),
                  'sample_rate' => sample_rate, 'commit' => commit, 'previous_text' => previous_text }.compact
        raise IOError, 'Scribe session is closed' unless @driver.text(JSON.generate(frame))
      end

      def read_event
        while @events.empty?
          return if @driver.state == :closed

          Timeout.timeout(@timeout, Errors::TimeoutError) { read_frame }
        end
        @events.shift
      end

      def close
        return if @socket.closed?

        @driver.close
      ensure
        @socket.close unless @socket.closed?
      end

      private

      def start_driver(api_key)
        @driver = WebSocket::Driver.client(self)
        @driver.set_header('xi-api-key', api_key)
        @driver.on(:message) { |event| @events << JSON.parse(event.data) }
        @driver.on(:error) { |error| raise Errors::ConnectionError, error.message }
        @driver.start
      end

      def start_tls(host)
        context = OpenSSL::SSL::SSLContext.new
        context.set_params
        ssl = OpenSSL::SSL::SSLSocket.new(@socket, context)
        ssl.sync_close = true
        ssl.hostname = host
        @socket = ssl
        ssl.connect
      end

      def read_frame
        @driver.parse(@socket.readpartial(16_384))
      rescue EOFError
        raise Errors::ConnectionError, 'Scribe connection closed without a WebSocket close frame'
      end
    end
  end
end
