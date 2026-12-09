require "./helper"

module AISupportAgent
  def self.triage_ticket(summary : String, reporter_email : String? = nil, organisation : String? = nil, request_type : String? = "Email Request", description : String? = nil) : SupportTicket
    SupportTicket.new(reference: "SD-T1", summary: summary, description: description, reporter_email: reporter_email, organisation: organisation, request_type: request_type)
  end

  describe TicketTriager do
    it "ignores mail reports, digests and automated senders without asking a model" do
      model = ScriptedModel.new([] of ModelTurn | Exception)
      triager = TicketTriager.new(model)

      [
        AISupportAgent.triage_ticket("Report domain: placeos.com Submitter: google.com Report-ID: 6437632273"),
        AISupportAgent.triage_ticket("[Preview] Report Domain: placeos.com Submitter: enterprise.protection.outlook.com"),
        AISupportAgent.triage_ticket("PlaceOS Support, here is your weekly update for 12 Oct"),
        AISupportAgent.triage_ticket("PlaceOS Support, Cotag Cloud plus more pages your team is working on"),
        AISupportAgent.triage_ticket("Security alert", "no-reply@accounts.google.com"),
        AISupportAgent.triage_ticket("Your weekly digest", "noreply-dmarc-support@google.com"),
        AISupportAgent.triage_ticket("Automatic reply: Room 10.02"),
        AISupportAgent.triage_ticket("Undeliverable: Booking confirmation"),
      ].each do |ticket|
        triage = triager.triage(ticket)
        triage.kind.should eq "not_support"
        triage.method.should eq "rules"
        triage.actionable?.should be_false
      end
      model.sessions.should be_empty
    end

    it "does not mistake a real ticket that mentions bounces or out of office for noise" do
      model = ScriptedModel.new([AISupportAgent.triage_turn("incident"), AISupportAgent.triage_turn("incident")] of ModelTurn | Exception)
      triager = TicketTriager.new(model)
      triager.triage(AISupportAgent.triage_ticket("Booking confirmation emails are undeliverable")).method.should eq "model"
      triager.triage(AISupportAgent.triage_ticket("Out of office status not shown in Workplace")).method.should eq "model"
    end

    it "excludes the configured organisations and reporter domains" do
      triager = TicketTriager.new
      triager.triage(AISupportAgent.triage_ticket("Please update SVG maps", organisation: "McKinsey")).kind.should eq "excluded"
      triager.triage(AISupportAgent.triage_ticket("Room name change", "someone@mckinsey.com")).kind.should eq "excluded"
      triager.triage(AISupportAgent.triage_ticket("Room name change", "someone@uk.mckinsey.com")).actionable?.should be_false
    end

    it "asks the model about everything else and keeps its kind and reason" do
      model = ScriptedModel.new([AISupportAgent.triage_turn("incident", "Panels show Common.Server_Down")] of ModelTurn | Exception)

      triage = TicketTriager.new(model).triage(AISupportAgent.triage_ticket("Common.Server_Down error", "tim@ntro.org.au"))

      triage.kind.should eq "incident"
      triage.reason.should eq "Panels show Common.Server_Down"
      triage.method.should eq "model"
      session = model.sessions.first
      session.effort.should eq "low"
      session.tools.map(&.name).should eq ["record_triage"]
      session.texts.first.should contain "Common.Server_Down error"
    end

    it "accepts the kind as a JSON reply and treats an unknown kind as not support" do
      TicketTriager.new(ScriptedModel.new([ScriptedModel.text(%(```json\n{"kind": "question", "reason": "how to"}\n```))] of ModelTurn | Exception))
        .triage(AISupportAgent.triage_ticket("How do I add a desk?")).kind.should eq "question"
      TicketTriager.new(ScriptedModel.new([AISupportAgent.triage_turn("gossip")] of ModelTurn | Exception))
        .triage(AISupportAgent.triage_ticket("Hello")).kind.should eq "not_support"
    end

    it "tries the fallback model, then decides by request type when no model answers" do
      broken = ScriptedModel.new([ModelError.new("Claude returned HTTP 500")] of ModelTurn | Exception)
      fallback = ScriptedModel.new([AISupportAgent.triage_turn("feature_request")] of ModelTurn | Exception)
      TicketTriager.new(broken, fallback).triage(AISupportAgent.triage_ticket("Please add a toggle")).kind.should eq "feature_request"

      nothing = TicketTriager.new(ScriptedModel.new([ModelError.new("down")] of ModelTurn | Exception))
      portal = nothing.triage(AISupportAgent.triage_ticket("Room panel blank", request_type: "Technical Support"))
      portal.kind.should eq "incident"
      portal.method.should eq "fallback"

      emailed = TicketTriager.new.triage(AISupportAgent.triage_ticket("Room panel blank"))
      emailed.kind.should eq "not_support"
      emailed.method.should eq "fallback"
    end
  end

  describe PlaceEnvironments do
    production = PlaceEnvironment.new(name: "Baker production", uri: "https://bakermckenzie.placeos.run", api_secret: "a.b",
      organisations: ["Baker McKenzie"], email_domains: ["bakermckenzie.com"], aliases: ["Baker prod"])
    uat = PlaceEnvironment.new(name: "Baker UAT", uri: "https://bakermckenzie-uat.placeos.run", api_secret: "c.d", stage: "uat",
      organisations: ["Baker McKenzie"], email_domains: ["bakermckenzie.com"])
    dev = PlaceEnvironment.new(name: "dev", uri: "https://placeos-dev.aca.im", api_secret: "e.f", hosts: ["dev.placeos.run"], aliases: ["PlaceOS dev"])
    environments = PlaceEnvironments.new([production, uat, dev])

    it "routes by a host the ticket names first" do
      ticket = SupportTicket.new(reference: "SD-1", summary: "Map broken on dev.placeos.run", reporter_email: "cam@place.technology")
      routing = environments.route(ticket, ["dev.placeos.run"], nil)
      routing.environment.should eq "dev"
      routing.reason.should contain "dev.placeos.run"
      routing.customer.should eq "place"
    end

    it "never follows a host or alias to an instance that is not the ticket's customer's" do
      pasted = SupportTicket.new(reference: "SD-1b", summary: "See https://dev.placeos.run, same on PlaceOS dev", organisation: "Baker McKenzie")
      routing = environments.route(pasted, ["dev.placeos.run"], nil)
      routing.environment.should eq "Baker production"
      routing.reason.should eq "service desk organisation Baker McKenzie"

      other = SupportTicket.new(reference: "SD-1c", summary: "Login fails on bakermckenzie.placeos.run", reporter_email: "it@nestle.com")
      environments.route(other, ["bakermckenzie.placeos.run"], nil).access?.should be_false
    end

    it "routes by an alias in the text" do
      routing = environments.route(SupportTicket.new(reference: "SD-2", summary: "Zoom broken on PlaceOS dev"), [] of String, nil)
      routing.environment.should eq "dev"
      environments.route(SupportTicket.new(reference: "SD-3", summary: "Zoom broken on PlaceOS development"), [] of String, nil).access?.should be_false
    end

    it "routes by organisation and then email domain, preferring the stage the ticket names" do
      by_organisation = SupportTicket.new(reference: "SD-4", summary: "Room 10.02 booking", organisation: "baker mckenzie")
      environments.route(by_organisation, [] of String, nil).environment.should eq "Baker production"
      environments.route(by_organisation, [] of String, "uat").environment.should eq "Baker UAT"

      by_domain = SupportTicket.new(reference: "SD-5", summary: "Room 10.17", reporter_email: "london.onsiteit@uk.bakermckenzie.com")
      routing = environments.route(by_domain, [] of String, nil)
      routing.environment.should eq "Baker production"
      routing.customer.should eq "bakermckenzie"
      routing.reason.should contain "uk.bakermckenzie.com"
    end

    it "gives no access, never a default instance, when nothing matches" do
      routing = environments.route(SupportTicket.new(reference: "SD-6", summary: "Desk booked twice", organisation: "Nestle"), [] of String, nil)
      routing.access?.should be_false
      routing.target.should be_nil
      routing.customer.should eq "Nestle"
      routing.reason.should eq "no PlaceOS instance is configured for Nestle"

      anonymous = environments.route(SupportTicket.new(reference: "SD-7", summary: "Broken", reporter_email: "someone@gmail.com"), [] of String, nil)
      anonymous.customer.should be_nil
      anonymous.reason.should contain "does not say which customer"
    end

    it "reads instances from a file and skips one without a key" do
      path = File.tempname("environments", ".json")
      File.write(path, [
        {name: "With key", uri: "https://a.placeos.run", api_key_env: "SPEC_PLACE_KEY_A", organisations: ["A"]},
        {name: "Without key", uri: "https://b.placeos.run", api_key_env: "SPEC_PLACE_KEY_MISSING"},
      ].to_json)
      ENV["SPEC_PLACE_KEY_A"] = "id.secret"
      begin
        loaded = PlaceEnvironments.from_environment_file(path)
        loaded.map(&.name).should eq ["With key"]
        loaded.first.credential.should eq "id.secret"
        loaded.first.to_json.should_not contain "id.secret"
      ensure
        ENV.delete("SPEC_PLACE_KEY_A")
        File.delete(path)
      end
    end
  end
end
