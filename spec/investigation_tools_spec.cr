require "./helper"

module AISupportAgent
  MCP_SPEC_URL = "http://placeos.test/api/engine/v2/mcp"

  # Answers MCP requests with `reply`, recording every JSON-RPC request.
  def self.stub_mcp(url : String, requests : Array(JSON::Any), &reply : JSON::Any -> JSON::Any?) : Nil
    WebMock.stub(:post, url).to_return do |request|
      message = JSON.parse(request.body.not_nil!.gets_to_end)
      message.as_h["x-api-key"] = JSON::Any.new(request.headers["X-API-Key"]? || "")
      message.as_h["session"] = JSON::Any.new(request.headers["Mcp-Session-Id"]? || "")
      requests << message
      headers = HTTP::Headers{"Content-Type" => "application/json", "Mcp-Session-Id" => "session-1"}
      if message["id"]?.nil?
        HTTP::Client::Response.new(202, body: "", headers: headers)
      elsif result = reply.call(message)
        HTTP::Client::Response.new(200, body: {jsonrpc: "2.0", id: message["id"], result: result}.to_json, headers: headers)
      else
        HTTP::Client::Response.new(200, body: {jsonrpc: "2.0", id: message["id"], error: {code: -32602, message: "nope"}}.to_json, headers: headers)
      end
    end
  end

  def self.mcp_text(text : String) : JSON::Any
    JSON.parse({content: [{type: "text", text: text}]}.to_json)
  end

  describe PlaceOSMCP do
    it "initialises once, then runs tools through call_read_only with the API key and session" do
      requests = [] of JSON::Any
      AISupportAgent.stub_mcp(MCP_SPEC_URL, requests) do |message|
        case message["method"]
        when "initialize" then JSON.parse({protocolVersion: "2025-06-18", capabilities: {} of String => String}.to_json)
        when "tools/call" then AISupportAgent.mcp_text(%([{"id":"sys-1","name":"Room 10.02"}]))
        end
      end
      mcp = PlaceOSMCP.new(MCP_SPEC_URL, "key.secret")

      text, error = mcp.read("systems_index", {"q" => JSON::Any.new("10.02")})
      mcp.read("systems_show", {"sys_id" => JSON::Any.new("sys-1")})

      error.should be_false
      text.should contain "Room 10.02"
      requests.map(&.["method"].as_s).should eq ["initialize", "notifications/initialized", "tools/call", "tools/call"]
      call = requests[2]
      call["params"]["name"].should eq "call_read_only"
      call["params"]["arguments"]["name"].should eq "systems_index"
      call["params"]["arguments"]["arguments"]["q"].should eq "10.02"
      call["x-api-key"].should eq "key.secret"
      requests[3]["session"].should eq "session-1"
    end

    it "lists only the read-only tools of a toolbox, with their arguments" do
      listing = {tools: [
        {name: "modules_index", description: "list modules", proxy: "call_read_only", inputSchema: {type: "object", properties: {q: {type: "string", description: "search"}, organisation_id: {type: "string"}}}},
        {name: "modules_stop", description: "Stops a module", proxy: "call_tool", inputSchema: {type: "object", required: ["id"], properties: {id: {type: "string"}}}},
        {name: "modules_logs", description: "Captures logs", annotations: {readOnlyHint: true}, inputSchema: {type: "object", required: ["id"], properties: {id: {type: "string"}, seconds: {anyOf: [{type: "integer"}, {type: "null"}]}}}},
      ]}
      AISupportAgent.stub_mcp(MCP_SPEC_URL, [] of JSON::Any) do |message|
        message["method"] == "initialize" ? JSON.parse("{}") : AISupportAgent.mcp_text(listing.to_json)
      end

      text = PlaceOSMCP.new(MCP_SPEC_URL, "k").read_only_tools("modules")

      text.should contain "- modules_index: list modules"
      text.should contain "q string: search"
      text.should contain "- modules_logs"
      text.should contain "id (required) string"
      text.should contain "seconds integer"
      text.should_not contain "modules_stop"
      text.should_not contain "organisation_id"
    end

    it "reads an event-stream answer and raises on an RPC error" do
      WebMock.stub(:post, MCP_SPEC_URL).to_return do |request|
        message = JSON.parse(request.body.not_nil!.gets_to_end)
        if message["method"] == "initialize"
          HTTP::Client::Response.new(200, body: {jsonrpc: "2.0", id: message["id"], result: {} of String => String}.to_json, headers: HTTP::Headers{"Content-Type" => "application/json"})
        elsif message["id"]?.nil?
          HTTP::Client::Response.new(202, body: "")
        elsif message["method"] == "resources/read"
          stream = "event: message\ndata: #{({jsonrpc: "2.0", id: message["id"], result: {contents: [{uri: "placeos://modules/mod-1/state", text: %({"connected":"false"})}]}}).to_json}\n\n"
          HTTP::Client::Response.new(200, body: stream, headers: HTTP::Headers{"Content-Type" => "text/event-stream"})
        else
          HTTP::Client::Response.new(200, body: {jsonrpc: "2.0", id: message["id"], error: {code: -32602, message: "Unknown toolbox"}}.to_json, headers: HTTP::Headers{"Content-Type" => "application/json"})
        end
      end
      mcp = PlaceOSMCP.new(MCP_SPEC_URL, "k")

      mcp.read_resource("placeos://modules/mod-1/state").should eq %({"connected":"false"})
      expect_raises(PlaceOSMCP::Error, /Unknown toolbox/) { mcp.list_toolboxes }
    end
  end

  describe InvestigationTools do
    jira = JiraClient.new("http://jira.test", "agent@example.test", "token")

    it "offers the PlaceOS tools only with access, and always the submit tool" do
      environment = PlaceEnvironment.new(name: "spec", uri: "http://placeos.test", api_secret: "k.s")
      with_access = InvestigationTools.new(environment, jira).specs.map(&.name)
      with_access.should contain "placeos_read"
      with_access.should contain "support_history"
      with_access.last.should eq "submit_findings"

      without = InvestigationTools.new(nil, nil).specs.map(&.name)
      without.should_not contain "placeos_read"
      without.should_not contain "support_history"
      without.should eq ["source_files", "source_file", "submit_findings"]
    end

    it "searches resolved tickets, leaving out the ticket itself and, on a replay, later ones" do
      query = nil.as(String?)
      WebMock.stub(:get, /jira\.test\/rest\/api\/3\/search\/jql/).to_return do |request|
        query = URI.decode_www_form(request.query.not_nil!)
        HTTP::Client::Response.new(200, body: {issues: [{key: "SD-8387", fields: {
          summary: "Recurring Room Bookings Dropping", created: "2025-03-01T10:00:00.000+1100",
          resolution: {name: "Resolved"}, customfield_10002: [{name: "Baker McKenzie"}], customfield_10035: "Room mailbox was not processing external invites",
          reporter: {displayName: "Rafiel"},
          comment: {comments: [
            {author: {displayName: "Rafiel"}, body: "Still broken"},
            {author: {displayName: "Kester"}, body: "We changed the mailbox processing rule and it works now."},
          ]},
        }}]}.to_json)
      end
      tools = InvestigationTools.new(nil, jira, "SD-9383", Time.utc(2026, 11, 20, 12, 40))

      output = tools.run(ToolCall.new("c1", "support_history", JSON.parse(%({"text":"bookings \\"dropping\\"","organisation":"Baker McKenzie"}))))

      output.error.should be_false
      jql = query.not_nil!
      jql.should contain %(text ~ "bookings  dropping")
      jql.should contain %(Organizations = "Baker McKenzie")
      jql.should contain %(key != "SD-9383")
      jql.should contain %(created < "2026/11/20 12:40")
      output.content.should contain "SD-8387"
      output.content.should contain "root cause: Room mailbox was not processing external invites"
      output.content.should contain "Kester: We changed the mailbox processing rule"
      output.content.should_not contain "Rafiel: Still broken"
      tools.trail.first.tool.should eq "support_history"
    end

    it "refuses the ticket itself on a replay and reports errors to the model instead of raising" do
      tools = InvestigationTools.new(nil, jira, "SD-9383", Time.utc(2026, 11, 20))

      refused = tools.run(ToolCall.new("c1", "support_ticket", JSON.parse(%({"reference":"SD-9383"}))))
      refused.error.should be_true
      refused.content.should contain "replay"

      bad = tools.run(ToolCall.new("c2", "source_file", JSON.parse(%({"repo":"someone/else","path":"x.cr"}))))
      bad.error.should be_true
      bad.content.should contain "only PlaceOS repositories"
      tools.trail.map(&.ok).should eq [false, false]
    end

    it "reads PlaceOS source with line numbers, treating an empty ref as the default branch" do
      WebMock.stub(:get, "https://raw.githubusercontent.com/PlaceOS/drivers/HEAD/drivers/place/bookings.cr")
        .to_return(body: (1..10).map { |line| "line #{line}" }.join('\n'))

      output = InvestigationTools.new(nil, nil).run(ToolCall.new("c1", "source_file", JSON.parse(%({"repo":"PlaceOS/drivers","path":"drivers/place/bookings.cr","ref":"","start_line":4,"max_lines":2}))))

      output.error.should be_false
      output.content.should contain "lines 4-5 of 10"
      output.content.should contain "4: line 4\n5: line 5"
      output.content.should_not contain "line 6"
    end

    it "hides credentials in JSON and YAML tool results" do
      json = InvestigationTools.mask_secrets(%({"ip":"10.0.0.5","password":"hunter2","client_secret":"","nested":{"apiKey":"abc123"},"token_url":"https://x","settings_string":"host: a\\npassword: p4ss\\n"}))
      parsed = JSON.parse(json)
      parsed["ip"].should eq "10.0.0.5"
      parsed["password"].should eq "[hidden: 7 characters]"
      parsed["client_secret"].should eq "[empty]"
      parsed["nested"]["apiKey"].should eq "[hidden: 6 characters]"
      parsed["settings_string"].as_s.should contain "password: [hidden: 4 characters]"
      parsed["settings_string"].as_s.should contain "host: a"
      parsed["token_url"].should eq "https://x"

      yaml = InvestigationTools.mask_secrets("username: admin\npassword: secret!\nport: 23")
      yaml.should eq "username: admin\npassword: [hidden: 7 characters]\nport: 23"
    end

    it "hides credentials inside text, headers, list items and connection strings" do
      text = InvestigationTools.mask_secrets(<<-TEXT)
        Found 1:
        {"client_id":"abc","client_secret":"s3cr3t-value"}
        - password: listed
        X-API-Key: 1234.5678
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload
        Endpoint=sb://x.servicebus.windows.net/;SharedAccessKey=abcdef123;EntityPath=q
        GET /calendar sent Bearer abcdefghijklmnop
        TEXT

      text.should contain %("client_id":"abc")
      text.should_not contain "s3cr3t-value"
      text.should contain "- password: [hidden: 6 characters]"
      text.should contain "X-API-Key: [hidden: 9 characters]"
      text.should_not contain "eyJhbGci"
      text.should contain "SharedAccessKey=[hidden]"
      text.should contain "EntityPath=q"
      text.should contain "sent Bearer [hidden]"

      settings = JSON.parse(InvestigationTools.mask_secrets({settings_string: %({"password":"x1"}), zoom_room_id: "zr-1"}.to_json))
      settings["settings_string"].as_s.should_not contain "x1"
      settings["zoom_room_id"].should eq "zr-1"
    end

    it "refuses source paths that climb out of the repository" do
      tools = InvestigationTools.new(nil, nil)
      tools.run(ToolCall.new("c1", "source_file", JSON.parse(%({"repo":"PlaceOS/drivers","path":"../../other/private/main/x.cr"})))).content.should contain "cannot contain .."
      tools.run(ToolCall.new("c2", "source_file", JSON.parse(%({"repo":"PlaceOS/drivers","path":"x.cr","ref":"HEAD/../../other"})))).content.should contain "cannot contain .."
      tools.run(ToolCall.new("c3", "support_ticket", JSON.parse(%({"reference":"PPT-1"})))).content.should contain "only service desk tickets"
    end

    it "holds log captures to thirty seconds and refuses other resources" do
      InvestigationTools.bounded_resource("placeos://modules/mod-1/logs?seconds=600&level=debug").should eq "placeos://modules/mod-1/logs?seconds=30&level=debug"
      InvestigationTools.bounded_resource("placeos://modules/mod-1/state").should eq "placeos://modules/mod-1/state"
      expect_raises(ArgumentError) { InvestigationTools.bounded_resource("https://evil.test/") }
    end
  end
end
