require "./helper"

module AISupportAgent
  def self.investigation_ticket : SupportTicket
    SupportTicket.new(reference: "SD-I1", summary: "Room 10.02 inconsistent booking status", description: "Only the second meeting shows as accepted in Workplace.",
      organisation: "Baker McKenzie", reporter_name: "Rafiel", request_type: "Technical Support")
  end

  def self.investigate(model : ChatModel, fallback : ChatModel? = nil, max_tools : Int32 = 10, routing : TicketRouting? = nil) : TicketInvestigation
    ticket = investigation_ticket
    TicketInvestigator.new(model, fallback, nil, max_tools: max_tools).investigate(
      ticket,
      TicketTriage.new("incident", "spec", "model"),
      routing || TicketRouting.new("Baker McKenzie", nil, "no PlaceOS instance is configured for Baker McKenzie"),
      TicketExtractor.deterministic(ticket),
      [] of ImageInput
    )
  end

  describe TicketInvestigator do
    it "runs the tools the model asks for and returns the findings it submits" do
      model = ScriptedModel.new([
        ScriptedModel.call("source_files", {repo: "someone/else", path_contains: "x"}, "c1"),
        ScriptedModel.submit,
      ] of ModelTurn | Exception)

      result = AISupportAgent.investigate(model)

      result.finished?.should be_true
      findings = result.findings.not_nil!
      findings.likely_cause.should eq "The room mailbox declined the second meeting."
      findings.confidence_score.should eq 0.6
      findings.facts.first.source.should eq "placeos_read modules_state mod-1"
      findings.related_tickets.first.reference.should eq "SD-8387"
      result.provider.should eq "scripted"
      result.trail.map(&.tool).should eq ["source_files"]

      session = model.sessions.first
      session.effort.should eq INVESTIGATION_EFFORT
      session.system.should contain "senior PlaceOS support engineer"
      opening = session.texts.first
      opening.should contain "PlaceOS access: none (no PlaceOS instance is configured for Baker McKenzie)"
      opening.should contain "<ticket_text>"
      opening.should contain "Only the second meeting"
      session.tools.map(&.name).should_not contain "placeos_read"
      session.outputs.first.error.should be_true
    end

    it "names the instance it may read when the ticket was routed to one" do
      environment = PlaceEnvironment.new(name: "Baker production", uri: "https://baker.placeos.run", api_secret: "k.s")
      model = ScriptedModel.new([ScriptedModel.submit] of ModelTurn | Exception)

      AISupportAgent.investigate(model, routing: TicketRouting.new("Baker McKenzie", environment, "service desk organisation Baker McKenzie"))

      session = model.sessions.first
      session.texts.first.should contain "PlaceOS instance you can read: Baker production (https://baker.placeos.run), chosen because service desk organisation Baker McKenzie"
      session.tools.map(&.name).should contain "placeos_read"
    end

    it "says when the instance is read through its REST API" do
      AISupportAgent.stub_no_mcp("https://legacy.placeos.run")
      environment = PlaceEnvironment.new(name: "Legacy production", uri: "https://legacy.placeos.run", api_secret: "k.s")
      model = ScriptedModel.new([ScriptedModel.submit] of ModelTurn | Exception)

      AISupportAgent.investigate(model, routing: TicketRouting.new("Legacy", environment, "service desk organisation Legacy"))

      session = model.sessions.first
      session.texts.first.should contain "It is read through its REST API with placeos_get"
      session.tools.map(&.name).should contain "placeos_get"
      session.tools.map(&.name).should_not contain "placeos_read"
    end

    it "reminds a model that answers in prose, then gives up" do
      reminded = ScriptedModel.new([ScriptedModel.text("I think it is the mailbox."), ScriptedModel.submit] of ModelTurn | Exception)
      AISupportAgent.investigate(reminded).finished?.should be_true
      reminded.sessions.first.texts.last.should contain "Call submit_findings now"

      stubborn = ScriptedModel.new(Array(ModelTurn | Exception).new(3) { ScriptedModel.text("prose") })
      result = AISupportAgent.investigate(stubborn)
      result.finished?.should be_false
      result.error.should eq "the model stopped without submitting findings"
    end

    it "sends back findings that are missing required fields" do
      model = ScriptedModel.new([
        ScriptedModel.submit({summary: "no cause"}),
        ScriptedModel.submit,
      ] of ModelTurn | Exception)

      AISupportAgent.investigate(model).finished?.should be_true
      rejected = model.sessions.first.outputs.first
      rejected.error.should be_true
      rejected.content.should contain "likely_cause is required"
    end

    it "stops running tools once the budget is spent and asks for the findings" do
      calls = ScriptedModel.calls(
        {"c1", "source_files", {repo: "x/y", path_contains: "a"}},
        {"c2", "source_files", {repo: "x/y", path_contains: "b"}},
      )
      model = ScriptedModel.new([calls, ScriptedModel.submit] of ModelTurn | Exception)

      result = AISupportAgent.investigate(model, max_tools: 1)

      result.trail.size.should eq 1
      session = model.sessions.first
      session.outputs[1].content.should contain "tool budget for this investigation is spent"
      session.texts.last.should contain "Call submit_findings now"
    end

    it "falls back to the second model when the first fails, and reports a refusal" do
      broken = ScriptedModel.new([ModelError.new("Claude returned HTTP 401")] of ModelTurn | Exception, "anthropic")
      fallback = ScriptedModel.new([ScriptedModel.submit] of ModelTurn | Exception, "openai")
      result = AISupportAgent.investigate(broken, fallback)
      result.finished?.should be_true
      result.provider.should eq "openai"

      refusing = ScriptedModel.new([ModelTurn.new("", [] of ToolCall, "refusal")] of ModelTurn | Exception)
      refused = AISupportAgent.investigate(refusing)
      refused.finished?.should be_false
      refused.error.should eq "the model declined the request"
    end

    it "never runs or accepts a reply cut off at the output limit" do
      cut = ModelTurn.new("", [ToolCall.new("x1", InvestigationTools::SUBMIT, JSON.parse(%({"summary":"s","likely_cause":"half"})))], "max_tokens")
      model = ScriptedModel.new([cut, ScriptedModel.submit] of ModelTurn | Exception)

      result = AISupportAgent.investigate(model)

      result.findings.not_nil!.likely_cause.should eq "The room mailbox declined the second meeting."
      session = model.sessions.first
      session.outputs.first.content.should contain "cut off"
      session.texts.last.should contain "cut off at the output limit"
    end

    it "hides a credential the model copies into its findings" do
      leaky = ScriptedModel::SAMPLE_FINDINGS.merge(facts: [{observation: "Module logs show Authorization: Bearer abcdefghijklmnop", source: "placeos_resource logs"}])
      result = AISupportAgent.investigate(ScriptedModel.new([ScriptedModel.submit(leaky)] of ModelTurn | Exception))
      result.findings.not_nil!.facts.first.observation.should_not contain "abcdefghijklmnop"
    end

    it "reports that no model is configured" do
      TicketInvestigator.new(nil).configured?.should be_false
      result = TicketInvestigator.new(nil).investigate(AISupportAgent.investigation_ticket, TicketTriage.new("incident", "x", "rules"),
        TicketRouting.new(nil, nil, "none"), TicketExtraction.new, [] of ImageInput)
      result.error.should eq "no investigation model is configured"
    end
  end

  describe InvestigationFindings do
    it "tolerates plain-string facts, a missing list and an unknown confidence" do
      findings = InvestigationFindings.parse(JSON.parse(%({"summary":"s","likely_cause":"c","confidence":"certain","facts":["a plain fact"],"suggested_reply":"r"})))
      findings.confidence.should eq "low"
      findings.facts.first.observation.should eq "a plain fact"
      findings.facts.first.source.should eq "unstated"
      findings.recommended_actions.should be_empty
    end
  end
end
