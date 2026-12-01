# frozen_string_literal: true

require_relative '../http/realtime_transcription'

module ElevenRb
  module Resources
    class SpeechToText < Base
      def transcribe(file = nil, source_url: nil, model_id: 'scribe_v3', enable_logging: nil, **options)
        raise Errors::ValidationError, 'Provide exactly one of file or source_url' if file.nil? == source_url.nil?

        params = options.merge(model_id: model_id, source_url: source_url).compact
        %i[additional_formats webhook_metadata entity_detection entity_redaction].each do |name|
          params[name] = JSON.generate(params[name]) if params.key?(name)
        end
        path = '/speech-to-text'
        path += "?#{URI.encode_www_form(enable_logging: enable_logging)}" unless enable_logging.nil?
        return post_multipart(path, params) if source_url

        with_uploads([file]) { |files| post_multipart(path, params.merge(file: files.first)) }
      end

      # A session can also be managed explicitly with #close.
      def realtime(model_id: 'scribe_v3_live', **options)
        config = http_client.config
        config.validate!
        session = HTTP::RealtimeTranscription.new(config, options.merge(model_id: model_id))
        return session unless block_given?

        begin
          yield session
        ensure
          session.close
        end
      end
    end
  end
end
