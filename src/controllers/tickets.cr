require "crypto/subtle"

module AISupportAgent
  class Tickets < Application
    base "/api/ai-support/v1/tickets"

    # the shared token a service desk must send as `X-Ticket-Token` or `?token=`; no check when unset
    class_property webhook_token : String? = TICKET_WEBHOOK_TOKEN

    class Unauthorized < Exception
    end

    @[AC::Route::Exception(Unauthorized, status_code: HTTP::Status::UNAUTHORIZED)]
    def unauthorized(error) : CommonError
      CommonError.new(error)
    end

    @[AC::Route::Filter(:before_action, only: [:create, :jira])]
    protected def check_token
      expected = Tickets.webhook_token
      return unless expected
      provided = request.headers["X-Ticket-Token"]? || params["token"]?
      return if provided && Crypto::Subtle.constant_time_compare(provided, expected)
      raise Unauthorized.new("a valid ticket webhook token is required")
    end

    # a ticket already normalised by the caller
    @[AC::Route::POST("/", status_code: HTTP::Status::ACCEPTED)]
    def create(
      @[AC::Param::Info(description: "process the ticket before answering")]
      wait : Bool = false,
      @[AC::Param::Info(description: "investigate without recording an incident or posting anything; implies wait")]
      dry_run : Bool = false,
      @[AC::Param::Info(description: "on a dry run, investigate the ticket as it was raised: later comments and tickets are hidden")]
      as_created : Bool = false,
    ) : TicketOutcome
      handle(read { SupportTicket.from_json(request_body) }, wait, dry_run, as_created)
    end

    # a Jira Cloud webhook (issue created, updated or commented) or a Jira issue document
    @[AC::Route::POST("/jira", status_code: HTTP::Status::ACCEPTED)]
    def jira(
      @[AC::Param::Info(description: "process the ticket before answering")]
      wait : Bool = false,
      @[AC::Param::Info(description: "investigate without recording an incident or posting anything; implies wait")]
      dry_run : Bool = false,
      @[AC::Param::Info(description: "on a dry run, investigate the ticket as it was raised: later comments and tickets are hidden")]
      as_created : Bool = false,
    ) : TicketOutcome
      handle(read { SupportTicket.from_jira(request_body) }, wait, dry_run, as_created)
    end

    # the open or most recent incident for a ticket reference
    @[AC::Route::GET("/:reference")]
    def show(reference : String) : IncidentReport
      AISupportAgent.incidents.find_by_correlation_key(TicketIngest.correlation_key(reference)) ||
        raise Error::NotFound.new("no incident for ticket #{reference}")
    end

    # Processes the ticket in the background, or before answering when asked to wait or for a dry run.
    private def handle(ticket : SupportTicket, wait : Bool, dry_run : Bool, as_created : Bool) : TicketOutcome
      return AISupportAgent.ingest_ticket(ticket, deliver: false, persist: false, replay: as_created) if dry_run
      return AISupportAgent.ticket_processor.process_now(ticket) if wait
      if AISupportAgent.ticket_processor.enqueue(ticket)
        TicketOutcome.new(ticket.reference, "accepted")
      else
        TicketOutcome.new(ticket.reference, "repeat", "the ticket is already being processed")
      end
    end

    # @returns the ticket the block reads; a ticket the block rejects becomes a 422
    private def read(& : -> SupportTicket) : SupportTicket
      yield
    rescue error : ArgumentError | JSON::ParseException | TypeCastError | KeyError
      raise Error::UnprocessableEntity.new(error.message)
    end

    private def request_body : String
      request.body.try(&.gets_to_end) || ""
    end
  end
end
