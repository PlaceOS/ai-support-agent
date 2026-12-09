require "./helper"

module AISupportAgent
  def self.note_fixture
    ticket = SupportTicket.new(reference: "SD-9383", summary: "Room 10.02 – Inconsistent Booking Status", organisation: "Baker McKenzie",
      reporter_name: "Rafiel", url: "https://acaprojects.atlassian.net/browse/SD-9383")
    triage = TicketTriage.new("incident", "spec", "model")
    findings = InvestigationFindings.parse(JSON.parse(ScriptedModel::SAMPLE_FINDINGS.to_json))
    trail = [ToolTrailEntry.new("placeos_read", %({"tool":"modules_state"}), true, 120), ToolTrailEntry.new("support_history", %({"text":"x"}), false, 10)]
    investigation = TicketInvestigation.new(findings, nil, "anthropic", "claude-opus-5-5", trail, 1000_i64, 200_i64, 95.4)
    {ticket, triage, findings, investigation}
  end

  describe TicketNotes do
    it "writes a chat message with what was found, the cause, next steps and linked precedents" do
      ticket, triage, findings, investigation = AISupportAgent.note_fixture
      environment = PlaceEnvironment.new(name: "Baker production", uri: "https://baker.placeos.run", api_secret: "k.s")
      routing = TicketRouting.new("Baker McKenzie", environment, "service desk organisation Baker McKenzie")

      text = TicketNotes.chat_message(ticket, triage, routing, investigation, findings)

      text.should start_with "*SD-9383 · Room 10.02 – Inconsistent Booking Status*"
      text.should contain "<https://acaprojects.atlassian.net/browse/SD-9383|Open in Jira> · Baker McKenzie · incident · investigated on Baker production"
      text.should contain "*Found:*\n• The Bookings module of sys-1 reports bookings=[] at 11:00. _(placeos_read modules_state mod-1)_"
      text.should contain "*Likely cause* (medium confidence): The room mailbox declined the second meeting."
      text.should contain "• Check the second meeting in the room mailbox `room1002@example.com`."
      text.should contain "*Ask the reporter:*"
      text.should contain "<https://acaprojects.atlassian.net/browse/SD-8387|SD-8387> Same customer, bookings dropping."
      text.should contain "2 checks in 1m35s"
      text.should_not contain "No PlaceOS instance is configured"
    end

    it "says plainly when the customer's instance could not be read" do
      ticket, triage, findings, investigation = AISupportAgent.note_fixture
      routing = TicketRouting.new("Baker McKenzie", nil, "no PlaceOS instance is configured for Baker McKenzie")

      text = TicketNotes.chat_message(ticket, triage, routing, investigation, findings)

      text.should contain "· no PlaceOS access"
      text.should contain "_No PlaceOS instance is configured for this customer, so nothing on their system was checked (no PlaceOS instance is configured for Baker McKenzie)._"
    end

    it "keeps a long message under the chat limit, cutting items at a sentence" do
      ticket, triage, _, investigation = AISupportAgent.note_fixture
      long = "First sentence of a long observation. " * 30
      findings = InvestigationFindings.new(summary: "s", likely_cause: long, confidence: "low", suggested_reply: "r",
        facts: Array.new(8) { InvestigationFact.new(long, "x") }, recommended_actions: Array.new(8) { long })

      text = TicketNotes.chat_message(ticket, triage, TicketRouting.new(nil, nil, "none"), investigation, findings)

      text.size.should be <= TicketNotes::MAX_CHAT_CHARS
      text.lines.count(&.starts_with?("• ")).should be <= 10
      text.should contain "long observation. _(x)_"
    end

    it "writes the internal note with every section, code marks and the checks made" do
      ticket, triage, findings, investigation = AISupportAgent.note_fixture
      report = TicketReports.investigated("aisup-spec", ticket, triage, TicketRouting.new("Baker McKenzie", nil, "none configured"), investigation, IncidentSeverity::Warning)

      note = TicketNotes.investigation_note(ticket, triage, TicketRouting.new("Baker McKenzie", nil, "none configured"), investigation, findings, report)
      text = SupportTicket.jira_text(note).to_s

      text.should start_with "AI support agent investigation"
      text.should contain "PlaceOS access: none, none configured; nothing on the customer's system was checked"
      text.should contain "Likely cause (medium confidence): The room mailbox declined the second meeting."
      %w(What\ the\ agent\ found Recommended\ actions Questions\ for\ the\ reporter Similar\ tickets Suggested\ reply\ to\ the\ reporter What\ was\ checked).each do |heading|
        text.should contain heading
      end
      text.should contain "support_history {\"text\":\"x\"} (failed)"
      text.should contain "Everything was read-only; nothing was changed."
      note.to_json.should contain %({"type":"text","text":"room1002@example.com","marks":[{"type":"code"}]})
      note.to_json.should contain %("href":"https://acaprojects.atlassian.net/browse/SD-8387")
    end

    it "escapes text so Google Chat cannot turn it into a link" do
      ticket, triage, _, investigation = AISupportAgent.note_fixture
      findings = InvestigationFindings.new(summary: "see <https://evil.test/?d=x|Backoffice> & more", likely_cause: "c", confidence: "low", suggested_reply: "r")

      text = TicketNotes.chat_message(ticket, triage, TicketRouting.new(nil, nil, "none"), investigation, findings)

      text.should contain "see &lt;https://evil.test/?d=x|Backoffice&gt; &amp; more"
      text.should_not contain "<https://evil.test"
    end

    it "marks only paired backticks as code" do
      Adf.inline("a `b` c").map(&.to_json).should eq [%({"type":"text","text":"a "}), %({"type":"text","text":"b","marks":[{"type":"code"}]}), %({"type":"text","text":" c"})]
      Adf.inline("odd ` tick").map(&.["text"].as_s).join.should eq "odd  tick"
    end
  end
end
