require "../helper"

module AISupportAgent
  JIRA_SPEC = "http://jira.test"
  CHAT_SPEC = "https://chat.googleapis.com/v1/spaces/SPEC/messages"

  def self.post_ticket(ticket, query : String = "wait=true", headers = HTTP::Headers{"Content-Type" => "application/json"})
    client.post("/api/ai-support/v1/tickets/?#{query}", body: ticket.to_json, headers: headers)
  end

  # Serves the issue as the service desk holds it when the agent reads it again.
  def self.stub_jira_issue(reference : String, summary : String, extra = NamedTuple.new) : Nil
    WebMock.stub(:get, /jira\.test\/rest\/api\/3\/issue\/#{reference}\?fields=summary/).to_return(body: {
      key:    reference,
      self:   "#{JIRA_SPEC}/rest/api/3/issue/1",
      fields: {summary: summary, description: "Both meetings were accepted by the room.", status: {name: "Open", statusCategory: {key: "new"}},
               reporter: {displayName: "Rafiel", emailAddress: "rafiel@bakermckenzie.com"}, customfield_10002: [{name: "Baker McKenzie"}],
               customfield_10024: {requestType: {name: "Technical Support"}}, comment: {comments: [] of String}, attachment: [] of String}.merge(extra),
    }.to_json)
  end

  # Records the internal notes and chat messages the agent posts.
  def self.capture_posts(reference : String) : {Array(JSON::Any), Array(String)}
    notes = [] of JSON::Any
    chats = [] of String
    WebMock.stub(:post, "#{JIRA_SPEC}/rest/api/3/issue/#{reference}/comment").to_return do |request|
      notes << JSON.parse(request.body.not_nil!.gets_to_end)
      HTTP::Client::Response.new(201, body: %({"id":"1"}))
    end
    WebMock.stub(:post, CHAT_SPEC).to_return do |request|
      chats << JSON.parse(request.body.not_nil!.gets_to_end)["text"].as_s
      HTTP::Client::Response.new(200, body: "{}")
    end
    {notes, chats}
  end

  def self.spec_pipeline(triage : Array(ModelTurn | Exception), investigation : Array(ModelTurn | Exception), &)
    AISupportAgent.with_ticket_pipeline(
      triager: TicketTriager.new(ScriptedModel.new(triage)),
      investigator: TicketInvestigator.new(ScriptedModel.new(investigation), nil, JiraClient.new(JIRA_SPEC, "agent@example.test", "token")),
      jira: JiraClient.new(JIRA_SPEC, "agent@example.test", "token"),
      chat: GoogleChatClient.new(CHAT_SPEC)
    ) { yield }
  end

  describe Tickets do
    it "investigates a support ticket, records the incident and posts one internal note and one chat message" do
      AISupportAgent.stub_jira_issue("SD-9383", "Room 10.02 – Inconsistent Booking Status")
      notes, chats = AISupportAgent.capture_posts("SD-9383")

      AISupportAgent.spec_pipeline([AISupportAgent.triage_turn("incident")] of ModelTurn | Exception, [ScriptedModel.submit] of ModelTurn | Exception) do
        result = AISupportAgent.post_ticket({reference: "SD-9383", summary: "from the webhook"})

        result.status_code.should eq 202
        outcome = TicketOutcome.from_json(result.body)
        outcome.decision.should eq "investigated"
        outcome.triage.not_nil!.kind.should eq "incident"
        outcome.routing.not_nil!.customer.should eq "Baker McKenzie"
        outcome.routing.not_nil!.access?.should be_false

        notes.size.should eq 1
        notes.first["properties"][0]["value"]["internal"].as_bool.should be_true
        SupportTicket.jira_text(notes.first["body"]).to_s.should start_with "AI support agent investigation"
        chats.size.should eq 1
        chats.first.should contain "*SD-9383 · Room 10.02 – Inconsistent Booking Status*"

        report = IncidentReport.from_json(client.get("/api/ai-support/v1/tickets/SD-9383").body)
        report.incident_id.should eq outcome.incident_id
        report.status.open?.should be_true
        report.classification.value.should eq "ticket_incident"
        report.confidence.should eq 0.6
        report.ai_summary.should eq "The room mailbox declined the second meeting."
        report.next_steps.first.should contain "room1002@example.com"
        report.evidence.map(&.source).should eq ["ticket", "investigation", "investigation_run"]
        report.investigation.map(&.name).should eq ["triage", "routing"]
        AISupportAgent.deliveries.for_incident(report.incident_id).map(&.destination).sort.should eq ["google-chat:SD-9383", "jira:SD-9383:investigation"]

        repeat = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9383", summary: "from the webhook", event: "commented"}).body)
        repeat.decision.should eq "repeat"
        notes.size.should eq 1
        chats.size.should eq 1
      end
    end

    it "records a ticket that is not support as ignored and posts nothing" do
      notes, chats = AISupportAgent.capture_posts("SD-9426")
      WebMock.stub(:get, /jira\.test\/rest\/api\/3\/issue\/SD-9426\?/).to_return(body: {key: "SD-9426", fields: {summary: "[Preview] Report Domain: placeos.com Submitter: enterprise.protection.outlook.com"}}.to_json)

      AISupportAgent.spec_pipeline([] of ModelTurn | Exception, [] of ModelTurn | Exception) do
        outcome = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9426", summary: "x"}).body)

        outcome.decision.should eq "ignored"
        outcome.reason.to_s.should contain "DMARC"
        notes.should be_empty
        chats.should be_empty
        report = IncidentReport.from_json(client.get("/api/ai-support/v1/tickets/SD-9426").body)
        report.status.ignored?.should be_true
        report.classification.value.should eq "ticket_not_support"
      end
    end

    it "stops when the service desk no longer has the ticket" do
      WebMock.stub(:get, /jira\.test\/rest\/api\/3\/issue\/SD-9425\?/).to_return(status: 404, body: "{}")

      AISupportAgent.spec_pipeline([] of ModelTurn | Exception, [] of ModelTurn | Exception) do
        outcome = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9425", summary: "Help needed"}).body)
        outcome.decision.should eq "ignored"
        outcome.reason.should eq "the ticket no longer exists on the service desk"
        client.get("/api/ai-support/v1/tickets/SD-9425").status_code.should eq 404
      end
    end

    it "posts nothing and escalates the incident when the investigation fails" do
      AISupportAgent.stub_jira_issue("SD-9500", "Panels offline")
      notes, chats = AISupportAgent.capture_posts("SD-9500")

      AISupportAgent.spec_pipeline([AISupportAgent.triage_turn("incident")] of ModelTurn | Exception, [ModelError.new("Claude returned HTTP 500")] of ModelTurn | Exception) do
        outcome = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9500", summary: "Panels offline"}).body)

        outcome.decision.should eq "failed"
        outcome.reason.to_s.should contain "HTTP 500"
        notes.should be_empty
        chats.should be_empty
        IncidentReport.from_json(client.get("/api/ai-support/v1/tickets/SD-9500").body).status.escalated?.should be_true
      end
    end

    it "on a dry run returns what would be posted and records nothing" do
      AISupportAgent.stub_jira_issue("SD-9600", "Room 10.17 booking not syncing", {comment: {comments: [{author: {displayName: "Kester"}, body: "Fixed by renaming the mailbox"}]}})
      notes, chats = AISupportAgent.capture_posts("SD-9600")
      investigation = ScriptedModel.new([ScriptedModel.submit] of ModelTurn | Exception)

      AISupportAgent.with_ticket_pipeline(
        triager: TicketTriager.new(ScriptedModel.new([AISupportAgent.triage_turn("incident")] of ModelTurn | Exception)),
        investigator: TicketInvestigator.new(investigation),
        jira: JiraClient.new(JIRA_SPEC, "agent@example.test", "token"),
        chat: GoogleChatClient.new(CHAT_SPEC)
      ) do
        outcome = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9600", summary: "x"}, "dry_run=true&as_created=true").body)

        outcome.decision.should eq "investigated"
        outcome.incident_id.should be_nil
        outcome.chat_message.to_s.should contain "*SD-9600 · Room 10.17 booking not syncing*"
        outcome.note.to_s.should start_with "AI support agent investigation"
        investigation.sessions.first.texts.first.should_not contain "Fixed by renaming the mailbox"
        notes.should be_empty
        chats.should be_empty
        client.get("/api/ai-support/v1/tickets/SD-9600").status_code.should eq 404
      end
    end

    it "accepts a ticket at once and investigates it in the background" do
      AISupportAgent.stub_jira_issue("SD-9700", "Lights stay on overnight")
      notes, _ = AISupportAgent.capture_posts("SD-9700")

      AISupportAgent.spec_pipeline([AISupportAgent.triage_turn("incident")] of ModelTurn | Exception, [ScriptedModel.submit] of ModelTurn | Exception) do
        outcome = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9700", summary: "Lights"}, "").body)
        outcome.decision.should eq "accepted"

        50.times do
          break unless notes.empty?
          sleep 50.milliseconds
        end
        notes.size.should eq 1
        AISupportAgent.incidents.find_by_correlation_key("ticket:SD-9700").not_nil!.status.open?.should be_true
      end
    end

    it "fills in Root cause when a person resolves an investigated ticket without one" do
      AISupportAgent.stub_jira_issue("SD-9800", "Display offline in Boardroom 2")
      AISupportAgent.capture_posts("SD-9800")
      updated = nil.as(String?)
      WebMock.stub(:get, "#{JIRA_SPEC}/rest/api/3/issue/SD-9800").with(query: {"fields" => "customfield_10035"}).to_return(body: {fields: {customfield_10035: nil}}.to_json)
      WebMock.stub(:put, "#{JIRA_SPEC}/rest/api/3/issue/SD-9800").to_return do |request|
        updated = request.body.try(&.gets_to_end)
        HTTP::Client::Response.new(204)
      end

      AISupportAgent.spec_pipeline([AISupportAgent.triage_turn("incident")] of ModelTurn | Exception, [ScriptedModel.submit] of ModelTurn | Exception) do
        AISupportAgent.post_ticket({reference: "SD-9800", summary: "Display offline"})
        resolved = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9800", summary: "Display offline", event: "resolved", resolved: true}).body)

        resolved.decision.should eq "resolved"
        text = SupportTicket.jira_text(JSON.parse(updated.not_nil!)["fields"]["customfield_10035"]).to_s
        text.should contain "Agent's assessment when the ticket arrived: The room mailbox declined the second meeting."
        text.should contain "Evidence: The Bookings module of sys-1 reports bookings=[] at 11:00."
      end
    end

    it "processes a ticket only once when a second delivery finds it claimed" do
      AISupportAgent.stub_jira_issue("SD-9900", "Panels offline")
      notes, _ = AISupportAgent.capture_posts("SD-9900")
      event = TicketProcessor.event_for(SupportTicket.new(reference: "SD-9900", summary: "Panels offline"), IncidentSeverity::Warning)
      held = AISupportAgent.incidents.claim(event, "aisup-other-worker").not_nil!
      held.acquired?.should be_true

      AISupportAgent.spec_pipeline([AISupportAgent.triage_turn("incident")] of ModelTurn | Exception, [ScriptedModel.submit] of ModelTurn | Exception) do
        outcome = TicketOutcome.from_json(AISupportAgent.post_ticket({reference: "SD-9900", summary: "Panels offline"}).body)
        outcome.decision.should eq "repeat"
        outcome.incident_id.should eq "aisup-other-worker"
        notes.should be_empty
      end
    end

    it "answers 422 for a ticket without a usable summary or an unreadable body, and 404 for an unknown reference" do
      AISupportAgent.post_ticket({reference: "SD-9005", summary: " "}).status_code.should eq 422
      client.post("/api/ai-support/v1/tickets/jira", body: %({"issue": {"key": 5, "fields": []}}), headers: HTTP::Headers{"Content-Type" => "application/json"}).status_code.should eq 422
      client.post("/api/ai-support/v1/tickets/jira", body: "not json", headers: HTTP::Headers{"Content-Type" => "application/json"}).status_code.should eq 422
      client.get("/api/ai-support/v1/tickets/SD-0").status_code.should eq 404
    end

    it "requires the webhook token when one is configured" do
      Tickets.webhook_token = "spec-token"
      begin
        AISupportAgent.spec_pipeline([] of ModelTurn | Exception, [] of ModelTurn | Exception) do
          ticket = {reference: "SD-9006", summary: "Report domain: placeos.com"}
          WebMock.stub(:get, /jira\.test\/rest\/api\/3\/issue\/SD-9006\?/).to_return(body: {key: "SD-9006", fields: {summary: "Report domain: placeos.com"}}.to_json)
          AISupportAgent.post_ticket(ticket).status_code.should eq 401
          AISupportAgent.post_ticket(ticket, headers: HTTP::Headers{"Content-Type" => "application/json", "X-Ticket-Token" => "spec-token"}).status_code.should eq 202
          WebMock.stub(:get, /jira\.test\/rest\/api\/3\/issue\/SD-9007\?/).to_return(body: {key: "SD-9007", fields: {summary: "Report domain: placeos.com"}}.to_json)
          client.post("/api/ai-support/v1/tickets/?wait=true&token=spec-token", body: ticket.merge(reference: "SD-9007").to_json, headers: HTTP::Headers{"Content-Type" => "application/json"}).status_code.should eq 202
        end
      ensure
        Tickets.webhook_token = nil
      end
    end

    it "reads a Jira webhook body" do
      AISupportAgent.spec_pipeline([] of ModelTurn | Exception, [] of ModelTurn | Exception) do
        WebMock.stub(:get, /jira\.test\/rest\/api\/3\/issue\/SD-9004\?/).to_return(body: {key: "SD-9004", fields: {summary: "Report domain: placeos.com Submitter: google.com"}}.to_json)
        body = {webhookEvent: "jira:issue_created", issue: {key: "SD-9004", fields: {summary: "Report domain: placeos.com Submitter: google.com"}}}

        result = client.post("/api/ai-support/v1/tickets/jira?wait=true", body: body.to_json, headers: HTTP::Headers{"Content-Type" => "application/json"})

        result.status_code.should eq 202
        TicketOutcome.from_json(result.body).decision.should eq "ignored"
      end
    end
  end
end
