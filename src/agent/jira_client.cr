require "base64"
require "http/client"

module AISupportAgent
  # Minimal Jira Cloud REST v3 client: comments and fields on an issue.
  class JiraClient
    class Error < Exception
      getter status : Int32?

      def initialize(message : String, @status : Int32? = nil)
        super(message)
      end
    end

    getter base : URI

    def self.from_environment : JiraClient?
      url = JIRA_URL
      email = JIRA_EMAIL
      token = JIRA_API_TOKEN
      return unless url && email && token

      new(url, email, token)
    end

    def initialize(base : String, @email : String, @token : String, @timeout : Time::Span = 10.seconds)
      @base = URI.parse(base.rstrip('/'))
    end

    # Adds a comment. An internal comment is visible to agents only in Jira Service Management.
    def add_comment(key : String, body : JSON::Any, internal : Bool = true) : JSON::Any
      request = JSON.build do |json|
        json.object do
          json.field "body" { body.to_json(json) }
          if internal
            json.field "properties" do
              json.array do
                json.object do
                  json.field "key", "sd.public.comment"
                  json.field "value" { json.object { json.field "internal", true } }
                end
              end
            end
          end
        end
      end
      status, response = exec("POST", "/rest/api/3/issue/#{URI.encode_path_segment(key)}/comment", request)
      raise Error.new("Jira returned HTTP #{status} adding a comment to #{key}", status) unless status == 201
      JSON.parse(response)
    end

    # The requested fields of an issue, by field id.
    def fields(key : String, names : Array(String)) : Hash(String, JSON::Any)
      path = "/rest/api/3/issue/#{URI.encode_path_segment(key)}?fields=#{URI.encode_www_form(names.join(","))}"
      status, response = exec("GET", path)
      raise Error.new("Jira returned HTTP #{status} reading #{key}", status) unless status == 200
      JSON.parse(response)["fields"]?.try(&.as_h?) || {} of String => JSON::Any
    end

    def update_fields(key : String, fields : Hash(String, JSON::Any)) : Nil
      status, response = exec("PUT", "/rest/api/3/issue/#{URI.encode_path_segment(key)}", {fields: fields}.to_json)
      raise Error.new("Jira returned HTTP #{status} updating #{key}: #{response[0, 300]}", status) unless status == 204
    end

    def browse_url(key : String) : String
      "#{base}/browse/#{key}"
    end

    ISSUE_FIELDS = %w(summary description status resolution priority issuetype reporter created comment attachment customfield_10002 customfield_10024 customfield_10035)

    # The issue document as `GET /rest/api/3/issue/:key` returns it, with the fields a ticket is read from.
    def issue(key : String) : String
      path = "/rest/api/3/issue/#{URI.encode_path_segment(key)}?fields=#{URI.encode_www_form(ISSUE_FIELDS.join(","))}"
      status, response = exec("GET", path)
      raise Error.new("Jira returned HTTP #{status} reading #{key}", status) unless status == 200
      response
    end

    # Issues matching a JQL query, newest first, each with the requested fields.
    def search(jql : String, fields : Array(String), limit : Int32 = 10) : Array(JSON::Any)
      query = URI::Params.encode({"jql" => jql, "fields" => fields.join(","), "maxResults" => limit.to_s})
      status, response = exec("GET", "/rest/api/3/search/jql?#{query}")
      raise Error.new("Jira returned HTTP #{status} searching: #{response[0, 300]}", status) unless status == 200
      JSON.parse(response)["issues"]?.try(&.as_a?) || [] of JSON::Any
    end

    # An attachment's bytes, at most `limit`. Jira redirects the download to its
    # media store with a signed URL, which is fetched without credentials.
    def attachment(id : String, limit : Int32 = 5_000_000) : Bytes?
      response = request("GET", "/rest/api/3/attachment/content/#{URI.encode_path_segment(id)}", accept: "*/*")
      if response.status_code.in?(301, 302, 303, 307, 308) && (location = response.headers["Location"]?)
        uri = URI.parse(location)
        media = HTTP::Client.new(uri)
        media.connect_timeout = @timeout
        media.read_timeout = 30.seconds
        begin
          response = media.get(uri.request_target)
        ensure
          media.close
        end
      end
      return unless response.success?
      body = response.body.to_slice
      body.size > limit ? nil : body
    end

    private def exec(method : String, path : String, body : String? = nil) : {Int32, String}
      response = request(method, path, body)
      {response.status_code, response.body}
    end

    private def request(method : String, path : String, body : String? = nil, accept : String = "application/json") : HTTP::Client::Response
      client = HTTP::Client.new(base)
      client.connect_timeout = @timeout
      client.read_timeout = @timeout
      client.write_timeout = @timeout
      headers = HTTP::Headers{
        "Authorization" => "Basic " + Base64.strict_encode("#{@email}:#{@token}"),
        "Accept"        => accept,
        "Content-Type"  => "application/json",
      }
      client.exec(method, path, headers, body)
    ensure
      client.try(&.close)
    end
  end
end
