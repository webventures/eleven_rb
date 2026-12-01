# frozen_string_literal: true

RSpec.describe ElevenRb::HTTP::RealtimeTranscription do
  # Drive a real RFC 6455 upgrade and masked data frames through a local socket pair.
  # This also checks that audio, authentication and the query reach the wire.
  it 'opens a live session, exchanges events, commits audio and closes the descriptor' do
    local, remote = Socket.pair(:UNIX, :STREAM, 0)
    client = test_client(base_url: 'http://example.test/v1', timeout: 2, open_timeout: 2)
    allow(Socket).to receive(:tcp).with('example.test', 80, connect_timeout: 2).and_return(local)
    peer = Thread.new do
      request = +''
      request << remote.readpartial(4096) until request.include?("\r\n\r\n")
      key = request[/Sec-WebSocket-Key: ([^\r]+)/i, 1]
      accept = WebSocket::Driver::Hybi.generate_accept(key)
      remote.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n")
      event = '{"message_type":"session_started"}'
      remote.write([0x81, event.bytesize].pack('CC') + event)
      header = remote.read(2).bytes
      length = header.last & 0x7f
      mask = remote.read(4).bytes
      payload = remote.read(length).bytes.each_with_index.map { |byte, i| byte ^ mask[i % 4] }.pack('C*')
      [request, JSON.parse(payload)]
    end
    client.scribe.realtime(language_code: 'en') do |session|
      expect(session.read_event).to include('message_type' => 'session_started')
      session.send_audio("hello\x00", commit: true)
    end
    request, chunk = peer.value
    expect(request).to include('/v1/speech-to-text/realtime?', 'model_id=scribe_v3_live', 'language_code=en')
    expect(request.downcase).to include('xi-api-key: test-api-key')
    expect(chunk).to include('message_type' => 'input_audio_chunk', 'audio_base_64' => 'aGVsbG8A', 'commit' => true)
    expect(local).to be_closed
  ensure
    local&.close unless local&.closed?
    remote&.close unless remote&.closed?
    peer&.join(2)
  end
end
