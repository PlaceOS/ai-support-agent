require "./helper"

module AISupportAgent
  REST_SPEC_BASE = "http://legacy.test"

  def self.stub_no_mcp(base : String) : Nil
    WebMock.stub(:post, "#{base}/api/engine/v2/mcp").to_return(status: 404, body: "404 Not Found")
    WebMock.stub(:post, "#{base}/api/staff/v1/mcp").to_return(status: 404, body: "404 Not Found")
  end

  describe PlaceOSRest do
    none = {} of String => JSON::Any

    it "builds targets under the server's base, accepting the base or a query string in the path" do
      PlaceOSRest.request_target("engine", "systems/sys-1/settings", none)[0].should eq "/api/engine/v2/systems/sys-1/settings"
      PlaceOSRest.request_target("engine", "/api/engine/v2/modules/mod-1/state", none)[0].should eq "/api/engine/v2/modules/mod-1/state"
      PlaceOSRest.request_target("workplace", "api/staff/v1/events/ev-1?system_id=sys-1", none)[0].should eq "/api/staff/v1/events/ev-1?system_id=sys-1"

      target, _ = PlaceOSRest.request_target("workplace", "bookings?type=desk", {
        "zones"        => JSON.parse(%(["zone-a","zone-b"])),
        "period_start" => JSON::Any.new(1_700_000_000_i64),
      })
      target.should start_with "/api/staff/v1/bookings?"
      params = URI.parse(target).query_params
      params["type"].should eq "desk"
      params["zones"].should eq "zone-a,zone-b"
      params["period_start"].should eq "1700000000"
      params["limit"].should eq "50"
    end

    it "accepts ids containing a tilde" do
      PlaceOSRest.request_target("engine", "modules/mod-GH~ZV4Iyl_/state", none)[0].should eq "/api/engine/v2/modules/mod-GH~ZV4Iyl_/state"
      PlaceOSRest.request_target("engine", "systems/sys-EsZswhjq~V/Floorsense_1", none)[0].should eq "/api/engine/v2/systems/sys-EsZswhjq~V/Floorsense_1"
    end

    it "keeps a caller's limit and adds none below a single record" do
      URI.parse(PlaceOSRest.request_target("engine", "systems?q=10.02&limit=5", none)[0]).query_params["limit"].should eq "5"
      PlaceOSRest.request_target("engine", "systems/sys-1", none)[0].should eq "/api/engine/v2/systems/sys-1"
    end

    it "holds module log captures to thirty seconds" do
      target, _ = PlaceOSRest.request_target("engine", "modules/mod-1/logs?seconds=600", none)
      URI.parse(target).query_params["seconds"].should eq "30"
      URI.parse(PlaceOSRest.request_target("engine", "modules/mod-1/logs", none)[0]).query_params["seconds"].should eq "15"
    end

    it "refuses resources outside the allowlist and routes that do more than read" do
      {
        {"engine", "api_keys"},
        {"engine", "oauth_apps/app-1"},
        {"engine", "uploads/upload-1/download"},
        {"engine", "proxy"},
        {"engine", "systems/sys-1/camera/front"},
        {"engine", "repositories/repo-1/details"},
        {"engine", "repositories/remote_branches"},
        {"engine", "systems/control"},
        {"engine", "signage/ai/providers"},
        {"engine", "users/user-1/resource_token"},
        {"workplace", "admin/tenants"},
        {"workplace", "surveys/invitations/abc"},
        {"engine", "mcp"},
      }.each do |server, path|
        expect_raises(ArgumentError) { PlaceOSRest.request_target(server, path, none) }
      end
    end

    it "refuses paths that climb, encode or reach another host" do
      {"systems/../api_keys", "systems/./sys-1", "systems/sys%2F..%2Fapi_keys", "https://evil.test/systems", "//evil.test/systems", "systems//sys-1", "", "systems/sys 1"}.each do |path|
        expect_raises(ArgumentError) { PlaceOSRest.request_target("engine", path, none) }
      end
      expect_raises(ArgumentError) { PlaceOSRest.request_target("core", "systems", none) }
    end

    it "GETs with the API key and reports the status and total" do
      seen = nil.as(HTTP::Request?)
      WebMock.stub(:get, "#{REST_SPEC_BASE}/api/engine/v2/systems?q=10.02&limit=50").to_return do |request|
        seen = request
        HTTP::Client::Response.new(200, body: %([{"id":"sys-1","name":"Room 10.02"}]), headers: HTTP::Headers{"X-Total-Count" => "1"})
      end
      WebMock.stub(:get, "#{REST_SPEC_BASE}/api/engine/v2/modules/mod-9/error").to_return(status: 404, body: %({"error":"not found"}))

      rest = PlaceOSRest.new(REST_SPEC_BASE, "key.secret")
      status, total, body = rest.get("engine", "systems", {"q" => JSON::Any.new("10.02")})

      status.should eq 200
      total.should eq "1"
      body.should contain "Room 10.02"
      seen.not_nil!.headers["X-API-Key"].should eq "key.secret"
      seen.not_nil!.method.should eq "GET"

      rest.get("engine", "modules/mod-9/error")[0].should eq 404
    end
  end

  describe "PlaceOSMCP#available?" do
    it "is false only when the server answers 404" do
      stub_no_mcp(REST_SPEC_BASE)
      PlaceOSMCP.new("#{REST_SPEC_BASE}/api/engine/v2/mcp", "k").available?.should be_false

      WebMock.stub(:post, "http://denied.test/api/engine/v2/mcp").to_return(status: 401, body: "{}")
      PlaceOSMCP.new("http://denied.test/api/engine/v2/mcp", "k").available?.should be_true
    end
  end

  describe "InvestigationTools on an instance without MCP" do
    environment = PlaceEnvironment.new(name: "legacy", uri: REST_SPEC_BASE, api_secret: "k.s")

    it "offers placeos_get instead of the MCP tools and says so" do
      stub_no_mcp(REST_SPEC_BASE)
      tools = InvestigationTools.new(environment, nil)

      names = tools.specs.map(&.name)
      names.should contain "placeos_get"
      names.should_not contain "placeos_read"
      names.should_not contain "placeos_resource"
      tools.access_note.not_nil!.should contain "REST API with placeos_get"
    end

    it "reads through placeos_get with credentials hidden, and points MCP calls at it" do
      stub_no_mcp(REST_SPEC_BASE)
      WebMock.stub(:get, "#{REST_SPEC_BASE}/api/engine/v2/modules/mod-1/settings")
        .to_return(body: %({"settings_string":"password: hunter2\\nhost: 10.0.0.5"}))
      tools = InvestigationTools.new(environment, nil)

      output = tools.run(ToolCall.new("c1", "placeos_get", JSON.parse(%({"server":"engine","path":"modules/mod-1/settings"}))))
      output.error.should be_false
      output.content.should start_with "HTTP 200\n"
      output.content.should contain "10.0.0.5"
      output.content.should_not contain "hunter2"

      refused = tools.run(ToolCall.new("c2", "placeos_read", JSON.parse(%({"server":"engine","tool":"systems_index"}))))
      refused.error.should be_true
      refused.content.should contain "use placeos_get"

      denied = tools.run(ToolCall.new("c3", "placeos_get", JSON.parse(%({"server":"engine","path":"api_keys"}))))
      denied.error.should be_true
    end

    it "uses REST without probing when the environment turns MCP off" do
      tools = InvestigationTools.new(PlaceEnvironment.new(name: "forced", uri: "http://forced.test", api_secret: "k.s", mcp: false), nil)

      tools.specs.map(&.name).should contain "placeos_get"
      tools.access_note.should eq "through its REST API with placeos_get"
    end

    it "mixes MCP and REST when only one server has MCP" do
      WebMock.stub(:post, "http://mixed.test/api/engine/v2/mcp").to_return do |request|
        message = JSON.parse(request.body.not_nil!.gets_to_end)
        if message["id"]?.nil?
          HTTP::Client::Response.new(202, body: "")
        else
          HTTP::Client::Response.new(200, body: {jsonrpc: "2.0", id: message["id"], result: {} of String => String}.to_json, headers: HTTP::Headers{"Content-Type" => "application/json"})
        end
      end
      WebMock.stub(:post, "http://mixed.test/api/staff/v1/mcp").to_return(status: 404, body: "")
      tools = InvestigationTools.new(PlaceEnvironment.new(name: "mixed", uri: "http://mixed.test", api_secret: "k.s"), nil)

      specs = tools.specs
      read = specs.find!(&.name.==("placeos_read"))
      read.input_schema["properties"]["server"]["enum"].should eq JSON.parse(%(["engine"]))
      get = specs.find!(&.name.==("placeos_get"))
      get.input_schema["properties"]["server"]["enum"].should eq JSON.parse(%(["workplace"]))
      tools.access_note.not_nil!.should contain "engine MCP server, and the workplace REST API"
    end
  end
end
