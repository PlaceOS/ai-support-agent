module AISupportAgent
  # Builds Atlassian Document Format bodies for Jira.
  class Adf
    @content = [] of JSON::Any

    def self.doc(& : Adf -> Nil) : JSON::Any
      builder = new
      yield builder
      builder.to_json_any
    end

    def heading(text : String, level : Int32 = 3) : Nil
      @content << JSON.parse({type: "heading", attrs: {level: level}, content: [{type: "text", text: text}]}.to_json)
    end

    def paragraph(text : String) : Nil
      @content << JSON.parse({type: "paragraph", content: Adf.inline(text)}.to_json)
    end

    # a paragraph that starts with a bold label
    def labelled(label : String, text : String) : Nil
      content = [JSON.parse({type: "text", text: label, marks: [{type: "strong"}]}.to_json)] + Adf.inline(" " + text)
      @content << JSON.parse({type: "paragraph", content: content}.to_json)
    end

    def bullets(items : Array(String)) : Nil
      return if items.empty?
      list = items.map { |item| {type: "listItem", content: [{type: "paragraph", content: Adf.inline(item)}]} }
      @content << JSON.parse({type: "bulletList", content: list}.to_json)
    end

    # Text nodes for `text`, with `backticked` spans marked as code.
    def self.inline(text : String) : Array(JSON::Any)
      nodes = [] of JSON::Any
      text.split('`').each_with_index do |part, index|
        next if part.empty?
        code = index.odd? && index < text.count('`')
        node = code ? {type: "text", text: part, marks: [{type: "code"}]} : {type: "text", text: part, marks: [] of NamedTuple(type: String)}
        parsed = JSON.parse(node.to_json).as_h
        parsed.delete("marks") unless code
        nodes << JSON::Any.new(parsed)
      end
      nodes.empty? ? [JSON.parse({type: "text", text: " "}.to_json)] : nodes
    end

    # bullets that start with a linked label, e.g. a ticket reference
    def linked_bullets(items : Array({String, String?, String})) : Nil
      return if items.empty?
      list = JSON.build do |json|
        json.object do
          json.field "type", "bulletList"
          json.field "content" do
            json.array do
              items.each do |label, url, text|
                json.object do
                  json.field "type", "listItem"
                  json.field "content" do
                    json.array do
                      json.object do
                        json.field "type", "paragraph"
                        json.field "content" do
                          json.array do
                            json.object do
                              json.field "type", "text"
                              json.field "text", label
                              if href = url
                                json.field "marks" { json.array { json.object { json.field "type", "link"; json.field "attrs" { json.object { json.field "href", href } } } } }
                              end
                            end
                            unless text.empty?
                              json.object do
                                json.field "type", "text"
                                json.field "text", " #{text}"
                              end
                            end
                          end
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
      @content << JSON.parse(list)
    end

    def to_json_any : JSON::Any
      JSON.parse({type: "doc", version: 1, content: @content}.to_json)
    end
  end

  # Writes what the agent found back to the service desk: an internal note on
  # the ticket with the investigation and a suggested reply, a short message
  # in the support chat space, and the Root cause field when a person resolves
  # the ticket without filling it in. Never raises; every attempt leaves a
  # delivery record on the incident.
  module TicketNotes
    extend self

    MAX_CHAT_CHARS = 3900
    MAX_ITEM_CHARS =  400
    MAX_TRAIL      =   40

    def post_note(ticket : SupportTicket, report : IncidentReport, note : JSON::Any) : ReportDeliveryRecord
      deliver(report, "jira:#{ticket.reference}:investigation") do |client|
        client.add_comment(ticket.reference, note, internal: true)
        201
      end
    end

    def post_chat(ticket : SupportTicket, report : IncidentReport, text : String) : ReportDeliveryRecord
      chat = AISupportAgent.google_chat
      attempt(report, "google-chat:#{ticket.reference}", "nothing to send", chat ? nil : "Google Chat is not configured") do
        chat.not_nil!.post(text)
      end
    end

    # Fills the ticket's Root cause field from the report when a person has resolved the ticket and left it empty.
    def record_resolution(ticket : SupportTicket, report : IncidentReport, field : String = JIRA_ROOT_CAUSE_FIELD) : ReportDeliveryRecord
      deliver(report, "jira:#{ticket.reference}:root_cause") do |client|
        current = client.fields(ticket.reference, [field])[field]?
        if current && !SupportTicket.jira_text(current).nil?
          next nil
        end
        body = Adf.doc { |adf| adf.paragraph(root_cause_text(report)) }
        client.update_fields(ticket.reference, {field => body})
        204
      end
    end

    # The internal note: what was asked, what the agent checked and found, the likely cause, what to do and a reply.
    def investigation_note(ticket : SupportTicket, triage : TicketTriage, routing : TicketRouting, investigation : TicketInvestigation,
                           findings : InvestigationFindings, report : IncidentReport) : JSON::Any
      Adf.doc do |adf|
        adf.heading("AI support agent investigation", 3)
        adf.labelled("Ticket:", "#{findings.summary} (#{kind_label(triage.kind)})")
        adf.labelled("PlaceOS access:", access_line(routing))
        adf.labelled("Likely cause (#{findings.confidence} confidence):", findings.likely_cause)
        if findings.needs_engineering?
          adf.paragraph("The evidence points to a product defect that needs an engineering fix.")
        end

        unless findings.facts.empty?
          adf.heading("What the agent found", 4)
          adf.bullets(findings.facts.map { |fact| "#{fact.observation} (#{fact.source})" })
        end
        unless findings.recommended_actions.empty?
          adf.heading("Recommended actions", 4)
          adf.bullets(findings.recommended_actions)
        end
        unless findings.questions_for_reporter.empty?
          adf.heading("Questions for the reporter", 4)
          adf.bullets(findings.questions_for_reporter)
        end
        unless findings.related_tickets.empty?
          adf.heading("Similar tickets", 4)
          adf.linked_bullets(findings.related_tickets.map { |related| {related.reference, browse_url(ticket, related.reference), related.relevance} })
        end
        if reply = findings.suggested_reply.presence
          adf.heading("Suggested reply to the reporter", 4)
          adf.paragraph(reply)
        end

        unless investigation.trail.empty?
          adf.heading("What was checked", 4)
          lines = investigation.trail.first(MAX_TRAIL).map { |entry| "#{entry.tool} #{entry.arguments}#{entry.ok ? "" : " (failed)"}" }
          lines << "and #{investigation.trail.size - MAX_TRAIL} more" if investigation.trail.size > MAX_TRAIL
          adf.bullets(lines)
        end
        adf.paragraph("Internal note from the agent (#{investigation.model}, #{investigation.trail.size} checks in #{duration(investigation.seconds)}, incident #{report.incident_id}). Everything was read-only; nothing was changed.")
      end
    end

    # The chat message: the ticket, what the agent found, the likely cause and what to do.
    # Google Chat text formatting: *bold*, _italic_, <url|label>.
    def chat_message(ticket : SupportTicket, triage : TicketTriage, routing : TicketRouting, investigation : TicketInvestigation,
                     findings : InvestigationFindings) : String
      lines = ["*#{ticket.reference} · #{chat_text(ticket.summary)}*"]
      meta = [] of String
      meta << "<#{ticket.url}|Open in Jira>" if ticket.url
      meta << chat_text(routing.customer || ticket.reporter_name || "customer unknown")
      meta << kind_label(triage.kind)
      meta << (routing.access? ? "investigated on #{routing.environment}" : "no PlaceOS access")
      lines << meta.join(" · ")
      lines << ""
      lines << "*Ticket:* #{clip(findings.summary)}"
      unless findings.facts.empty?
        lines << "*Found:*"
        findings.facts.first(5).each { |fact| lines << "• #{clip(fact.observation, 300)} _(#{clip(fact.source, 70)})_" }
      end
      lines << "*Likely cause* (#{findings.confidence} confidence): #{clip(findings.likely_cause, 600)}"
      unless findings.recommended_actions.empty?
        lines << "*Next steps:*"
        findings.recommended_actions.first(5).each { |action| lines << "• #{clip(action, 300)}" }
      end
      unless findings.questions_for_reporter.empty?
        lines << "*Ask the reporter:*"
        findings.questions_for_reporter.first(3).each { |question| lines << "• #{clip(question)}" }
      end
      unless findings.related_tickets.empty?
        related = findings.related_tickets.first(3).map do |ticket_ref|
          url = browse_url(ticket, ticket_ref.reference)
          label = url ? "<#{url}|#{ticket_ref.reference}>" : ticket_ref.reference
          "#{label} #{clip(ticket_ref.relevance, 160)}"
        end
        lines << "*Similar tickets:* " + related.join("; ")
      end
      lines << "_No PlaceOS instance is configured for this customer, so nothing on their system was checked (#{chat_text(routing.reason)})._" unless routing.access?
      lines << "_Read-only, nothing was changed. #{investigation.trail.size} checks in #{duration(investigation.seconds)}. Full note and a suggested reply are on the ticket._"
      text = lines.join("\n")
      text.size > MAX_CHAT_CHARS ? text[0, MAX_CHAT_CHARS - 1] + "…" : text
    end

    def root_cause_text(report : IncidentReport) : String
      facts = report.evidence.select(&.source.==("investigation")).first(3).map(&.message)
      cause = report.ai_summary || report.summary
      text = "Agent's assessment when the ticket arrived: #{cause.rstrip(".")}."
      text += " Evidence: #{facts.join("; ")}." unless facts.empty?
      text
    end

    private def access_line(routing : TicketRouting) : String
      if routing.access?
        "read #{routing.environment} (#{routing.uri}), chosen because #{routing.reason}"
      else
        "none, #{routing.reason}; nothing on the customer's system was checked"
      end
    end

    # Text from the ticket or the model, escaped so Google Chat shows it as written and never as a link.
    def chat_text(text : String) : String
      text.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;")
    end

    private def kind_label(kind : String) : String
      kind.tr("_", " ")
    end

    private def browse_url(ticket : SupportTicket, reference : String) : String?
      return unless reference.matches?(/\A[A-Z][A-Z0-9]+-\d+\z/)
      ticket.url.try { |url| url.sub(/\/browse\/.*\z/, "/browse/#{reference}") }
    end

    # the text on one line, cut at the last sentence end that fits when it is too long
    private def clip(text : String, size : Int32 = MAX_ITEM_CHARS) : String
      flat = chat_text(text).gsub(/\s+/, " ").strip
      return flat if flat.size <= size
      head = flat[0, size - 1]
      stop = head.rindex(/[.;!?](?:\s|$)/)
      stop && stop > size // 2 ? head[0, stop + 1] : head.rstrip + "…"
    end

    private def duration(seconds : Float64) : String
      seconds < 90 ? "#{seconds.round.to_i}s" : "#{(seconds / 60).floor.to_i}m#{(seconds % 60).round.to_i.to_s.rjust(2, '0')}s"
    end

    # Runs the write against the configured Jira client and records the outcome on the incident.
    # The block returns the HTTP status to record, or nil when there was nothing to do.
    private def deliver(report : IncidentReport, destination : String, & : JiraClient -> Int32?) : ReportDeliveryRecord
      client = AISupportAgent.jira_client
      attempt(report, destination, "the field is already filled in", client ? nil : "Jira is not configured") do
        yield client.not_nil!
      end
    end

    # Records one delivery attempt on the incident. `skipped` names why nothing is sent; otherwise the
    # block runs and returns the HTTP status to record, or nil when there was nothing to do.
    private def attempt(report : IncidentReport, destination : String, nothing_to_do : String, skipped : String?, & : -> Int32?) : ReportDeliveryRecord
      record = if skipped
                 ReportDeliveryRecord.new(incident_id: report.incident_id, status: ReportDeliveryStatus::Skipped, destination: destination, attempted_at: Time.utc, error: skipped)
               else
                 begin
                   if status = yield
                     ReportDeliveryRecord.new(incident_id: report.incident_id, status: ReportDeliveryStatus::Delivered, destination: destination, attempted_at: Time.utc, response_status: status)
                   else
                     ReportDeliveryRecord.new(incident_id: report.incident_id, status: ReportDeliveryStatus::Skipped, destination: destination, attempted_at: Time.utc, error: nothing_to_do)
                   end
                 rescue error
                   AISupportAgent::Log.warn(exception: error) { "delivery to #{destination} failed" }
                   ReportDeliveryRecord.new(incident_id: report.incident_id, status: ReportDeliveryStatus::Failed, destination: destination, attempted_at: Time.utc, response_status: http_status(error), error: "#{error.class}: #{error.message}")
                 end
               end
      AISupportAgent.deliveries.save(record)
    end

    private def http_status(error : Exception) : Int32?
      case error
      when JiraClient::Error       then error.status
      when GoogleChatClient::Error then error.status
      end
    end
  end
end
