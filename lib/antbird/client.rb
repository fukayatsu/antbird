require 'faraday'
require 'antbird/client/errors'
require 'antbird/client/json_decoder'

module Antbird
  class Client
    def initialize(
      scope: {},
      url: "http://localhost:9200",
      version: nil,
      read_timeout: 5,
      open_timeout: 2,
      write_timeout: nil,
      adapter: ::Faraday.default_adapter,
      &block)

      @read_timeout  = read_timeout
      @open_timeout  = open_timeout
      @write_timeout = write_timeout
      @adapter       = adapter
      @block         = block
      @url           = url

      @scope        = scope.transform_keys(&:to_sym)

      @version = version

      @api_specs = {}
    end
    attr_reader :scope, :url
    attr_reader :read_timeout, :open_timeout, :write_timeout, :adapter
    attr_reader :api_specs, :last_request

    def scoped(new_scope = {})
      Client.new(
        scope: new_scope,
        url: url,
        version: version,
        read_timeout: read_timeout,
        open_timeout: open_timeout,
        write_timeout: write_timeout,
        adapter: adapter,
        &@block
      )
    end

    def request(api_name, api_spec, params, path_params = [:index, :type, :id])
      validate_params(api_spec, params, path_params)

      body   = extract_body(params)
      scopes = extract_scopes(params, path_params)
      forced_method = extract_method(params)

      # Greedy match
      api_path = nil
      api_path_template = nil
      path_methods = nil
      sort_url_paths(api_spec['url']['paths']).each do |path|
        if path.is_a?(Hash)
          path_methods = path['methods']
          path = path['path']
        end

        embeded = path.gsub(/{([a-z_\-}]+)}/) do |match|
          scopes[$1.to_sym] || @scope[$1.to_sym] || match
        end

        unless embeded.include?('{')
          api_path_template = path
          api_path = embeded
          break
        end
      end

      unless api_path
        raise "API path not found: paths: #{api_spec['url']['paths']}, scope: #{@scope}"
      end

      methods = (path_methods || api_spec['methods']).map { |m| m.downcase.to_sym }
      method =
        if forced_method
          forced_method
        elsif methods.include?(:put)
          :put
        elsif methods.include?(:post)
          :post
        else
          methods.first
        end

      timeout_options = extract_timeout_options(params)
      params.reject! { |_, v| v.nil? }

      @last_request = {
        method: method,
        forced_method: forced_method,
        api_path: api_path,
        api_path_template: api_path_template,
        params: params
      }

      response =
        case method
        when :head
          connection.head(api_path) do |req|
            req.params = params unless params.empty?
            apply_timeouts(req, timeout_options)
          end
        when :get
          connection.get(api_path) do |req|
            req.params = params unless params.empty?
            req.body = body if body
            apply_timeouts(req, timeout_options)
          end
        when :put
          connection.put(api_path, body) do |req|
            req.params = params unless params.empty?
            apply_timeouts(req, timeout_options)
          end
        when :post
          connection.post(api_path, body) do |req|
            req.params = params unless params.empty?
            apply_timeouts(req, timeout_options)
          end
        when :delete
          connection.delete(api_path) do |req|
            req.params = params unless params.empty?
            req.body = body if body
            apply_timeouts(req, timeout_options)
          end
        else
          raise ArgumentError, "Unknown HTTP request method: #{method.inspect}"
        end

      if method == :head
        case response.status
        when 200
          return true
        when 404
          return false
        end
      end

      handle_errors!(response)
      response.body
    end

    def extract_method(params)
      params.delete(:method)&.to_sym
    end

    def extract_scopes(params, path_params = [:index, :type, :id])
      scopes = {}
      path_params.each do |s|
        scope = params.delete(s)
        next unless scope
        scopes[s] = scope
      end
      scopes
    end

    def extract_body(params)
      body = params.delete :body
      return if body.nil?

      body =
        case body
        when String
          body
        when Array
          if body.all? { |b| b.is_a?(Hash) }
            body.map { |b| JSON.dump(b) }.join("\n") + "\n"
          else
            body << nil unless body.last.nil?
            body.join "\n"
          end
        else
          JSON.dump(body)
        end

      # Prevent excon from changing the encoding (see https://github.com/github/elastomer-client/issues/138)
      body.freeze
    end

    def connection
      @connection ||= Faraday.new(url) do |conn|
        @block&.call(conn)

        conn.request :json
        conn.response :json, content_type: /\bjson$/, parser_options: { decoder: [JsonDecoder, :parse] }

        conn.options[:timeout]       = read_timeout
        conn.options[:open_timeout]  = open_timeout
        conn.options[:write_timeout] = write_timeout if write_timeout

        conn.adapter adapter
      end
    end

    def version
      return @version if @version

      ensure_version
      @version
    end

    private

    # Builds the per-operation Faraday timeout options from the request params.
    # - http_timeout: overrides read/open/write timeouts all at once. It is
    #   mutually exclusive with read_timeout/open_timeout/write_timeout.
    # - read_timeout: legacy per-operation override (sets Faraday's :timeout).
    # - open_timeout / write_timeout: per-operation overrides for those phases.
    # The granular options may be combined with each other.
    # When none is given, the connection-level defaults are used.
    #
    # The read phase is set via Faraday's :timeout key (consistent with the
    # legacy read_timeout path and the connection-level default); :open_timeout
    # and :write_timeout are set explicitly so http_timeout overrides them even
    # when the connection configures its own defaults.
    def extract_timeout_options(params)
      http_timeout  = params.delete(:http_timeout)
      read_timeout  = params.delete(:read_timeout)
      open_timeout  = params.delete(:open_timeout)
      write_timeout = params.delete(:write_timeout)

      if http_timeout && (read_timeout || open_timeout || write_timeout)
        raise ArgumentError,
          ":http_timeout cannot be combined with :read_timeout, :open_timeout or :write_timeout"
      end

      if http_timeout
        return { timeout: http_timeout, open_timeout: http_timeout, write_timeout: http_timeout }
      end

      options = {}
      options[:timeout]       = read_timeout  if read_timeout
      options[:open_timeout]  = open_timeout  if open_timeout
      options[:write_timeout] = write_timeout if write_timeout
      options
    end

    def apply_timeouts(req, timeout_options)
      timeout_options.each { |key, value| req.options[key] = value }
    end

    # NOTE: stable sort
    def sort_url_paths(url_paths)
      i = 0
      url_paths.sort_by do |path|
        if path.is_a?(Hash)
          [-path['path'].count('{'), (path['deprecated'] ? 1 : 0), i += 1]
        else
          [-path.count('{'), i += 1]
        end
      end
    end

    def handle_errors!(response)
      if response.status >= 500
        raise ServerError, response
      elsif response.body.is_a?(Hash) && response.body.key?("error")
        raise RequestError, response
      end
    end

    SPECIAL_PARAMS = %i[body method http_timeout read_timeout open_timeout write_timeout].freeze

    def validate_params(api_spec, params, path_params)
      if api_spec.dig('body', 'required') && !params.key?(:body)
        raise ArgumentError, 'Body is missing'
      end

      return unless api_spec.key?('params')

      api_params = api_spec['params']
      common = respond_to?(:common_params) ? common_params.fetch('params', {}).keys.map(&:to_sym) : []
      valid_keys = api_params.keys.map(&:to_sym) + path_params + SPECIAL_PARAMS + common

      unknown = params.keys - valid_keys
      unless unknown.empty?
        raise ArgumentError, "Unknown parameters: #{unknown.join(', ')}"
      end

      api_params.each do |name, defn|
        if defn['required'] && !params.key?(name.to_sym)
          raise ArgumentError, "Required parameter missing: #{name}"
        end

        value = params[name.to_sym]
        next if value.nil?

        validate_param_type(name, value, defn['type'])
      end
    end

    def validate_param_type(name, value, type)
      case type
      when 'boolean'
        unless value == true || value == false
          raise ArgumentError, "Parameter '#{name}' must be a boolean"
        end
      when 'number', 'integer', 'int'
        unless value.is_a?(Numeric)
          raise ArgumentError, "Parameter '#{name}' must be a number"
        end
      end
    end

    def ensure_version
      return if @version

      response = connection.get('/')
      unless response.status == 200
        raise Antbird::Client::RequestError.new(response)
      end

      version_hash = response.body.dig('version')
      @version = version_hash['number']
    end

    SUPPORTED_MAJOR_VERSION = 3

    # [[3, 0], [3, 1], ...] built from the generated REST API files.
    SUPPORTED_API_VERSIONS = Dir.glob(File.expand_path('rest_api/rest_api_opensearch_v*.rb', __dir__)).map { |path|
      File.basename(path, '.rb').delete_prefix('rest_api_opensearch_v').split('_').map(&:to_i)
    }.sort.freeze

    # Returns the class version ("3_8") of the REST API to load. When there is
    # no generated API for the server's minor version (e.g. a newer OpenSearch
    # than this gem knows about), falls back to the latest supported version
    # that is not newer than the server.
    def resolve_api_version
      server_version = version.split('.')[0, 2].map(&:to_i)
      api_version = SUPPORTED_API_VERSIONS.reverse_each.find { |v| (v <=> server_version) <= 0 }
      api_version ||= SUPPORTED_API_VERSIONS.first
      api_version.join('_')
    end

    def ensure_api_spec_loaded
      return if api_specs_loaded?

      ensure_version

      major = version.split('.').first.to_i
      unless major == SUPPORTED_MAJOR_VERSION
        raise "Unsupported OpenSearch version: #{version}. Antbird currently supports OpenSearch #{SUPPORTED_MAJOR_VERSION}.x only."
      end

      api_version = resolve_api_version
      require "antbird/rest_api/rest_api_opensearch_v#{api_version}"
      extend Antbird::RestApi.const_get "RestApiOpensearchV#{api_version}"

      @api_specs_loaded = true
    end

    def api_specs_loaded?
      !!@api_specs_loaded
    end

    def method_missing(name, *args, &block)
      return super if api_specs_loaded?

      ensure_api_spec_loaded

      return super unless respond_to?(name)
      __send__(name, *args, &block)
    end
  end
end
