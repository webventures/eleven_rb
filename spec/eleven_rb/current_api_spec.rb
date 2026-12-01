# frozen_string_literal: true

RSpec.describe 'ElevenLabs audio contracts' do
  let(:client) { test_client(max_retries: 0) }
  let(:base) { 'https://api.elevenlabs.io' }
  let(:tts_url) { "#{base}/v1/text-to-speech/A/stream?output_format=mp3_44100_128" }

  it 'delivers successful audio bytes and preserves the provider error before yielding any error bytes' do
    stub_request(:post, tts_url).to_return({ body: "ID3\x00".b }, { status: 401, body: '{"detail":"bad key"}' })
    chunks = []
    client.tts.stream('hello', voice_id: 'A') { |chunk| chunks << chunk }
    expect(chunks.join).to eq("ID3\x00".b)
    expect { client.tts.stream('hello', voice_id: 'A') { raise 'yielded error bytes' } }
      .to raise_error(ElevenRb::Errors::AuthenticationError, 'bad key')
  end

  it 'decodes split JSON lines and a final unterminated line in timestamped speech and dialogue streams' do
    [client.tts, client.dialogue].each do |resource|
      expect(resource.http_client).to receive(:post_stream)
        .with(a_string_including('/stream/with-timestamps?'), hash_including(audio_effects: {}))
        .and_yield('{"audio_b').and_yield("ase64\":\"YQ==\"}\n").and_yield('{"audio_base64":"Yg=="}')
        .and_return({ 'request-id' => 'fixture' })
      events = []
      if resource == client.tts
        resource.stream_with_timestamps('hello', voice_id: 'A', audio_effects: {}) { |event| events << event }
      else
        resource.stream_with_timestamps([{ text: 'hello', voice_id: 'A' }], audio_effects: {}) { |event| events << event }
      end
      expect(events.map { |event| event['audio_base64'] }).to eq(%w[YQ== Yg==])
    end
  end

  it 'accepts a full v4 TTS request and omits clone strength when unspecified' do
    stub_request(:post, "#{base}/v1/text-to-speech/A?output_format=mp3_44100_128")
      .with { |request| JSON.parse(request.body).fetch('voice_settings').include?('clone_strength') }
      .to_return(body: 'audio')
    audio = client.tts.generate('a' * 100_000, voice_id: 'A', model_id: 'eleven_v4_turbo',
                                               voice_settings: { clone_strength: 0.25 })
    expect(audio.data).to eq('audio')
    expect(ElevenRb::Objects::VoiceSettings.for_model('eleven_v4').first).not_to have_key(:clone_strength)
    expect { client.tts.generate('a' * 100_001, voice_id: 'A', model_id: 'eleven_v4') }
      .to raise_error(ElevenRb::Errors::ValidationError)
  end

  it 'follows v2 voice cursors and rejects a repeated cursor' do
    page = { voices: [{ voice_id: 'A' }], next_page_token: 'page2', has_more: true }
    stub_request(:get, "#{base}/v2/voices").to_return(body: page.to_json)
    stub_request(:get, "#{base}/v2/voices?next_page_token=page2")
      .to_return({ body: { voices: [{ voice_id: 'B' }], has_more: false }.to_json }, { body: page.to_json })
    expect(client.voices.list.voice_ids).to eq(%w[A B])
    expect { client.voices.list }.to raise_error(ElevenRb::Errors::APIError, /cursor/)
  end

  it 'generates the shared sound-effect fixture and exposes provider credits' do
    contract = JSON.parse(File.read(File.expand_path('../fixtures/contracts/sound_effect.json', __dir__)))
    req = contract.fetch('request')
    res = contract.fetch('response')
    stub_request(req.fetch('method').downcase.to_sym, "#{base}#{req.fetch('path')}?output_format=mp3_44100_128")
      .with(body: hash_including(req.fetch('body')))
      .to_return(status: res.fetch('status'), body: Base64.strict_decode64(res.fetch('body_base64')),
                 headers: res.fetch('headers').merge('Content-Type' => res.fetch('content_type')))
    info = nil
    audio = test_client(on_audio_generated: ->(cost_info:, **) { info = cost_info })
            .sound_effects.generate('summer rain', loop: true)
    expect(audio.data).to eq("ID3\x01\x02\x03".b)
    expect(audio.request_id).to eq('contract-123')
    expect(info).to include(credits: 40, estimated_cost: nil)
  end

  it 'migrates a saved music plan while preserving its lyrics, duration and styles' do
    plan = { 'positive_global_styles' => ['pop'], 'sections' => [
      { 'section_name' => 'Verse', 'lines' => ['Hello'], 'duration_ms' => 3000, 'positive_local_styles' => ['strings'] }
    ] }
    stub_request(:post, "#{base}/v1/music?output_format=mp3_44100_128").with do |request|
      body = JSON.parse(request.body)
      body['model_id'] == 'music_v2_5' && body['store_for_inpainting'] &&
        body.dig('composition_plan', 'chunks', 0) == {
          'text' => "[Verse]\nHello", 'duration_ms' => 3000, 'positive_styles' => %w[pop strings], 'negative_styles' => []
        }
    end.to_return(body: 'song', headers: { 'song-id' => 'existing-song' })
    audio = client.music.generate(composition_plan: plan, store_for_inpainting: true)
    expect(audio.song_id).to eq('existing-song')
    expect(plan).to have_key('sections')
  end

  it 'sends multiple video files in order and returns a correctly identified ZIP' do
    stub_request(:post, "#{base}/v1/music/video-to-music?output_format=mp3_44100_128").with do |request|
      request.headers['Content-Type'].start_with?('multipart/form-data') &&
        request.body.scan('name="videos"').size == 2 && request.body.index('first-frame') < request.body.index('second-frame')
    end.to_return(body: 'archive')
    result = client.music.video_to_music(videos: [StringIO.new('first-frame'), StringIO.new('second-frame')],
                                         add_sfx: true, separate_tracks: true)
    expect(result.content_type).to eq('application/zip')
    expect(result.extension).to eq('zip')
  end

  it 'uploads a song for section editing and accepts a plan containing an audio reference' do
    stub_request(:post, "#{base}/v1/music/upload").with { |req| req.body.include?('music_v2_5') }
                                                  .to_return(body: '{"song_id":"uploaded"}')
    song_id = client.music.upload(StringIO.new('audio')).fetch('song_id')
    plan = { chunks: [{ song_id: song_id, range: { start_ms: 2000, end_ms: 5000 } }] }
    stub_request(:post, "#{base}/v1/music?output_format=mp3_44100_128")
      .with(body: hash_including(composition_plan: plan)).to_return(body: 'music')
    expect(client.music.generate(composition_plan: plan).data).to eq('music')
  end

  it 'supports recorded Scribe transcription from multipart files and URLs' do
    stub_request(:post, "#{base}/v1/speech-to-text").with do |request|
      request.headers['Content-Type'].start_with?('multipart/form-data') && request.body.include?('scribe_v3') &&
        (request.body.include?('input-sample') || request.body.include?('https://example.test/audio.mp3'))
    end.to_return(body: '{"text":"transcribed","words":[]}')
    expect(client.scribe.transcribe(StringIO.new('input-sample'), diarize: true)).to include('text' => 'transcribed')
    expect(client.scribe.transcribe(source_url: 'https://example.test/audio.mp3')).to include('words' => [])
  end
end
