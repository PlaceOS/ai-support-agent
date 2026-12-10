require "http/client"
require "json"
require "openssl"
require "uri"

module AISupportAgent
  # A GET-only client for an instance's REST API, used where the rest-api or
  # staff-api predates its MCP server (before PlaceOS 2.2610.1). Paths are held
  # to an allowlist of resources that only read data.
  class PlaceOSRest
    BASES = {"engine" => "/api/engine/v2/", "workplace" => "/api/staff/v1/"}

    ENGINE_RESOURCES = %w(
      systems zones modules drivers settings triggers metadata cluster history repositories alerts alert_dashboards
      users domains authentications edges groups group_users group_zones group_history assets asset_types
      asset_categories signage
    )
    STAFF_RESOURCES = %w(
      bookings events calendars desks guests people spaces tenants assets asset_types asset_categories groups users place
    )
    # path segments whose GET does more than read: proxies to devices or URLs,
    # compiles a driver (repositories/:id/details), fetches from git remotes,
    # hands out credentials or files, or opens a websocket
    DENIED_SEGMENTS = %w(
      camera proxy details download redirect url edit new token resource_token control ai qr_code qr_code.svg qr_code.png
      remote_default_branch remote_branches remote_commits remote_tags invitations
    )
    # PlaceOS ids can contain `~`, e.g. mod-GH~ZV4Iyl_
    SEGMENT         = /\A[A-Za-z0-9_.@:+~\-]+\z/
    MAX_BODY_BYTES  = 1_000_000
    DEFAULT_LIMIT   = "50"
    MAX_LOG_SECONDS = 30

    getter uri : String

    def initialize(@uri : String, @api_key : String, @insecure : Bool = false, @timeout : Time::Span = 60.seconds)
    end

    # GETs `path` under the server's base.
    # @param server engine (rest-api) or workplace (staff-api)
    # @param path relative to the base, e.g. `systems/sys-123/settings`; it may carry a query string
    # @returns the HTTP status, the X-Total-Count header when the API sends one, and the body
    def get(server : String, path : String, query : Hash(String, JSON::Any) = {} of String => JSON::Any) : {Int32, String?, String}
      target, params = PlaceOSRest.request_target(server, path, query)
      fetch(target, params["seconds"]?.try(&.to_i?) || 0)
    end

    # Builds the request target for `path`, refusing anything outside the allowlist.
    # @returns the path with its encoded query, and the query parameters
    def self.request_target(server : String, path : String, query : Hash(String, JSON::Any)) : {String, URI::Params}
      base = BASES[server]? || raise ArgumentError.new("server is engine or workplace")
      raw_path, _, raw_query = path.strip.partition('?')
      relative = raw_path.strip('/').lchop(base.strip('/')).strip('/')
      segments = relative.split('/')
      resources = server == "engine" ? ENGINE_RESOURCES : STAFF_RESOURCES
      unless segments.all?(&.matches?(SEGMENT)) && segments.none?(&.in?(".", ".."))
        raise ArgumentError.new("the path can only hold plain segments such as systems/sys-123/settings")
      end
      unless resources.includes?(segments.first)
        raise ArgumentError.new("#{segments.first.inspect} is not readable here; #{server} paths start with one of #{resources.join(", ")}")
      end
      if denied = segments.find(&.in?(DENIED_SEGMENTS))
        raise ArgumentError.new("#{denied.inspect} routes do more than read data and are not available")
      end

      params = URI::Params.parse(raw_query)
      query.each { |name, value| params[name] = PlaceOSRest.param(value) }
      params["limit"] = DEFAULT_LIMIT if segments.size == 1 && !params.has_key?("limit")
      if segments.size == 3 && segments[0] == "modules" && segments[2] == "logs"
        params["seconds"] = (params["seconds"]?.try(&.to_i?) || 15).clamp(1, MAX_LOG_SECONDS).to_s
      end

      target = base + segments.map { |segment| URI.encode_path_segment(segment) }.join('/')
      target += "?#{params}" unless params.empty?
      {target, params}
    end

    def self.param(value : JSON::Any) : String
      case raw = value.raw
      when String then raw
      when Array  then raw.map { |item| PlaceOSRest.param(item) }.join(',')
      when Nil    then ""
      else             value.to_json
      end
    end

    private def fetch(target : String, seconds : Int32) : {Int32, String?, String}
      base = URI.parse(@uri)
      tls = if base.scheme == "https"
              context = OpenSSL::SSL::Context::Client.new
              context.verify_mode = OpenSSL::SSL::VerifyMode::NONE if @insecure
              context
            end
      client = HTTP::Client.new(base, tls: tls)
      client.connect_timeout = 20.seconds
      client.read_timeout = @timeout + seconds.seconds
      headers = HTTP::Headers{"X-API-Key" => @api_key, "Accept" => "application/json"}
      client.get(target, headers: headers) do |response|
        io = response.body_io? || IO::Memory.new(response.body)
        body = Bytes.new(MAX_BODY_BYTES)
        read = 0
        while read < MAX_BODY_BYTES && (count = io.read(body[read..])) > 0
          read += count
        end
        text = String.new(body[0, read])
        text += "\n…[the response was longer than #{MAX_BODY_BYTES} bytes and was cut]" if read == MAX_BODY_BYTES
        {response.status_code, response.headers["X-Total-Count"]?, text}
      end
    ensure
      client.try(&.close)
    end
  end
end
