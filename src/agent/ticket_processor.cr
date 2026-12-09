module AISupportAgent
  # What happened to one ticket delivery from the service desk.
  struct TicketOutcome
    include JSON::Serializable

    getter reference : String
    # accepted, ignored, investigated, failed, repeat or resolved
    getter decision : String
    getter reason : String?
    getter incident_id : String?
    getter triage : TicketTriage?
    getter routing : TicketRouting?
    getter investigation : TicketInvestigation?
    # what would be or was posted, filled in on a dry run and after delivery
    getter chat_message : String?
    getter note : String?

    def initialize(@reference : String, @decision : String, @reason : String? = nil, @incident_id : String? = nil,
                   @triage : TicketTriage? = nil, @routing : TicketRouting? = nil, @investigation : TicketInvestigation? = nil,
                   @chat_message : String? = nil, @note : String? = nil)
    end
  end

  # Takes a ticket from the service desk through triage, routing and
  # investigation, records the incident and posts the result.
  class TicketProcessor
    MAX_IMAGES      =         4
    MAX_IMAGE_BYTES = 3_500_000

    @in_flight = Set(String).new
    @guard = Mutex.new
    @slots : Channel(Nil)

    def initialize(@concurrency : Int32 = INVESTIGATION_CONCURRENCY)
      @slots = Channel(Nil).new(@concurrency)
    end

    # Processes the ticket in the background; a reference already in progress is skipped.
    # @returns whether the ticket was queued
    def enqueue(ticket : SupportTicket) : Bool
      reference = ticket.reference.upcase
      return false unless claim(reference)
      spawn(name: "ticket #{reference}") do
        @slots.send(nil)
        begin
          process(ticket)
        rescue error
          AISupportAgent::Log.error(exception: error) { "processing #{reference} failed" }
        ensure
          @slots.receive
          release(reference)
        end
      end
      true
    end

    # Processes the ticket now, unless the same reference is already being processed here.
    def process_now(ticket : SupportTicket) : TicketOutcome
      reference = ticket.reference.upcase
      return TicketOutcome.new(ticket.reference, "repeat", "the ticket is already being processed") unless claim(reference)
      begin
        process(ticket)
      ensure
        release(reference)
      end
    end

    # @param deliver post the note and the chat message
    # @param persist record the incident; a dry run does neither
    # @param replay investigate the ticket as it was raised, hiding later comments and tickets
    def process(ticket : SupportTicket, deliver : Bool = true, persist : Bool = true, replay : Bool = false) : TicketOutcome
      key = TicketIngest.correlation_key(ticket.reference)
      existing = persist ? AISupportAgent.incidents.find_by_correlation_key(key) : nil

      if existing
        if ticket.resolved?
          saved = AISupportAgent.incidents.save(existing.with_resolution_seen(Time.utc), TicketProcessor.event_for(ticket, existing.severity))
          TicketNotes.record_resolution(ticket, saved) if deliver && !existing.status.ignored? && !existing.status.escalated?
          return TicketOutcome.new(ticket.reference, "resolved", incident_id: saved.incident_id)
        end
        saved = AISupportAgent.incidents.save(existing.with_duplicate_seen(Time.utc), TicketProcessor.event_for(ticket, existing.severity))
        return TicketOutcome.new(ticket.reference, "repeat", "the ticket was already handled", saved.incident_id)
      end
      return TicketOutcome.new(ticket.reference, "ignored", "the ticket arrived already resolved") if ticket.resolved?

      ticket = refresh(ticket) || return TicketOutcome.new(ticket.reference, "ignored", "the ticket no longer exists on the service desk")
      ticket = ticket.as_created if replay
      incident_id = "aisup-#{UUID.random}"
      claim = nil.as(IncidentClaim?)
      if persist
        claim = AISupportAgent.incidents.claim(TicketProcessor.event_for(ticket, IncidentSeverity::Warning), incident_id)
        if claim && !claim.acquired?
          return TicketOutcome.new(ticket.reference, "repeat", "another delivery of the ticket is being processed", claim.incident_id)
        end
        incident_id = claim.try(&.incident_id) || incident_id
      end
      heartbeat = claim.try { |held| IncidentClaimHeartbeat.new(AISupportAgent.incidents, held) }
      begin
        investigate(ticket, incident_id, claim, deliver, persist, replay)
      ensure
        heartbeat.try(&.stop)
      end
    end

    private def investigate(ticket : SupportTicket, incident_id : String, claim : IncidentClaim?, deliver : Bool, persist : Bool, replay : Bool) : TicketOutcome
      token = claim.try(&.token)
      triage = AISupportAgent.ticket_triager.triage(ticket)
      hints = TicketExtractor.deterministic(ticket)
      severity = TicketIngest.severity_for(hints)

      unless triage.actionable?
        report = TicketReports.ignored(incident_id, ticket, triage, severity)
        AISupportAgent.incidents.save(report, TicketProcessor.event_for(ticket, severity, triage), claim_token: token) if persist
        AISupportAgent::Log.info { "#{ticket.reference} ignored: #{triage.kind}, #{triage.reason}" }
        return TicketOutcome.new(ticket.reference, "ignored", triage.reason, persist ? report.incident_id : nil, triage)
      end

      routing = AISupportAgent.place_environments.route(ticket, hints.hosts, hints.environment)
      images = images_for(ticket)
      investigation = AISupportAgent.ticket_investigator.investigate(ticket, triage, routing, hints, images, replay ? ticket.created_at : nil)
      report = TicketReports.investigated(incident_id, ticket, triage, routing, investigation, severity)
      if persist
        AISupportAgent.incidents.save(report, TicketProcessor.event_for(ticket, severity, triage, routing), claim_token: token)
        AISupportAgent.agent_runs.save(report)
      end

      unless findings = investigation.findings
        AISupportAgent::Log.warn { "#{ticket.reference} was not investigated: #{investigation.error}" }
        return TicketOutcome.new(ticket.reference, "failed", investigation.error, persist ? report.incident_id : nil, triage, routing, investigation)
      end

      chat = TicketNotes.chat_message(ticket, triage, routing, investigation, findings)
      note = TicketNotes.investigation_note(ticket, triage, routing, investigation, findings, report)
      if deliver
        TicketNotes.post_note(ticket, report, note)
        TicketNotes.post_chat(ticket, report, chat)
      end
      TicketOutcome.new(ticket.reference, "investigated", nil, persist ? report.incident_id : nil, triage, routing, investigation,
        chat, SupportTicket.jira_text(note))
    end

    # The ticket as the service desk holds it now: webhooks can arrive before the
    # organisation is set and carry no attachment ids, so the issue is read again.
    # @returns nil when the service desk no longer has the ticket
    private def refresh(ticket : SupportTicket) : SupportTicket?
      return ticket unless jira = AISupportAgent.jira_client
      return ticket unless ticket.reference.matches?(/\A[A-Z][A-Z0-9]+-\d+\z/)
      fresh = SupportTicket.from_jira(jira.issue(ticket.reference))
      fresh.with_event(ticket.event || "created")
    rescue error : JiraClient::Error
      return nil if error.status == 404
      AISupportAgent::Log.warn(exception: error) { "could not read #{ticket.reference} from Jira; using the webhook copy" }
      ticket
    rescue error
      AISupportAgent::Log.warn(exception: error) { "could not read #{ticket.reference} from Jira; using the webhook copy" }
      ticket
    end

    private def images_for(ticket : SupportTicket) : Array(ImageInput)
      jira = AISupportAgent.jira_client
      return [] of ImageInput unless jira
      ticket.attachments.select(&.image?).last(MAX_IMAGES).compact_map do |attachment|
        id = attachment.id || next
        next if (attachment.size || 0) > MAX_IMAGE_BYTES
        bytes = jira.attachment(id, MAX_IMAGE_BYTES) rescue nil
        bytes.try { |data| ImageInput.new(attachment.mime_type.not_nil!, data) }
      end
    end

    def self.event_for(ticket : SupportTicket, severity : IncidentSeverity, triage : TicketTriage? = nil, routing : TicketRouting? = nil) : IncidentEvent
      IncidentEvent.new(
        source: IncidentSource::Ticket,
        severity: severity,
        correlation_key: TicketIngest.correlation_key(ticket.reference),
        payload: JSON.parse({ticket: ticket, triage: triage, routing: routing, status: ticket.resolved? ? "resolved" : "open", event: ticket.event}.to_json)
      )
    end

    private def claim(reference : String) : Bool
      @guard.synchronize do
        return false if @in_flight.includes?(reference)
        @in_flight << reference
        true
      end
    end

    private def release(reference : String) : Nil
      @guard.synchronize { @in_flight.delete(reference) }
    end
  end

  # Builds the incident a ticket is recorded as.
  module TicketReports
    extend self

    def ignored(incident_id : String, ticket : SupportTicket, triage : TicketTriage, severity : IncidentSeverity) : IncidentReport
      IncidentReport.new(
        incident_id: incident_id,
        status: IncidentStatus::Ignored,
        summary: "#{ticket.reference} #{ticket.summary}: not acted on (#{triage.kind}: #{triage.reason})",
        classification: DiagnosticClassification.new("ticket_#{triage.kind}"),
        confidence: 0.0,
        severity: severity,
        source: IncidentSource::Ticket,
        correlation_key: TicketIngest.correlation_key(ticket.reference),
        created_at: Time.utc,
        evidence: [ticket_evidence(ticket, triage, nil)],
        actions_taken: [] of String,
        next_steps: [] of String,
        investigation: [InvestigationStep.new(name: "triage", status: InvestigationStepStatus::Completed, summary: "#{triage.kind} by #{triage.method}: #{triage.reason}", evidence_count: 1)]
      )
    end

    def investigated(incident_id : String, ticket : SupportTicket, triage : TicketTriage, routing : TicketRouting, investigation : TicketInvestigation, severity : IncidentSeverity) : IncidentReport
      findings = investigation.findings
      evidence = [ticket_evidence(ticket, triage, routing)]
      findings.try &.facts.each do |fact|
        evidence << Evidence.new(source: "investigation", message: fact.observation, data: JSON.parse({source: fact.source}.to_json))
      end
      evidence << Evidence.new(
        source: "investigation_run",
        message: "#{investigation.provider} #{investigation.model}: #{investigation.trail.size} tool calls in #{investigation.seconds}s",
        data: JSON.parse({provider: investigation.provider, model: investigation.model, input_tokens: investigation.input_tokens, output_tokens: investigation.output_tokens, error: investigation.error}.to_json)
      )
      steps = [InvestigationStep.new(name: "triage", status: InvestigationStepStatus::Completed, summary: "#{triage.kind} by #{triage.method}: #{triage.reason}", evidence_count: 1)]
      steps << InvestigationStep.new(name: "routing", status: InvestigationStepStatus::Completed, summary: routing.access? ? "#{routing.environment}: #{routing.reason}" : "no PlaceOS access: #{routing.reason}", evidence_count: 0)
      investigation.trail.each do |entry|
        steps << InvestigationStep.new(name: "tool:#{entry.tool}", status: entry.ok ? InvestigationStepStatus::Completed : InvestigationStepStatus::Failed, summary: entry.arguments, evidence_count: 0)
      end

      IncidentReport.new(
        incident_id: incident_id,
        status: findings ? IncidentStatus::Open : IncidentStatus::Escalated,
        summary: findings.try(&.summary) || "#{ticket.reference} #{ticket.summary}: not investigated (#{investigation.error})",
        classification: DiagnosticClassification.new("ticket_#{triage.kind}"),
        confidence: findings.try(&.confidence_score) || 0.0,
        severity: severity,
        source: IncidentSource::Ticket,
        correlation_key: TicketIngest.correlation_key(ticket.reference),
        created_at: Time.utc,
        evidence: evidence,
        actions_taken: [] of String,
        next_steps: findings.try(&.recommended_actions) || [] of String,
        investigation: steps,
        ai_summary: findings.try(&.likely_cause)
      )
    end

    private def ticket_evidence(ticket : SupportTicket, triage : TicketTriage, routing : TicketRouting?) : Evidence
      Evidence.new(
        source: "ticket",
        message: "Service desk ticket #{ticket.reference}: #{ticket.summary}",
        data: JSON.parse({ticket: {reference: ticket.reference, summary: ticket.summary, organisation: ticket.organisation, reporter: ticket.reporter_name, request_type: ticket.request_type, url: ticket.url}, triage: triage, routing: routing}.to_json)
      )
    end
  end
end
