# frozen_string_literal: true

module ElevenRb
  module Resources
    # Base class for API resources
    class Base
      attr_reader :http_client

      # Initialize resource
      #
      # @param http_client [HTTP::Client]
      def initialize(http_client)
        @http_client = http_client
      end

      private

      # Make a GET request
      #
      # @param path [String]
      # @param params [Hash]
      # @return [Hash, Array]
      def get(path, params = {})
        http_client.get(path, params)
      end

      # Make a POST request
      #
      # @param path [String]
      # @param body [Hash]
      # @param response_type [Symbol]
      # @return [Hash, Array, String]
      def post(path, body = {}, response_type: :json)
        http_client.post(path, body, response_type: response_type)
      end

      # Make a DELETE request
      #
      # @param path [String]
      # @return [Hash]
      def delete(path)
        http_client.delete(path)
      end

      # Make a binary POST request
      #
      # @param path [String]
      # @param body [Hash]
      # @return [String]
      def post_binary(path, body = {})
        http_client.post(path, body, response_type: :binary)
      end

      # Make a JSON POST request and also return the response headers
      #
      # @param path [String]
      # @param body [Hash]
      # @return [Hash] `{ body: Hash, headers: Hash<String, String> }`
      def post_with_meta(path, body = {})
        http_client.post(path, body, response_type: :json, with_meta: true)
      end

      # Make a binary POST request and also return the response headers
      #
      # @param path [String]
      # @param body [Hash]
      # @return [Hash] `{ body: String, headers: Hash<String, String> }`
      def post_binary_with_meta(path, body = {})
        http_client.post(path, body, response_type: :binary, with_meta: true)
      end

      # Make a streaming POST request
      #
      # @param path [String]
      # @param body [Hash]
      # @yield [String] chunk
      def post_stream(path, body = {}, &block)
        http_client.post_stream(path, body, &block)
      end

      # Each JSON line is a complete audio/alignment event. HTTP chunks may split any line.
      def stream_timestamps(path, body, &block)
        buffer = +''.b
        headers = post_stream(path, body) do |chunk|
          buffer << chunk.b
          while (ending = buffer.index("\n"))
            line = buffer.slice!(0, ending + 1)
            block.call(JSON.parse(line)) unless line.strip.empty?
          end
        end
        block.call(JSON.parse(buffer)) unless buffer.strip.empty?
        headers
      rescue JSON::ParserError => e
        raise Errors::APIError, "Invalid timestamp stream: #{e.message}"
      end

      # Make a multipart POST request
      #
      # @param path [String]
      # @param params [Hash]
      # @param response_type [Symbol] :json or :binary
      # @return [Hash, String]
      def post_multipart(path, params, response_type: :json)
        http_client.post_multipart(path, params, response_type: response_type)
      end

      # Nest the file blocks so each path stays open until the multipart request returns.
      def with_uploads(inputs, files = [], &block)
        return yield(files) if files.size == inputs.size

        input = inputs.fetch(files.size)
        return with_uploads(inputs, files + [input], &block) if input.respond_to?(:read)

        raise Errors::ValidationError, "File not found: #{input}" unless File.file?(input)

        File.open(input, 'rb') { |file| with_uploads(inputs, files + [file], &block) }
      end

      def notify_media_usage(audio, text, model_id, seconds, headers)
        # The provider's credit charge depends on the account and endpoint.
        # Preserve the old callback keys and expose the provider's units separately.
        cost_info = {
          character_count: text&.length || 0, voice_id: nil, model_id: model_id,
          estimated_cost: nil, cost_per_character: nil, requested_duration_seconds: seconds,
          credits: Integer(headers['character-cost'], exception: false)
        }
        http_client.config.trigger(:on_audio_generated, audio: audio, voice_id: nil, text: text,
                                                        cost_info: cost_info, request_id: headers['request-id'])
      end

      # Validate presence of a value
      #
      # @param value [Object]
      # @param name [String]
      # @raise [Errors::ValidationError]
      def validate_presence!(value, name)
        return unless value.nil? || (value.respond_to?(:empty?) && value.empty?)

        raise Errors::ValidationError, "#{name} cannot be blank"
      end
    end
  end
end
