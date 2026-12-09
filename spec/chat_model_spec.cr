require "./helper"

module AISupportAgent
  CLAUDE_SPEC_URL = "http://claude.test/v1/messages"
  OPENAI_SPEC_URL = "http://openai.test/v1/responses"

  def self.spec_tool : ToolSpec
    ToolSpec.new("lookup", "Looks something up.", JSON.parse(%({"type":"object","properties":{"q":{"type":"string"}}})))
  end

  describe ClaudeModel do
    it "sends adaptive thinking, effort, refusal fallbacks and caching, and reads tool calls" do
      seen = [] of HTTP::Request
      bodies = [] of JSON::Any
      WebMock.stub(:post, CLAUDE_SPEC_URL).to_return do |request|
        seen << request
        bodies << JSON.parse(request.body.not_nil!.gets_to_end)
        HTTP::Client::Response.new(200, body: {
          stop_reason: "tool_use",
          content:     [
            {type: "thinking", thinking: "", signature: "sig-1"},
            {type: "text", text: "Looking."},
            {type: "tool_use", id: "toolu_1", name: "lookup", input: {q: "10.02"}},
          ],
          usage: {input_tokens: 120, output_tokens: 30},
        }.to_json)
      end

      session = ClaudeModel.new("sk-spec", "claude-opus-5-5", "http://claude.test", "wrkspc_spec").session("system text", [AISupportAgent.spec_tool], "high")
      turn = session.start("Investigate", [ImageInput.new("image/png", Bytes[1, 2, 3])])

      turn.stop.should eq "tool_use"
      turn.text.should eq "Looking."
      turn.tool_calls.map(&.name).should eq ["lookup"]
      turn.tool_calls.first.input["q"].should eq "10.02"
      turn.input_tokens.should eq 120

      headers = seen.first.headers
      headers["x-api-key"].should eq "sk-spec"
      headers["anthropic-version"].should eq "2026-10-21"
      headers["anthropic-beta"].should eq "server-side-fallback-2026-07-01"
      headers["anthropic-workspace-id"].should eq "wrkspc_spec"

      body = bodies.first
      body["model"].should eq "claude-opus-5-5"
      body["system"].should eq "system text"
      body["thinking"]["type"].should eq "adaptive"
      body["output_config"]["effort"].should eq "high"
      body["fallbacks"].should eq "default"
      body["cache_control"]["type"].should eq "ephemeral"
      body["tools"][0]["input_schema"]["type"].should eq "object"
      body.as_h.has_key?("temperature").should be_false
      content = body["messages"][0]["content"].as_a
      content[0]["type"].should eq "image"
      content[0]["source"]["data"].should eq Base64.strict_encode(Bytes[1, 2, 3])
      content[1]["text"].should eq "Investigate"

      session.continue([ToolOutput.new("toolu_1", "found sys-1"), ToolOutput.new("toolu_2", "boom", true)], "5 tool calls remain")
      messages = bodies.last["messages"].as_a
      messages.size.should eq 3
      messages[1]["role"].should eq "assistant"
      messages[1]["content"][0]["signature"].should eq "sig-1"
      results = messages[2]["content"].as_a
      results[0]["tool_use_id"].should eq "toolu_1"
      results[0]["is_error"].should eq false
      results[1]["is_error"].should eq true
      results[2]["text"].should eq "5 tool calls remain"
    end

    it "retries an overloaded or rate limited answer and raises on a bad request" do
      replies = [529, 429, 200]
      WebMock.stub(:post, CLAUDE_SPEC_URL).to_return do |_request|
        status = replies.shift
        HTTP::Client::Response.new(status, body: status == 200 ? {stop_reason: "end_turn", content: [{type: "text", text: "ok"}]}.to_json : %({"error":{}}))
      end
      ClaudeModel.new("sk", base_url: "http://claude.test").session("s", [] of ToolSpec, "low").start("hi").text.should eq "ok"

      WebMock.reset
      WebMock.stub(:post, CLAUDE_SPEC_URL).to_return(status: 400, body: %({"error":{"message":"bad"}}))
      error = expect_raises(ModelError) { ClaudeModel.new("sk", base_url: "http://claude.test").session("s", [] of ToolSpec, "low").start("hi") }
      error.status.should eq 400
      error.retryable?.should be_false
    end
  end

  describe OpenAIModel do
    it "uses the Responses API, chaining each request to the previous response" do
      bodies = [] of JSON::Any
      replies = [
        {id: "resp_1", status: "completed", output: [{type: "function_call", call_id: "call_1", name: "lookup", arguments: %({"q":"zoom"})}]},
        {id: "resp_2", status: "completed", output: [{type: "message", content: [{type: "output_text", text: "done"}]}], usage: {input_tokens: 9, output_tokens: 3}},
      ]
      WebMock.stub(:post, OPENAI_SPEC_URL).to_return do |request|
        bodies << JSON.parse(request.body.not_nil!.gets_to_end)
        HTTP::Client::Response.new(200, body: replies.shift.to_json)
      end

      session = OpenAIModel.new("sk-openai", "gpt-spec", "http://openai.test/v1").session("system text", [AISupportAgent.spec_tool], "high")
      first = session.start("Investigate")
      first.stop.should eq "tool_use"
      first.tool_calls.first.id.should eq "call_1"
      first.tool_calls.first.input["q"].should eq "zoom"

      second = session.continue([ToolOutput.new("call_1", "nothing", true)])
      second.stop.should eq "end_turn"
      second.text.should eq "done"
      second.output_tokens.should eq 3

      bodies[0]["instructions"].should eq "system text"
      bodies[0]["reasoning"]["effort"].should eq "high"
      bodies[0]["tools"][0]["type"].should eq "function"
      bodies[0]["tools"][0]["parameters"]["type"].should eq "object"
      bodies[0].as_h.has_key?("previous_response_id").should be_false
      bodies[1]["previous_response_id"].should eq "resp_1"
      bodies[1]["input"][0]["type"].should eq "function_call_output"
      bodies[1]["input"][0]["output"].as_s.should start_with "ERROR:"
    end
  end
end
