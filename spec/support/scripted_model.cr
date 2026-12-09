module AISupportAgent
  # A model whose replies are scripted in order, across every session it opens.
  # An exception in the script is raised instead of replying.
  class ScriptedModel < ChatModel
    getter sessions = [] of ScriptedSession
    getter model : String
    getter provider : String

    def initialize(@script : Array(ModelTurn | Exception), @provider : String = "scripted", @model : String = "scripted-1")
    end

    def session(system : String, tools : Array(ToolSpec), effort : String) : ChatSession
      ScriptedSession.new(self, system, tools, effort).tap { |session| @sessions << session }
    end

    def next_turn : ModelTurn
      raise ModelError.new("the script is exhausted") if @script.empty?
      case reply = @script.shift
      in ModelTurn then reply
      in Exception then raise reply
      end
    end

    def self.call(name : String, input, id : String = "call-#{Random.rand(1_000_000)}") : ModelTurn
      ModelTurn.new("", [ToolCall.new(id, name, JSON.parse(input.to_json))], "tool_use", 100_i64, 10_i64)
    end

    def self.calls(*calls) : ModelTurn
      ModelTurn.new("", calls.map { |id, name, input| ToolCall.new(id, name, JSON.parse(input.to_json)) }.to_a, "tool_use")
    end

    def self.text(text : String) : ModelTurn
      ModelTurn.new(text, [] of ToolCall, "end_turn")
    end

    def self.submit(findings = SAMPLE_FINDINGS) : ModelTurn
      call(InvestigationTools::SUBMIT, findings, "submit")
    end

    SAMPLE_FINDINGS = {
      summary:                "Room 10.02 shows only one of two back-to-back bookings.",
      facts:                  [{observation: "The Bookings module of sys-1 reports bookings=[] at 11:00.", source: "placeos_read modules_state mod-1"}],
      likely_cause:           "The room mailbox declined the second meeting.",
      confidence:             "medium",
      recommended_actions:    ["Check the second meeting in the room mailbox `room1002@example.com`."],
      questions_for_reporter: ["Was the second meeting edited after it was accepted?"],
      related_tickets:        [{reference: "SD-8387", relevance: "Same customer, bookings dropping."}],
      suggested_reply:        "Hi Tracey, we are checking the room calendar for the second meeting.",
      needs_engineering:      false,
    }
  end

  class ScriptedSession < ChatSession
    getter system : String
    getter tools : Array(ToolSpec)
    getter effort : String
    getter texts = [] of String
    getter outputs = [] of ToolOutput
    getter images = [] of ImageInput

    def initialize(@scripted : ScriptedModel, @system : String, @tools : Array(ToolSpec), @effort : String)
    end

    def provider : String
      @scripted.provider
    end

    def model : String
      @scripted.model
    end

    def start(text : String, images : Array(ImageInput) = [] of ImageInput) : ModelTurn
      @texts << text
      @images.concat(images)
      @scripted.next_turn
    end

    def continue(outputs : Array(ToolOutput), note : String? = nil) : ModelTurn
      @outputs.concat(outputs)
      note.try { |text| @texts << text }
      @scripted.next_turn
    end

    def say(text : String) : ModelTurn
      @texts << text
      @scripted.next_turn
    end
  end

  def self.triage_turn(kind : String, reason : String = "spec") : ModelTurn
    ScriptedModel.call(TicketTriager::TRIAGE_TOOL.name, {kind: kind, reason: reason}, "triage")
  end

  # Runs the block with the ticket pipeline's collaborators replaced, restoring them afterwards.
  def self.with_ticket_pipeline(
    triager : TicketTriager = TicketTriager.new,
    investigator : TicketInvestigator = TicketInvestigator.new(nil),
    environments : PlaceEnvironments = PlaceEnvironments.new([] of PlaceEnvironment),
    jira : JiraClient? = nil,
    chat : GoogleChatClient? = nil,
    &
  )
    previous = {AISupportAgent.ticket_triager, AISupportAgent.ticket_investigator, AISupportAgent.place_environments, AISupportAgent.jira_client, AISupportAgent.google_chat}
    AISupportAgent.ticket_triager = triager
    AISupportAgent.ticket_investigator = investigator
    AISupportAgent.place_environments = environments
    AISupportAgent.jira_client = jira
    AISupportAgent.google_chat = chat
    yield
  ensure
    if saved = previous
      AISupportAgent.ticket_triager, AISupportAgent.ticket_investigator, AISupportAgent.place_environments, AISupportAgent.jira_client, AISupportAgent.google_chat = saved
    end
  end
end
