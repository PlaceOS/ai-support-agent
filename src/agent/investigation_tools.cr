require "http/client"
require "json"

module AISupportAgent
  # One tool call the investigation made, for the audit trail on the incident.
  struct ToolTrailEntry
    include JSON::Serializable

    getter tool : String
    getter arguments : String
    getter ok : Bool
    getter result_chars : Int32
    getter seconds : Float64 = 0.0

    def initialize(@tool : String, @arguments : String, @ok : Bool, @result_chars : Int32, @seconds : Float64 = 0.0)
    end
  end

  # The tools the investigating model can call. PlaceOS access goes through the
  # instance's MCP servers with `call_read_only` only, or, where a server predates
  # MCP, through GET requests on an allowlist of its REST resources. The service
  # desk and the PlaceOS source code are read directly.
  class InvestigationTools
    MAX_RESULT_CHARS = 16_000
    MAX_LOG_SECONDS  =     30
    SOURCE_OWNERS    = %w(placeos place-labs)
    SUBMIT           = "submit_findings"
    SUPPORT_KEY      = /\ASD-\d+\z/

    getter trail = [] of ToolTrailEntry

    @engine : PlaceOSMCP? = nil
    @workplace : PlaceOSMCP? = nil
    @rest : PlaceOSRest? = nil
    @mcp : {Bool, Bool}? = nil
    @use_mcp = true
    @trees = {} of String => Array(String)

    # @param reference the ticket under investigation, left out of history searches
    # @param as_of on a replay, the time the ticket was raised: later tickets are hidden
    def initialize(@environment : PlaceEnvironment?, @jira : JiraClient?, @reference : String? = nil, @as_of : Time? = nil, @github_token : String? = GITHUB_TOKEN)
      if environment = @environment
        @engine = environment.engine_mcp
        @workplace = environment.workplace_mcp
        @rest = environment.rest
        @use_mcp = environment.mcp?
      end
    end

    def placeos? : Bool
      !@engine.nil?
    end

    # which of the engine and workplace servers have MCP, probed once
    private def mcp : {Bool, Bool}
      @mcp ||= @use_mcp ? {@engine.try(&.available?) || false, @workplace.try(&.available?) || false} : {false, false}
    end

    # the servers read through placeos_get instead of MCP
    private def rest_servers : Array(String)
      return [] of String unless placeos?
      engine, workplace = mcp
      servers = [] of String
      servers << "engine" unless engine
      servers << "workplace" unless workplace
      servers
    end

    private def mcp_servers : Array(String)
      return [] of String unless placeos?
      %w(engine workplace) - rest_servers
    end

    # How the instance is read, for the opening message; nil without access.
    def access_note : String?
      return nil unless placeos?
      rest = rest_servers
      return "through its MCP servers" if rest.empty?
      return "through its REST API with placeos_get" + (@use_mcp ? ": its release predates the PlaceOS MCP servers" : "") if rest.size == 2
      "through the #{mcp_servers.first} MCP server, and the #{rest.first} REST API with placeos_get (no MCP server there)"
    end

    def specs : Array(ToolSpec)
      tools = [] of ToolSpec
      unless (servers = mcp_servers).empty?
        enum_json = servers.to_json
        tools << tool("placeos_toolboxes", "Lists the toolboxes of a PlaceOS MCP server. server is engine (systems/rooms, zones, modules, drivers, settings, triggers, cluster, repositories, users, signage, history) or workplace (staff API: bookings, calendar events, room mailboxes, tenants and their booking limits, staff directory, visitors).",
          %({"type":"object","properties":{"server":{"type":"string","enum":#{enum_json}}},"required":["server"]}))
        tools << tool("placeos_tools", "Lists the read-only tools in one toolbox with their arguments.",
          %({"type":"object","properties":{"server":{"type":"string","enum":#{enum_json}},"toolbox":{"type":"string"}},"required":["server","toolbox"]}))
        tools << tool("placeos_read", "Runs one read-only PlaceOS tool, named as placeos_tools lists it, with its arguments. List tools take q (search text), limit and offset. Times are unix epoch seconds.",
          %({"type":"object","properties":{"server":{"type":"string","enum":#{enum_json}},"tool":{"type":"string"},"arguments":{"type":"object"}},"required":["server","tool"]}))
        if servers.includes?("engine")
          tools << tool("placeos_resource", "Reads a PlaceOS resource: placeos://modules/{id}/state (all status values of a module), placeos://modules/{id}/state/{key}, placeos://systems/{sys_id}/{module_slug}/{key}, or placeos://modules/{id}/logs?seconds=20&level=debug (captures the module's live debug output for up to #{MAX_LOG_SECONDS} seconds; it shows only what happens during the capture).",
            %({"type":"object","properties":{"uri":{"type":"string"}},"required":["uri"]}))
        end
      end
      unless (servers = rest_servers).empty?
        tools << tool("placeos_get", "Reads the PlaceOS REST API with a GET request, for a server without MCP. server engine is rest-api (/api/engine/v2), workplace is staff-api (/api/staff/v1). path is relative to that base and may carry a query string, e.g. systems?q=10.02, systems/sys-123/settings, modules/mod-123/state. Lists take q, limit and offset; times are unix epoch seconds. The result starts with the HTTP status and, for lists, the total count.",
          %({"type":"object","properties":{"server":{"type":"string","enum":#{servers.to_json}},"path":{"type":"string"},"query":{"type":"object","description":"extra query parameters; arrays are joined with commas"}},"required":["server","path"]}))
      end
      if @jira
        tools << tool("support_history", "Searches resolved PlaceOS service desk tickets with Jira text search and returns each one's summary, customer, resolution, Root cause and the last staff replies. Use it for precedent: the same customer, the same symptom, the same integration.",
          %({"type":"object","properties":{"text":{"type":"string","description":"words to search for, e.g. 'recurring bookings dropping'"},"organisation":{"type":"string","description":"limit to one service desk organisation, e.g. Baker McKenzie"},"limit":{"type":"integer","description":"at most 10, default 6"}},"required":["text"]}))
        tools << tool("support_ticket", "Reads one service desk ticket in full: description and every comment.",
          %({"type":"object","properties":{"reference":{"type":"string","description":"e.g. SD-8387"}},"required":["reference"]}))
      end
      tools << tool("source_files", "Lists files in a public PlaceOS GitHub repository whose path contains some text. Useful repositories: PlaceOS/drivers (device and integration drivers, drivers/place/*.cr), PlaceOS/user-interfaces (Workplace, Concierge, booking panel and signage apps, apps/* and libs/*), PlaceOS/staff-api, PlaceOS/rest-api, PlaceOS/core, PlaceOS/models, PlaceOS/placeos-docs.",
        %({"type":"object","properties":{"repo":{"type":"string","description":"owner/name"},"path_contains":{"type":"string"},"ref":{"type":"string","description":"branch, tag or commit; default branch when omitted"}},"required":["repo","path_contains"]}))
      tools << tool("source_file", "Reads a file from a public PlaceOS GitHub repository, with line numbers.",
        %({"type":"object","properties":{"repo":{"type":"string"},"path":{"type":"string"},"ref":{"type":"string"},"start_line":{"type":"integer"},"max_lines":{"type":"integer","description":"default 400"}},"required":["repo","path"]}))
      tools << ToolSpec.new(SUBMIT, InvestigationFindings::TOOL_DESCRIPTION, InvestigationFindings::SCHEMA)
      tools
    end

    # Runs one call. Errors are returned to the model, never raised.
    def run(call : ToolCall) : ToolOutput
      started = Time.instant
      text, ok = begin
        dispatch(call.name, call.input)
      rescue error
        {"#{error.class.name.split("::").last}: #{error.message}", false}
      end
      seconds = (Time.instant - started).total_seconds.round(2)
      arguments = InvestigationTools.describe(call.input)
      AISupportAgent::Log.info { "#{@reference} #{call.name} #{arguments} #{ok ? "ok" : "failed"} #{text.size} chars #{seconds}s" }
      @trail << ToolTrailEntry.new(call.name, arguments, ok, text.size, seconds)
      ToolOutput.new(call.id, InvestigationTools.clip(InvestigationTools.mask_secrets(text)), !ok)
    end

    # names of settings, fields and headers whose values are credentials
    SECRET_NAME = /(?:\A|_)(?:pass(?:word|wd|phrase)?|pwd|secret|token|credentials?|api_?key|private_?key|access_?key|account_?key|shared_?access_?key|psk|pin|key|authori[sz]ation|bearer|cookie|connection_?string|sas)(?:\z|_)/i
    # names that mention a credential but hold something else, such as token_url
    NOT_SECRET = /(?:url|uri|endpoint|expiry|expires(?:_at)?|type|ttl|lifetime|header|_id|_name|_index|_count)\z/i

    # `key: value` or `key = value` at the start of a line, also as a list item
    SECRET_LINE = /(?m)^(\s*(?:-\s+)?["']?([\w.\- ]+?)["']?\s*[:=]\s*)(\S.*)$/
    # `"key": "value"` anywhere in text
    SECRET_PAIR = /"([^"\\]{1,60})"\s*:\s*"((?:[^"\\]|\\.)*)"/
    # `Key=value;` in connection strings
    SECRET_ASSIGNMENT = /\b(AccountKey|SharedAccessKey|SharedAccessSignature|Password|Pwd|sig)=([^;&\s"]+)/i
    BEARER            = /\b(Bearer|Basic)\s+[A-Za-z0-9._~+\/=-]{8,}/

    # Replaces credential values in text with a note of whether one is set.
    # JSON is walked by key; every string, and text that is not JSON, is also
    # scanned for `key: value` lines, `"key": "value"` pairs, connection string
    # credentials and authorization headers.
    def self.mask_secrets(text : String) : String
      if text.starts_with?('{') || text.starts_with?('[')
        if parsed = (JSON.parse(text) rescue nil)
          return mask_json(parsed).to_json
        end
      end
      mask_text(text)
    end

    private def self.mask_json(value : JSON::Any, name : String? = nil) : JSON::Any
      if name && secret_name?(name)
        return JSON::Any.new(hidden(value))
      end
      case raw = value.raw
      when Hash
        JSON::Any.new(raw.to_h { |key, child| {key, mask_json(child, key)} })
      when Array
        JSON::Any.new(raw.map { |child| mask_json(child) })
      when String
        JSON::Any.new(mask_text(raw))
      else
        value
      end
    end

    def self.mask_text(text : String) : String
      masked = text.gsub(SECRET_PAIR) do |pair|
        match = SECRET_PAIR.match(pair).not_nil!
        secret_name?(match[1]) ? %("#{match[1]}": "[hidden: #{match[2].size} characters]") : pair
      end
      masked = masked.gsub(SECRET_LINE) do |line|
        match = SECRET_LINE.match(line).not_nil!
        secret_name?(match[2]) ? "#{match[1]}[hidden: #{match[3].strip.size} characters]" : line
      end
      masked = masked.gsub(SECRET_ASSIGNMENT) { |_, match| "#{match[1]}=[hidden]" }
      masked.gsub(BEARER) { |_, match| "#{match[1]} [hidden]" }
    end

    private def self.secret_name?(name : String) : Bool
      normalised = name.strip.gsub(/[\s\-.]+/, "_").underscore
      SECRET_NAME.matches?(normalised) && !NOT_SECRET.matches?(normalised)
    end

    private def self.hidden(value : JSON::Any) : String
      case raw = value.raw
      when Nil    then "[not set]"
      when String then raw.empty? ? "[empty]" : "[hidden: #{raw.size} characters]"
      else             "[hidden]"
      end
    end

    private def dispatch(name : String, input : JSON::Any) : {String, Bool}
      case name
      when "placeos_toolboxes"
        {server(input).list_toolboxes, true}
      when "placeos_tools"
        {server(input).read_only_tools(string(input, "toolbox")), true}
      when "placeos_read"
        arguments = input["arguments"]?.try(&.as_h?) || {} of String => JSON::Any
        text, error = server(input).read(string(input, "tool"), arguments)
        {text, !error}
      when "placeos_resource"
        raise ArgumentError.new("the engine MCP server is not available on this instance; use placeos_get") unless mcp_servers.includes?("engine")
        uri = InvestigationTools.bounded_resource(string(input, "uri"))
        {(@engine || raise ArgumentError.new("no PlaceOS access")).read_resource(uri), true}
      when "placeos_get"
        server = string(input, "server")
        raise ArgumentError.new("the #{server} server is read through its MCP tools") unless rest_servers.includes?(server)
        query = input["query"]?.try(&.as_h?) || {} of String => JSON::Any
        status, total, body = (@rest || raise ArgumentError.new("no PlaceOS access")).get(server, string(input, "path"), query)
        heading = total ? "HTTP #{status} (total #{total})" : "HTTP #{status}"
        {"#{heading}\n#{InvestigationTools.mask_secrets(body)}", (200..299).includes?(status)}
      when "support_history"
        {support_history(input), true}
      when "support_ticket"
        {support_ticket(string(input, "reference")), true}
      when "source_files"
        {source_files(string(input, "repo"), string(input, "path_contains"), optional(input, "ref")), true}
      when "source_file"
        {source_file(input), true}
      else
        {"Unknown tool #{name}", false}
      end
    end

    private def server(input : JSON::Any) : PlaceOSMCP
      name = string(input, "server")
      raise ArgumentError.new("the #{name} server has no MCP on this instance; use placeos_get") if rest_servers.includes?(name)
      client = name == "workplace" ? @workplace : @engine
      client || raise ArgumentError.new("this ticket's PlaceOS instance is not accessible")
    end

    # Only placeos:// resources, and log captures held to `MAX_LOG_SECONDS`.
    def self.bounded_resource(uri : String) : String
      raise ArgumentError.new("only placeos:// resources can be read") unless uri.starts_with?("placeos://")
      return uri unless uri.matches?(/\/logs(?:\?|$)/)
      parsed = URI.parse(uri)
      params = parsed.query_params
      seconds = params["seconds"]?.try(&.to_i?) || 15
      params["seconds"] = seconds.clamp(1, MAX_LOG_SECONDS).to_s
      parsed.query = params.to_s
      parsed.to_s
    end

    private def support_history(input : JSON::Any) : String
      jira = @jira.not_nil!
      text = string(input, "text").gsub(/["\\]/, " ").strip
      limit = (input["limit"]?.try(&.as_i?) || 6).clamp(1, 10)
      jql = String.build do |io|
        io << %(project = SD AND statusCategory = Done AND text ~ ") << text << '"'
        if organisation = optional(input, "organisation").try(&.gsub(/["\\]/, " ").strip.presence)
          io << %( AND Organizations = ") << organisation << '"'
        end
        @reference.try { |reference| io << %( AND key != ") << reference << '"' if reference.matches?(SUPPORT_KEY) }
        @as_of.try { |time| io << %( AND created < ") << time.to_utc.to_s("%Y/%m/%d %H:%M") << '"' }
        io << " ORDER BY created DESC"
      end
      issues = jira.search(jql, %w(summary created resolution customfield_10002 customfield_10035 comment reporter), limit)
      return "No resolved tickets match #{text.inspect}." if issues.empty?
      String.build do |io|
        issues.each do |issue|
          fields = issue["fields"]
          io << issue["key"].as_s << " (" << fields["created"]?.try(&.as_s?).try(&.[0, 10]) << ") "
          io << fields["summary"]?.try(&.as_s?) << '\n'
          organisations = fields["customfield_10002"]?.try(&.as_a?).try(&.compact_map(&.["name"]?.try(&.as_s?))) || [] of String
          io << "  customer: " << (organisations.empty? ? "-" : organisations.join(", "))
          io << "; resolution: " << (fields["resolution"]?.try(&.["name"]?).try(&.as_s?) || "-") << '\n'
          if root = SupportTicket.jira_text(fields["customfield_10035"]?)
            io << "  root cause: " << root.gsub(/\s+/, " ")[0, 600] << '\n'
          end
          reporter = fields["reporter"]?.try(&.["displayName"]?).try(&.as_s?)
          comments = fields["comment"]?.try(&.["comments"]?).try(&.as_a?) || [] of JSON::Any
          staff = comments.reject { |comment| comment["author"]?.try(&.["displayName"]?).try(&.as_s?) == reporter }
          staff.last(2).each do |comment|
            body = SupportTicket.jira_text(comment["body"]?).to_s.gsub(/\s+/, " ")
            io << "  " << (comment["author"]?.try(&.["displayName"]?).try(&.as_s?) || "staff") << ": " << body[0, 500] << '\n'
          end
        end
      end
    end

    private def support_ticket(reference : String) : String
      raise ArgumentError.new("only service desk tickets (SD-n) can be read") unless reference.matches?(SUPPORT_KEY)
      if as_of = @as_of
        raise ArgumentError.new("this is a replay: the ticket under investigation is shown as it was raised") if reference == @reference
      end
      ticket = SupportTicket.from_jira(@jira.not_nil!.issue(reference))
      if (as_of = @as_of) && (created = ticket.created_at) && created > as_of
        raise ArgumentError.new("#{reference} was raised after this ticket")
      end
      String.build do |io|
        io << ticket.reference << ": " << ticket.summary << '\n'
        io << "customer: " << (ticket.organisation || "-") << "; status: " << ticket.status << "; created: " << ticket.created_at << '\n'
        io << (ticket.description || "")[0, 5000] << '\n'
        ticket.comments.last(12).each do |comment|
          io << '\n' << (comment.author || "comment") << (comment.public? ? "" : " (internal)") << ": " << comment.body[0, 1200] << '\n'
        end
      end
    end

    private def source_files(repo : String, contains : String, ref : String?) : String
      check_repo(repo)
      key = "#{repo}@#{ref}"
      paths = @trees[key]? || begin
        response = github("https://api.github.com/repos/#{repo}/git/trees/#{URI.encode_path_segment(ref || "HEAD")}?recursive=1")
        tree = JSON.parse(response)["tree"]?.try(&.as_a?) || [] of JSON::Any
        @trees[key] = tree.compact_map { |item| item["path"].as_s if item["type"]?.try(&.as_s?) == "blob" }
      end
      needle = contains.downcase
      matches = paths.select(&.downcase.includes?(needle))
      return "No files in #{repo} have #{contains.inspect} in their path." if matches.empty?
      "#{matches.size} files:\n" + matches.first(80).join('\n') + (matches.size > 80 ? "\n…narrow the search" : "")
    end

    private def source_file(input : JSON::Any) : String
      repo = string(input, "repo")
      check_repo(repo)
      path = string(input, "path").lchop('/')
      ref = optional(input, "ref") || "HEAD"
      raise ArgumentError.new("the path and ref cannot contain ..") if path.split('/').includes?("..") || ref.includes?("..")
      encoded = path.split('/').map { |segment| URI.encode_path_segment(segment) }.join('/')
      body = github("https://raw.githubusercontent.com/#{repo}/#{URI.encode_path_segment(ref)}/#{encoded}")
      lines = body.lines
      start = (input["start_line"]?.try(&.as_i?) || 1).clamp(1, {lines.size, 1}.max)
      count = (input["max_lines"]?.try(&.as_i?) || 400).clamp(1, 800)
      window = lines[start - 1, count]? || [] of String
      String.build do |io|
        io << repo << '/' << path << " lines " << start << '-' << (start + window.size - 1) << " of " << lines.size << '\n'
        window.each_with_index { |line, index| io << (start + index) << ": " << line << '\n' }
      end
    end

    private def check_repo(repo : String) : Nil
      owner = repo.split('/', 2).first.downcase
      raise ArgumentError.new("only PlaceOS repositories can be read") unless SOURCE_OWNERS.includes?(owner) && repo.matches?(/\A[\w.-]+\/[\w.-]+\z/)
    end

    MAX_SOURCE_BYTES = 4_000_000

    private def github(url : String) : String
      uri = URI.parse(url)
      headers = HTTP::Headers{"User-Agent" => APP_NAME, "Accept" => "application/vnd.github+json"}
      @github_token.try { |token| headers["Authorization"] = "Bearer #{token}" }
      client = HTTP::Client.new(uri)
      client.connect_timeout = 15.seconds
      client.read_timeout = 30.seconds
      response = client.get(uri.request_target, headers: headers)
      raise ArgumentError.new("GitHub returned HTTP #{response.status_code} for #{url}") unless response.success?
      raise ArgumentError.new("the file is too large to read") if response.body.bytesize > MAX_SOURCE_BYTES
      response.body
    ensure
      client.try(&.close)
    end

    private def string(input : JSON::Any, name : String) : String
      input[name]?.try(&.as_s?).try(&.strip.presence) || raise ArgumentError.new("#{name} is required")
    end

    private def optional(input : JSON::Any, name : String) : String?
      input[name]?.try(&.as_s?).try(&.strip.presence)
    end

    private def tool(name : String, description : String, schema : String) : ToolSpec
      ToolSpec.new(name, description, JSON.parse(schema))
    end

    def self.clip(text : String) : String
      return text if text.size <= MAX_RESULT_CHARS
      text[0, MAX_RESULT_CHARS] + "\n…[#{text.size - MAX_RESULT_CHARS} more characters cut; narrow the query, use limit or q]"
    end

    # a short readable form of a call's arguments for the trail
    def self.describe(input : JSON::Any) : String
      input.to_json[0, 240]
    end
  end
end
