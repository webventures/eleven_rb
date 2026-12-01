# frozen_string_literal: true

require 'httparty'
require 'json'
require 'net/http/post/multipart'
require 'mini_mime'

module ElevenRb
  module HTTP
    # HTTP client for making requests to the ElevenLabs API
    class Client
      include HTTParty

      attr_reader :config

      # Initialize the HTTP client
      #
      # @param config [Configuration] the configuration object
      def initialize(config)
        @config = config
      end

      # Make a GET request
      #
      # @param path [String] the API path
      # @param params [Hash] query parameters
      # @return [Hash, Array] parsed JSON response
      def get(path, params = {})
        request(:get, path, params: params)
      end

      # Make a POST request
      #
      # @param path [String] the API path
      # @param body [Hash] request body
      # @param response_type [Symbol] :json or :binary
      # @param with_meta [Boolean] when true, return `{ body:, headers: }` instead of the body alone
      #   (headers as a Hash of lower-cased String keys to String values)
      # @return [Hash, Array, String] parsed response (or `{ body:, headers: }` with with_meta)
      def post(path, body = {}, response_type: :json, with_meta: false)
        request(:post, path, body: body, response_type: response_type, with_meta: with_meta)
      end

      # Make a DELETE request
      #
      # @param path [String] the API path
      # @return [Hash] parsed JSON response
      def delete(path)
        request(:delete, path)
      end

      # Make a multipart POST request (for file uploads)
      #
      # @param path [String] the API path
      # @param params [Hash] form parameters including files
      # @param response_type [Symbol] :json or :binary
      # @return [Hash, String] parsed JSON or binary response
      def post_multipart(path, params, response_type: :json, with_meta: false, &block)
        request(:post, path, body: params, multipart: true, response_type: response_type,
                             with_meta: with_meta, stream: !block.nil?, &block)
      end

      # Make a streaming POST request
      #
      # @param path [String] the API path
      # @param body [Hash] request body
      # @yield [String] yields each chunk of data
      # @return [void]
      def post_stream(path, body = {}, &block)
        request(:post, path, body: body, stream: true, &block)
      end

      private

      def request(method, path, body: nil, params: nil, response_type: :json, multipart: false, stream: false,
                  attempt: 1, with_meta: false, &block)
        config.validate!
        url = url_for(path)
        start_time = Time.now

        # Trigger before request callback
        config.trigger(:on_request, method: method, path: path, body: sanitize_body_for_logging(body))

        begin
          response = execute_request(method, url, body, params, multipart, stream, &block)
          duration = ((Time.now - start_time) * 1000).round(2)

          # Trigger after response callback
          config.trigger(:on_response, method: method, path: path, response: response, duration: duration)

          return normalize_headers(response) if stream

          build_result(response, response_type, with_meta)
        rescue Errors::RateLimitError => e
          config.trigger(:on_rate_limit, retry_after: e.retry_after, error: e)
          handle_retry(e, method, path, body, params, response_type, multipart, stream, attempt, with_meta, &block)
        rescue Errors::ServerError => e
          handle_retry(e, method, path, body, params, response_type, multipart, stream, attempt, with_meta, &block)
        rescue Errors::Base => e
          config.trigger(:on_error, error: e, method: method, path: path,
                                    context: { body: sanitize_body_for_logging(body) })
          raise
        rescue StandardError => e
          wrapped_error = wrap_error(e)
          config.trigger(:on_error, error: wrapped_error, method: method, path: path,
                                    context: { body: sanitize_body_for_logging(body) })
          raise wrapped_error
        end
      end

      def url_for(path)
        base = config.base_url.delete_suffix('/')
        base = base.sub(%r{/v\d+\z}, '') if path.match?(%r{\A/v\d+/})
        "#{base}#{path}"
      end

      def build_result(response, response_type, with_meta)
        # Return binary data directly
        result = if response_type == :binary && response.success?
                   response.body
                 else
                   handle_response(response)
                 end

        with_meta ? { body: result, headers: normalize_headers(response) } : result
      end

      def execute_request(method, url, body, params, multipart, stream, &block)
        options = build_options(body, params, multipart)
        if stream
          error_body = +''.b
          response = self.class.post(url, options.merge(stream_body: true)) do |fragment|
            if (200..299).cover?(fragment.code)
              block.call(fragment.to_s)
            elsif error_body.bytesize < 65_536
              error_body << fragment.to_s.b.byteslice(0, 65_536 - error_body.bytesize)
            end
          end
          handle_error_response(response, error_body) unless response.success?
          return response
        end

        self.class.public_send(method, url, options)
      end

      def build_options(body, params, multipart)
        options = {
          headers: headers(multipart),
          timeout: config.timeout,
          open_timeout: config.open_timeout
        }

        options[:query] = params if params && !params.empty?

        if multipart
          fields = body.transform_values do |value|
            value.is_a?(Array) ? value.map { |item| multipart_value(item) } : multipart_value(value)
          end
          parts = fields.key?(:additional_formats) ? { additional_formats: { 'Content-Type' => 'application/json' } } : {}
          form = Net::HTTP::Post::Multipart.new('/', fields, parts: parts)
          options[:body_stream] = form.body_stream
          options[:headers]['Content-Type'] = form['Content-Type']
          options[:headers]['Content-Length'] = form['Content-Length']
        elsif body && !body.empty?
          options[:body] = body.to_json
        end

        options
      end

      def headers(multipart = false)
        h = {
          'xi-api-key' => config.api_key,
          'Accept' => 'application/json'
        }
        h['Content-Type'] = 'application/json' unless multipart
        h
      end

      def multipart_value(value)
        return value unless value.respond_to?(:read)

        value.rewind
        path = value.respond_to?(:path) && value.path ? File.basename(value.path) : 'upload.bin'
        filename = path.gsub(/["\r\n]/, '_')
        type = MiniMime.lookup_by_filename(filename)&.content_type || 'application/octet-stream'
        Multipart::Post::UploadIO.new(value, type, filename)
      end

      def handle_response(response)
        return parse_json(response.body) if response.success?

        handle_error_response(response)
      end

      def handle_error_response(response, raw_body = response.body)
        status = response.code
        body = parse_json(raw_body)
        body = { 'message' => body.to_s } unless body.is_a?(Hash)
        message = extract_error_message(body)

        error_class = case status
                      when 400 then Errors::ValidationError
                      when 401 then Errors::AuthenticationError
                      when 403 then Errors::ForbiddenError
                      when 404 then Errors::NotFoundError
                      when 422 then Errors::UnprocessableError
                      when 429 then Errors::RateLimitError
                      when 500..599 then Errors::ServerError
                      else Errors::APIError
                      end

        error_kwargs = {
          http_status: status,
          response_body: body,
          error_code: body['error_code']
        }

        if error_class == Errors::RateLimitError
          retry_after = response.headers['retry-after']&.to_i
          error_kwargs[:retry_after] = retry_after
        end

        raise error_class.new(message, **error_kwargs)
      end

      def handle_retry(error, method, path, body, params, response_type, multipart, stream, attempt, with_meta, &block)
        raise error if attempt > config.max_retries || !config.retry_statuses.include?(error.http_status)

        delay = if error.is_a?(Errors::RateLimitError) && error.retry_after
                  error.retry_after
                else
                  config.retry_delay * attempt
                end

        config.trigger(:on_retry, error: error, attempt: attempt, max_attempts: config.max_retries, delay: delay)

        sleep(delay)

        request(method, path,
                body: body, params: params, response_type: response_type, multipart: multipart, stream: stream,
                attempt: attempt + 1, with_meta: with_meta, &block)
      end

      # Response headers as a plain Hash of lower-cased String keys to String values
      # (HTTParty exposes multi-value arrays; the first value is kept)
      def normalize_headers(response)
        raw = response.headers.respond_to?(:to_hash) ? response.headers.to_hash : response.headers.to_h
        raw.each_with_object({}) do |(key, value), out|
          out[key.to_s.downcase] = value.is_a?(Array) ? value.first : value
        end
      end

      def wrap_error(error)
        case error
        when Timeout::Error, Net::OpenTimeout
          Errors::TimeoutError.new(error.message)
        when SocketError, Errno::ECONNREFUSED, Errno::ECONNRESET
          Errors::ConnectionError.new(error.message)
        else
          Errors::APIError.new(error.message)
        end
      end

      def parse_json(body)
        return {} if body.nil? || body.empty?

        JSON.parse(body)
      rescue JSON::ParserError
        {}
      end

      def extract_error_message(body)
        detail = body['detail']
        case detail
        when Hash
          detail['message'] || detail['status'] || detail.to_s
        when String
          detail
        else
          body['message'] || body['error'] || 'Unknown error'
        end
      end

      def sanitize_body_for_logging(body)
        # Remove any sensitive data or large binary content
        return body.map { |item| sanitize_body_for_logging(item) } if body.is_a?(Array)
        return body.transform_values { |item| sanitize_body_for_logging(item) } if body.is_a?(Hash)
        return '[FILE]' if body.respond_to?(:read)

        body
      end
    end
  end
end
