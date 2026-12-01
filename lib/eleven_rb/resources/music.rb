# frozen_string_literal: true

module ElevenRb
  module Resources
    class Music < Base
      DEFAULT_MODEL = 'music_v2_5'

      def generate(prompt = nil, composition_plan: nil, music_length_ms: nil,
                   model_id: DEFAULT_MODEL, force_instrumental: nil, seed: nil,
                   respect_sections_durations: nil, store_for_inpainting: nil, output_format: 'mp3_44100_128')
        body = compose_body(prompt, composition_plan, model_id, music_length_ms, force_instrumental,
                            seed: seed, respect_sections_durations: respect_sections_durations,
                            store_for_inpainting: store_for_inpainting)
        response = post_binary_with_meta("/music?output_format=#{output_format}", body)
        music_result(response, output_format, prompt, model_id, duration_seconds(body))
      end

      def stream(prompt = nil, composition_plan: nil, music_length_ms: nil, model_id: DEFAULT_MODEL,
                 force_instrumental: nil, output_format: 'mp3_44100_128', seed: nil, &block)
        body = compose_body(prompt, composition_plan, model_id, music_length_ms, force_instrumental, seed: seed)
        raise ArgumentError, 'Block required for streaming' unless block

        headers = post_stream("/music/stream?output_format=#{output_format}", body, &block)
        notify_media_usage(nil, prompt, model_id, duration_seconds(body), headers)
      end

      def create_plan(prompt, music_length_ms: nil, model_id: DEFAULT_MODEL)
        validate_presence!(prompt, 'prompt')
        post('/music/plan', { prompt: prompt, music_length_ms: music_length_ms, model_id: model_id }.compact)
      end

      # Convert a saved v1 sections plan to v2 generation chunks. The global styles
      # apply to every section, and each section keeps its duration, title and lyrics.
      def migrate_plan(plan)
        plan = plan.transform_keys(&:to_s)
        return plan if plan.key?('chunks')

        chunks = plan.fetch('sections').map do |section|
          section = section.transform_keys(&:to_s)
          next reference_chunk(section['source_from']) if section['source_from']

          title = section['section_name']
          {
            'text' => [title && "[#{title}]", *section['lines']].compact.join("\n"),
            'duration_ms' => section.fetch('duration_ms'),
            'positive_styles' => (Array(plan['positive_global_styles']) + Array(section['positive_local_styles'])).uniq,
            'negative_styles' => (Array(plan['negative_global_styles']) + Array(section['negative_local_styles'])).uniq
          }
        end
        { 'chunks' => chunks }
      end

      # Returns the reusable song_id and optionally the extracted composition plan.
      def upload(file, extract_composition_plan: DEFAULT_MODEL)
        with_uploads([file]) do |files|
          post_multipart('/music/upload', { file: files.first, extract_composition_plan: extract_composition_plan })
        end
      end

      def video_to_music(videos:, description: nil, tags: nil, model_id: DEFAULT_MODEL, add_sfx: nil,
                         separate_tracks: false, use_audio_as_reference: nil, output_format: 'mp3_44100_128')
        raise Errors::ValidationError, 'Supply one to ten video files' unless videos.is_a?(Array) && videos.length.between?(1, 10)

        with_uploads(videos) do |files|
          fields = { videos: files, description: description, tags: tags, model_id: model_id,
                     add_sfx: add_sfx, separate_tracks: separate_tracks, use_audio_as_reference: use_audio_as_reference }
          path = "/music/video-to-music?output_format=#{output_format}"
          response = http_client.post_multipart(path, fields.compact, response_type: :binary, with_meta: true)
          music_result(response, separate_tracks ? 'zip' : output_format, description, model_id, nil)
        end
      end

      private

      def reference_chunk(source)
        source = source.transform_keys(&:to_s)
        unless Array(source['negative_ranges']).empty?
          raise Errors::ValidationError, 'Cannot migrate source_from.negative_ranges. Use music_v1 or split the reference into chunks.'
        end

        { 'song_id' => source.fetch('song_id'), 'range' => source.fetch('range') }
      end

      def compose_body(prompt, plan, model_id, duration, instrumental, **options)
        raise Errors::ValidationError, 'Either prompt or composition_plan must be provided' unless prompt || plan
        raise Errors::ValidationError, 'prompt and composition_plan are mutually exclusive' if prompt && plan

        plan = migrate_plan(plan) if plan && model_id != 'music_v1' && (plan.key?('sections') || plan.key?(:sections))
        { prompt: prompt, composition_plan: plan, model_id: model_id, music_length_ms: prompt && duration,
          force_instrumental: prompt && instrumental }.merge(options).compact
      end

      def duration_seconds(body)
        return body[:music_length_ms] / 1000.0 if body[:music_length_ms]

        plan = body[:composition_plan]&.transform_keys(&:to_s)
        chunks = plan && (plan['chunks'] || plan['sections'])
        return if chunks.nil? || chunks.empty?

        durations = chunks.map { |chunk| chunk_duration_ms(chunk) }
        durations.sum / 1000.0 if durations.all?
      end

      def chunk_duration_ms(chunk)
        fields = chunk.transform_keys(&:to_s)
        return fields['duration_ms'] if fields['duration_ms']

        range = fields['range']&.transform_keys(&:to_s)
        range.fetch('end_ms') - range.fetch('start_ms') if range
      end

      def music_result(response, format, text, model_id, seconds)
        headers = response[:headers]
        audio = Objects::Audio.new(data: response[:body], format: format, voice_id: nil, text: text, model_id: model_id,
                                   song_id: headers['song-id'], request_id: headers['request-id'],
                                   character_cost: Integer(headers['character-cost'], exception: false))
        notify_media_usage(audio, text, model_id, seconds, headers)
        audio
      end
    end
  end
end
