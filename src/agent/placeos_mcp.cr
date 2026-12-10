require "http/client"
require "json"
require "openssl"

module AISupportAgent
  # A JSON-RPC client for a PlaceOS MCP server (Streamable HTTP), authenticated
  # with an API key. The agent only uses the read side of it: toolbox listings,
  # `call_read_only` and resources/read.
  class PlaceOSMCP
    class Error < Exception
      # the HTTP status when the server answered with one other than 2xx
      getter status : Int32?

      def initialize(message : String, @status : Int32? = nil)
        super(message)
      end
    end

    PROTOCOL_VERSION = "2025-06-18"

    getter url : String

    @session_id : String? = nil
    @initialized = false
    @next_id = 0
    @mutex = Mutex.new

    def initialize(@url : String, @api_key : String, @insecure : Bool = false, @timeout : Time::Span = 60.seconds)
    end

    # Whether the instance has this MCP server. rest-api and staff-api releases
    # before PlaceOS 2.2610.1 answer 404. Any other failure counts as available,
    # so it is reported when a tool runs.
    def available? : Bool
      ensure_initialized
      true
    rescue error : Error
      error.status != 404
    rescue error
      AISupportAgent::Log.debug(exception: error) { "MCP probe of #{@url} failed" }
      true
    end

    # the toolboxes as the server lists them
    def list_toolboxes : String
      tool_text("list_toolboxes", {} of String => JSON::Any)
    end

    # the toolbox's tools that only read data, with compact argument lists
    def read_only_tools(toolbox : String) : String
      text = tool_text("open_toolbox", {"name" => JSON::Any.new(toolbox)})
      listing = JSON.parse(text) rescue return text
      tools = listing["tools"]?.try(&.as_a?) || return text
      String.build do |io|
        io << "Read-only tools in " << toolbox << " (call them with placeos_read):\n"
        tools.each do |tool|
          read_only = tool["proxy"]?.try(&.as_s?) == "call_read_only" || tool["annotations"]?.try(&.["readOnlyHint"]?).try(&.as_bool?) == true
          next unless read_only
          io << "\n- " << tool["name"].as_s << ": " << tool["description"]?.try(&.as_s?).to_s.gsub(/\s+/, " ").strip[0, 300]
          schema = tool["inputSchema"]?
          required = schema.try(&.["required"]?).try(&.as_a?).try(&.map(&.as_s)) || [] of String
          (schema.try(&.["properties"]?).try(&.as_h?) || {} of String => JSON::Any).each do |name, property|
            next if name.in?("ref", "fields", "organisation_id", "authority_id")
            io << "\n    " << name << (required.includes?(name) ? " (required)" : "") << " " << PlaceOSMCP.type_of(property)
            property["description"]?.try(&.as_s?).try { |description| io << ": " << description.gsub(/\s+/, " ").strip[0, 160] }
          end
        end
      end
    end

    # Runs a tool through `call_read_only`; the server refuses any tool that can change data.
    # @returns the tool's text and whether the server marked it an error
    def read(tool : String, arguments : Hash(String, JSON::Any)) : {String, Bool}
      result = call("tools/call", {
        "name"      => JSON::Any.new("call_read_only"),
        "arguments" => JSON::Any.new({"name" => JSON::Any.new(tool), "arguments" => JSON::Any.new(arguments)}),
      })
      {PlaceOSMCP.text_of(result), result["isError"]?.try(&.as_bool?) == true}
    end

    # Reads a placeos:// resource such as a module's state or a log capture.
    def read_resource(uri : String) : String
      result = call("resources/read", {"uri" => JSON::Any.new(uri)})
      contents = result["contents"]?.try(&.as_a?) || [] of JSON::Any
      contents.compact_map { |item| item["text"]?.try(&.as_s?) }.join("\n")
    end

    def self.type_of(property : JSON::Any) : String
      if type = property["type"]?.try(&.as_s?)
        return type
      end
      variants = property["anyOf"]?.try(&.as_a?) || return ""
      variants.compact_map(&.["type"]?.try(&.as_s?)).reject("null").join("|")
    end

    def self.text_of(result : JSON::Any) : String
      content = result["content"]?.try(&.as_a?) || return result.to_json
      content.map do |item|
        case item["type"]?.try(&.as_s?)
        when "text"  then item["text"]?.try(&.as_s?) || ""
        when "image" then "[image #{item["mimeType"]?.try(&.as_s?)}]"
        else              item.to_json
        end
      end.join("\n")
    end

    private def tool_text(name : String, arguments : Hash(String, JSON::Any)) : String
      result = call("tools/call", {"name" => JSON::Any.new(name), "arguments" => JSON::Any.new(arguments)})
      PlaceOSMCP.text_of(result)
    end

    private def call(method : String, params : Hash(String, JSON::Any), timeout : Time::Span? = nil) : JSON::Any
      ensure_initialized
      request(method, params, timeout)
    end

    private def ensure_initialized : Nil
      @mutex.synchronize do
        return if @initialized
        request("initialize", {
          "protocolVersion" => JSON::Any.new(PROTOCOL_VERSION),
          "capabilities"    => JSON::Any.new({} of String => JSON::Any),
          "clientInfo"      => JSON::Any.new({"name" => JSON::Any.new(APP_NAME), "version" => JSON::Any.new(VERSION)}),
        })
        notify("notifications/initialized")
        @initialized = true
      end
    end

    private def request(method : String, params : Hash(String, JSON::Any), timeout : Time::Span? = nil) : JSON::Any
      id = (@next_id += 1)
      body = {jsonrpc: "2.0", id: id, method: method, params: params}.to_json
      response = post(body, timeout)
      raise Error.new("MCP #{method} returned HTTP #{response.status_code}: #{response.body[0, 300]}", response.status_code) unless response.success?
      @session_id ||= response.headers["Mcp-Session-Id"]?
      message = PlaceOSMCP.message_for(response, id) || raise Error.new("MCP #{method} returned no response")
      if error = message["error"]?
        raise Error.new("MCP #{method} failed: #{error["message"]?.try(&.as_s?) || error.to_json}")
      end
      message["result"]? || JSON::Any.new({} of String => JSON::Any)
    end

    private def notify(method : String) : Nil
      post({jsonrpc: "2.0", method: method}.to_json, nil)
    rescue error
      AISupportAgent::Log.debug(exception: error) { "MCP #{method} notification failed" }
    end

    private def post(body : String, timeout : Time::Span?) : HTTP::Client::Response
      uri = URI.parse(@url)
      tls = if uri.scheme == "https"
              context = OpenSSL::SSL::Context::Client.new
              context.verify_mode = OpenSSL::SSL::VerifyMode::NONE if @insecure
              context
            end
      client = HTTP::Client.new(uri, tls: tls)
      client.connect_timeout = 20.seconds
      client.read_timeout = timeout || @timeout
      headers = HTTP::Headers{
        "X-API-Key"    => @api_key,
        "Content-Type" => "application/json",
        "Accept"       => "application/json, text/event-stream",
      }
      @session_id.try { |session| headers["Mcp-Session-Id"] = session }
      client.post(uri.request_target, headers: headers, body: body)
    ensure
      client.try(&.close)
    end

    # The JSON-RPC response with `id` from a JSON or event-stream body.
    def self.message_for(response : HTTP::Client::Response, id : Int32) : JSON::Any?
      body = response.body
      if response.headers["Content-Type"]?.try(&.includes?("text/event-stream"))
        body.each_line do |line|
          next unless line.starts_with?("data:")
          message = JSON.parse(line.lchop("data:").strip) rescue next
          return message if message["id"]?.try(&.as_i?) == id
        end
        nil
      else
        JSON.parse(body)
      end
    end
  end
end
