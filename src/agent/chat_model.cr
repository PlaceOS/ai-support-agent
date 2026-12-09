require "base64"
require "http/client"
require "json"

module AISupportAgent
  # A tool the model may call: `input_schema` is a JSON schema object.
  record ToolSpec, name : String, description : String, input_schema : JSON::Any

  record ToolCall, id : String, name : String, input : JSON::Any

  # What the agent sends back for one tool call.
  record ToolOutput, call_id : String, content : String, error : Bool = false

  # An image passed to the model with the opening message.
  record ImageInput, media_type : String, data : Bytes

  # One reply from the model.
  # `stop` is end_turn, tool_use, max_tokens or refusal.
  record ModelTurn, text : String, tool_calls : Array(ToolCall), stop : String, input_tokens : Int64 = 0_i64, output_tokens : Int64 = 0_i64

  class ModelError < Exception
    getter status : Int32?
    getter? retryable : Bool

    def initialize(message : String, @status : Int32? = nil, @retryable : Bool = false)
      super(message)
    end
  end

  # A conversation with a model that can call tools. Each session keeps its own
  # provider-shaped transcript, appended to and never edited.
  abstract class ChatSession
    abstract def provider : String
    abstract def model : String

    # Sends the opening user message.
    abstract def start(text : String, images : Array(ImageInput) = [] of ImageInput) : ModelTurn

    # Sends the outputs for every tool call of the last turn, plus an optional note.
    abstract def continue(outputs : Array(ToolOutput), note : String? = nil) : ModelTurn

    # Sends a plain user message after a turn that called no tools.
    abstract def say(text : String) : ModelTurn
  end

  # Opens sessions against one provider.
  abstract class ChatModel
    abstract def provider : String
    abstract def model : String
    abstract def session(system : String, tools : Array(ToolSpec), effort : String) : ChatSession
  end

  module ModelHTTP
    RETRY_STATUSES = {408, 409, 425, 429, 500, 502, 503, 504, 529}

    # the wait before the first retry; it doubles for each one after
    class_property backoff : Time::Span = 2.seconds

    # Posts JSON, retrying transport failures and retryable statuses with backoff.
    # @returns the parsed response body; raises `ModelError` otherwise
    def self.post(url : String, headers : HTTP::Headers, body : String, timeout : Time::Span, attempts : Int32 = 3, label : String = "model") : JSON::Any
      uri = URI.parse(url)
      last_error = nil.as(ModelError?)
      attempts.times do |attempt|
        sleep backoff * (2 ** (attempt - 1)) if attempt > 0
        client = HTTP::Client.new(uri)
        client.connect_timeout = 20.seconds
        client.read_timeout = timeout
        client.write_timeout = 60.seconds
        begin
          response = client.post(uri.request_target, headers: headers, body: body)
          if response.success?
            return JSON.parse(response.body)
          end
          error = ModelError.new("#{label} returned HTTP #{response.status_code}: #{response.body[0, 400]}", response.status_code, RETRY_STATUSES.includes?(response.status_code))
          raise error unless error.retryable?
          last_error = error
        rescue error : IO::Error | Socket::Error | OpenSSL::Error
          last_error = ModelError.new("#{label} request failed: #{error.class}: #{error.message}", retryable: true)
        ensure
          client.close
        end
        AISupportAgent::Log.info { "#{last_error.try(&.message)}; retrying" }
      end
      raise last_error || ModelError.new("#{label} request failed")
    end
  end

  # Claude over the Messages API.
  class ClaudeModel < ChatModel
    API_VERSION = "2026-10-21"
    # refusal fallbacks chosen by the API, see the Messages API docs on refusals
    FALLBACK_BETA = "server-side-fallback-2026-07-01"

    getter model : String

    def self.from_environment : ClaudeModel?
      ANTHROPIC_API_KEY.try { |key| new(key, ANTHROPIC_MODEL, ANTHROPIC_BASE_URL, ANTHROPIC_WORKSPACE_ID) }
    end

    def initialize(@api_key : String, @model : String = ANTHROPIC_MODEL, @base_url : String = ANTHROPIC_BASE_URL, @workspace_id : String? = nil, @timeout : Time::Span = 10.minutes)
    end

    def provider : String
      "anthropic"
    end

    def session(system : String, tools : Array(ToolSpec), effort : String) : ChatSession
      ClaudeSession.new(self, system, tools, effort)
    end

    # @returns the response of one Messages API request
    def create(body : JSON::Any) : JSON::Any
      headers = HTTP::Headers{
        "x-api-key"         => @api_key,
        "anthropic-version" => API_VERSION,
        "anthropic-beta"    => FALLBACK_BETA,
        "content-type"      => "application/json",
      }
      @workspace_id.try { |id| headers["anthropic-workspace-id"] = id }
      ModelHTTP.post("#{@base_url.rstrip('/')}/v1/messages", headers, body.to_json, @timeout, label: "Claude")
    end
  end

  class ClaudeSession < ChatSession
    MAX_TOKENS = 32_000

    @messages = [] of JSON::Any

    def initialize(@claude : ClaudeModel, @system : String, @tools : Array(ToolSpec), @effort : String)
    end

    def provider : String
      @claude.provider
    end

    def model : String
      @claude.model
    end

    def start(text : String, images : Array(ImageInput) = [] of ImageInput) : ModelTurn
      content = images.map do |image|
        JSON.parse({type: "image", source: {type: "base64", media_type: image.media_type, data: Base64.strict_encode(image.data)}}.to_json)
      end
      content << JSON.parse({type: "text", text: text}.to_json)
      exchange(JSON.parse({role: "user", content: content}.to_json))
    end

    def continue(outputs : Array(ToolOutput), note : String? = nil) : ModelTurn
      content = outputs.map do |output|
        JSON.parse({type: "tool_result", tool_use_id: output.call_id, content: output.content, is_error: output.error}.to_json)
      end
      note.try { |text| content << JSON.parse({type: "text", text: text}.to_json) }
      exchange(JSON.parse({role: "user", content: content}.to_json))
    end

    def say(text : String) : ModelTurn
      exchange(JSON.parse({role: "user", content: [{type: "text", text: text}]}.to_json))
    end

    private def exchange(message : JSON::Any) : ModelTurn
      @messages << message
      body = JSON.build do |json|
        json.object do
          json.field "model", @claude.model
          json.field "max_tokens", MAX_TOKENS
          json.field "system", @system
          json.field "thinking" { json.object { json.field "type", "adaptive" } }
          json.field "output_config" { json.object { json.field "effort", @effort } }
          json.field "fallbacks", "default"
          json.field "cache_control" { json.object { json.field "type", "ephemeral" } }
          json.field "tools" do
            json.array do
              @tools.each do |tool|
                json.object do
                  json.field "name", tool.name
                  json.field "description", tool.description
                  json.field "input_schema", tool.input_schema
                end
              end
            end
          end
          json.field "messages", @messages
        end
      end
      response = @claude.create(JSON.parse(body))
      content = response["content"]?.try(&.as_a?) || [] of JSON::Any
      @messages << JSON.parse({role: "assistant", content: content}.to_json)

      text = content.compact_map { |block| block["text"]?.try(&.as_s?) if block["type"]?.try(&.as_s?) == "text" }.join("\n")
      calls = content.compact_map do |block|
        next unless block["type"]?.try(&.as_s?) == "tool_use"
        ToolCall.new(block["id"].as_s, block["name"].as_s, block["input"]? || JSON::Any.new({} of String => JSON::Any))
      end
      usage = response["usage"]?
      ModelTurn.new(
        text: text,
        tool_calls: calls,
        stop: response["stop_reason"]?.try(&.as_s?) || "end_turn",
        input_tokens: usage.try(&.["input_tokens"]?).try(&.as_i64?) || 0_i64,
        output_tokens: usage.try(&.["output_tokens"]?).try(&.as_i64?) || 0_i64
      )
    end
  end

  # An OpenAI model over the Responses API, used when Claude is not configured or fails.
  class OpenAIModel < ChatModel
    getter model : String

    def self.from_environment : OpenAIModel?
      OPENAI_API_KEY.try { |key| new(key, INVESTIGATION_OPENAI_MODEL, INVESTIGATION_OPENAI_BASE) }
    end

    def initialize(@api_key : String, @model : String, @base_url : String = "https://api.openai.com/v1", @timeout : Time::Span = 10.minutes)
    end

    def provider : String
      "openai"
    end

    def session(system : String, tools : Array(ToolSpec), effort : String) : ChatSession
      OpenAISession.new(self, system, tools, effort)
    end

    def create(body : String) : JSON::Any
      headers = HTTP::Headers{"Authorization" => "Bearer #{@api_key}", "Content-Type" => "application/json"}
      ModelHTTP.post("#{@base_url.rstrip('/')}/responses", headers, body, @timeout, label: "OpenAI")
    end
  end

  # Each request continues from the previous response, which OpenAI keeps.
  class OpenAISession < ChatSession
    @previous : String? = nil

    def initialize(@openai : OpenAIModel, @system : String, @tools : Array(ToolSpec), @effort : String)
    end

    def provider : String
      @openai.provider
    end

    def model : String
      @openai.model
    end

    def start(text : String, images : Array(ImageInput) = [] of ImageInput) : ModelTurn
      parts = [JSON.parse({type: "input_text", text: text}.to_json)]
      images.each do |image|
        parts << JSON.parse({type: "input_image", image_url: "data:#{image.media_type};base64,#{Base64.strict_encode(image.data)}"}.to_json)
      end
      exchange([JSON.parse({role: "user", content: parts}.to_json)])
    end

    def continue(outputs : Array(ToolOutput), note : String? = nil) : ModelTurn
      items = outputs.map do |output|
        JSON.parse({type: "function_call_output", call_id: output.call_id, output: output.error ? "ERROR: #{output.content}" : output.content}.to_json)
      end
      note.try { |text| items << JSON.parse({role: "user", content: text}.to_json) }
      exchange(items)
    end

    def say(text : String) : ModelTurn
      exchange([JSON.parse({role: "user", content: text}.to_json)])
    end

    private def exchange(items : Array(JSON::Any)) : ModelTurn
      body = JSON.build do |json|
        json.object do
          json.field "model", @openai.model
          json.field "instructions", @system
          json.field "input", items
          json.field "previous_response_id", @previous if @previous
          json.field "reasoning" { json.object { json.field "effort", @effort.in?("low", "medium", "high") ? @effort : "high" } }
          json.field "tools" do
            json.array do
              @tools.each do |tool|
                json.object do
                  json.field "type", "function"
                  json.field "name", tool.name
                  json.field "description", tool.description
                  json.field "parameters", tool.input_schema
                end
              end
            end
          end
        end
      end
      response = @openai.create(body)
      @previous = response["id"]?.try(&.as_s?)
      output = response["output"]?.try(&.as_a?) || [] of JSON::Any

      calls = output.compact_map do |item|
        next unless item["type"]?.try(&.as_s?) == "function_call"
        arguments = item["arguments"]?.try(&.as_s?) || "{}"
        input = JSON.parse(arguments) rescue JSON::Any.new({"unparsed" => JSON::Any.new(arguments)})
        ToolCall.new(item["call_id"].as_s, item["name"].as_s, input)
      end
      text = output.select { |item| item["type"]?.try(&.as_s?) == "message" }.flat_map do |item|
        (item["content"]?.try(&.as_a?) || [] of JSON::Any).compact_map { |part| part["text"]?.try(&.as_s?) }
      end.join("\n")
      refused = output.any? { |item| (item["content"]?.try(&.as_a?) || [] of JSON::Any).any? { |part| part["type"]?.try(&.as_s?) == "refusal" } }
      stop = if refused
               "refusal"
             elsif !calls.empty?
               "tool_use"
             elsif response["status"]?.try(&.as_s?) == "incomplete"
               "max_tokens"
             else
               "end_turn"
             end
      usage = response["usage"]?
      ModelTurn.new(
        text: text,
        tool_calls: calls,
        stop: stop,
        input_tokens: usage.try(&.["input_tokens"]?).try(&.as_i64?) || 0_i64,
        output_tokens: usage.try(&.["output_tokens"]?).try(&.as_i64?) || 0_i64
      )
    end
  end
end
