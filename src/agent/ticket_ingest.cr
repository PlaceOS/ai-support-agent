module AISupportAgent
  module TicketIngest
    extend self

    def correlation_key(reference : String) : String
      "ticket:#{reference.strip.upcase}"
    end

    def severity_for(extraction : TicketExtraction) : IncidentSeverity
      case extraction.urgency
      when "critical" then IncidentSeverity::Critical
      when "high"     then IncidentSeverity::Error
      when "low"      then IncidentSeverity::Info
      else                 IncidentSeverity::Warning
      end
    end
  end
end
