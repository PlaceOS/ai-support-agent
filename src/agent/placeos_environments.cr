require "json"
require "uri"

module AISupportAgent
  # A PlaceOS instance the agent holds an API key for, and how tickets are matched to it.
  #
  # The environments file is a JSON array of these objects. `api_key_env` names an
  # environment variable holding the key, so the file itself carries no secret:
  #
  # ```json
  # [{"name": "Baker McKenzie production", "uri": "https://bakermckenzie.placeos.run",
  #   "api_key_env": "PLACE_API_KEY_BAKER", "stage": "production",
  #   "organisations": ["Baker McKenzie"], "email_domains": ["bakermckenzie.com"],
  #   "hosts": ["bakermckenzie.placeos.run"], "aliases": ["Baker McKenzie production"]}]
  # ```
  #
  # `aliases` are names people use for the instance in tickets, matched as whole words.
  # `mcp: false` reads the instance through its REST API even where it has MCP servers.
  struct PlaceEnvironment
    include JSON::Serializable

    getter name : String
    getter uri : String
    getter api_key_env : String? = nil
    @[JSON::Field(ignore_serialize: true)]
    getter api_secret : String? = nil
    getter stage : String = "production"
    getter organisations : Array(String) = [] of String
    getter email_domains : Array(String) = [] of String
    getter hosts : Array(String) = [] of String
    getter aliases : Array(String) = [] of String
    getter? insecure : Bool = false
    getter? mcp : Bool = true

    def initialize(@name : String, @uri : String, @api_secret : String? = nil, @api_key_env : String? = nil, @stage : String = "production",
                   @organisations : Array(String) = [] of String, @email_domains : Array(String) = [] of String,
                   @hosts : Array(String) = [] of String, @aliases : Array(String) = [] of String, @insecure : Bool = false,
                   @mcp : Bool = true)
    end

    # the API key, from `api_key_env` when one is named
    def credential : String?
      api_secret || api_key_env.try { |variable| ENV[variable]?.presence }
    end

    # every host name this instance answers on, lower case
    def all_hosts : Array(String)
      own = URI.parse(uri).host
      (hosts + [own].compact).map(&.downcase).uniq
    end

    def engine_mcp : PlaceOSMCP
      PlaceOSMCP.new("#{uri.rstrip('/')}/api/engine/v2/mcp", credential.not_nil!, insecure?)
    end

    def workplace_mcp : PlaceOSMCP
      PlaceOSMCP.new("#{uri.rstrip('/')}/api/staff/v1/mcp", credential.not_nil!, insecure?)
    end

    def rest : PlaceOSRest
      PlaceOSRest.new(uri.rstrip('/'), credential.not_nil!, insecure?)
    end
  end

  # Which instance a ticket is about, and who the customer is. `environment` is
  # nil when the agent holds no key for the customer's instance.
  struct TicketRouting
    include JSON::Serializable

    getter customer : String?
    getter environment : String?
    getter uri : String?
    getter reason : String

    @[JSON::Field(ignore: true)]
    getter target : PlaceEnvironment? = nil

    def initialize(@customer : String?, @target : PlaceEnvironment?, @reason : String)
      @environment = @target.try(&.name)
      @uri = @target.try(&.uri)
    end

    def access? : Bool
      !@target.nil?
    end
  end

  class PlaceEnvironments
    getter all : Array(PlaceEnvironment)

    def self.from_environment : PlaceEnvironments
      environments = PLACEOS_ENVIRONMENTS_FILE.try { |path| from_environment_file(path) } || [] of PlaceEnvironment
      if (uri = ENV["PLACE_URI"]?.presence) && (secret = ENV["PLACE_API_KEY"]?.presence)
        unless environments.any? { |environment| environment.uri.rstrip('/') == uri.rstrip('/') }
          environments << PlaceEnvironment.new(
            name: URI.parse(uri).host || uri,
            uri: uri,
            api_secret: secret,
            stage: "production",
            organisations: PLACE_ORGANISATIONS,
            email_domains: PLACE_EMAIL_DOMAINS,
            aliases: PLACE_ALIASES,
            insecure: AISupportAgent.boolean_environment("PLACE_INSECURE")
          )
        end
      end
      new(environments)
    end

    # The instances listed in an environments file that have an API key.
    def self.from_environment_file(path : String) : Array(PlaceEnvironment)
      Array(PlaceEnvironment).from_json(File.read(path)).select do |environment|
        environment.credential.tap { |key| AISupportAgent::Log.warn { "no API key for PlaceOS environment #{environment.name}; it is skipped" } unless key }
      end
    rescue error
      AISupportAgent::Log.error(exception: error) { "could not read the PlaceOS environments file #{path}" }
      [] of PlaceEnvironment
    end

    def initialize(@all : Array(PlaceEnvironment))
    end

    # Matches a ticket to an instance by a host the ticket names, then by a name
    # people use for the instance, then by the service desk organisation, then
    # by the reporter's email domain. A customer with several instances gets
    # the one whose stage the ticket names, production otherwise. Nothing
    # matched means no access, never a default.
    def route(ticket : SupportTicket, hosts : Array(String), stage : String?) : TicketRouting
      customer = ticket.organisation || PlaceEnvironments.company_of(ticket.reporter_email)

      hosts.each do |host|
        if found = @all.find { |environment| environment.all_hosts.includes?(host.downcase) }
          next unless belongs?(found, ticket)
          return TicketRouting.new(customer || found.organisations.first?, found, "the ticket names #{host}")
        end
      end

      text = ticket.text
      @all.each do |environment|
        if name = environment.aliases.find { |candidate| text.matches?(/\b#{Regex.escape(candidate)}\b/i) }
          next unless belongs?(environment, ticket)
          return TicketRouting.new(customer || environment.organisations.first?, environment, "the ticket mentions #{name}")
        end
      end

      if organisation = ticket.organisation
        matches = @all.select { |environment| environment.organisations.any? { |name| name.compare(organisation, case_insensitive: true) == 0 } }
        if found = pick(matches, stage)
          return TicketRouting.new(customer, found, "service desk organisation #{organisation}")
        end
      end

      if domain = PlaceEnvironments.domain_of(ticket.reporter_email)
        matches = @all.select { |environment| environment.email_domains.any? { |name| domain == name || domain.ends_with?(".#{name}") } }
        if found = pick(matches, stage)
          return TicketRouting.new(customer, found, "reporter email domain #{domain}")
        end
      end

      reason = customer ? "no PlaceOS instance is configured for #{customer}" : "the ticket does not say which customer or instance it is about"
      TicketRouting.new(customer, nil, reason)
    end

    # Whether an instance found by a host or name in the text can belong to the
    # ticket's customer: an organisation or reporter domain the ticket has must
    # be one the instance lists.
    private def belongs?(environment : PlaceEnvironment, ticket : SupportTicket) : Bool
      if organisation = ticket.organisation
        return environment.organisations.any? { |name| name.compare(organisation, case_insensitive: true) == 0 }
      end
      domain = PlaceEnvironments.domain_of(ticket.reporter_email)
      return true if domain.nil? || environment.email_domains.empty?
      environment.email_domains.any? { |name| domain == name || domain.ends_with?(".#{name}") }
    end

    private def pick(matches : Array(PlaceEnvironment), stage : String?) : PlaceEnvironment?
      return if matches.empty?
      stage.try { |wanted| matches.find { |environment| environment.stage == wanted } } ||
        matches.find { |environment| environment.stage == "production" } || matches.first
    end

    def self.domain_of(email : String?) : String?
      email.try(&.split('@', 2)[1]?).try(&.strip.downcase.presence)
    end

    PERSONAL_DOMAINS = %w(gmail.com googlemail.com outlook.com hotmail.com live.com yahoo.com icloud.com me.com)
    DOMAIN_SUFFIXES  = %w(com net org edu gov co ac io info biz au uk nz sg us ca de fr nl)

    # a readable company from an email domain: uk.bakermckenzie.com is bakermckenzie
    def self.company_of(email : String?) : String?
      domain = domain_of(email) || return
      return if PERSONAL_DOMAINS.includes?(domain)
      labels = domain.split('.')
      stripped = false
      while labels.size > 1 && DOMAIN_SUFFIXES.includes?(labels.last)
        labels.pop
        stripped = true
      end
      labels.pop if !stripped && labels.size > 1
      labels.pop if labels.size > 1 && labels.last == "onmicrosoft"
      labels.last?
    end
  end
end
