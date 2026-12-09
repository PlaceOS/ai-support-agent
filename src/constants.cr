require "action-controller/logger"

module AISupportAgent
  APP_NAME = "ai-support-agent"
  {% begin %}
    VERSION = {{ `shards version "#{__DIR__}"`.chomp.stringify.downcase }}
  {% end %}

  Log         = ::Log.for(self)
  LOG_BACKEND = ActionController.default_backend

  ENVIRONMENT = ENV["SG_ENV"]?.presence || "development"

  BUILD_TIME   = {{ system("date -u").stringify.chomp }}
  BUILD_COMMIT = {{ env("PLACE_COMMIT") || "DEV" }}

  DEFAULT_PORT          = (ENV["SG_SERVER_PORT"]? || 3015).to_i
  DEFAULT_HOST          = ENV["SG_SERVER_HOST"]? || "127.0.0.1"
  DEFAULT_PROCESS_COUNT = (ENV["SG_PROCESS_COUNT"]? || 1).to_i

  OPENAI_API_KEY  = ENV["OPENAI_API_KEY"]?.presence
  OPENAI_API_BASE = ENV["OPENAI_API_BASE"]?.presence
  OPENAI_MODEL    = ENV["OPENAI_MODEL"]?.presence || "gpt-4o-mini"

  TICKET_WEBHOOK_TOKEN = ENV["TICKET_WEBHOOK_TOKEN"]?.presence

  ANTHROPIC_API_KEY      = ENV["ANTHROPIC_API_KEY"]?.presence
  ANTHROPIC_BASE_URL     = ENV["ANTHROPIC_BASE_URL"]?.presence || "https://api.anthropic.com"
  ANTHROPIC_MODEL        = ENV["ANTHROPIC_MODEL"]?.presence || "claude-opus-5-5"
  ANTHROPIC_WORKSPACE_ID = ENV["ANTHROPIC_WORKSPACE_ID"]?.presence

  # the OpenAI model that investigates a ticket when Claude is not configured or fails
  INVESTIGATION_OPENAI_MODEL = ENV["INVESTIGATION_OPENAI_MODEL"]?.presence || "gpt-6.2-sol"
  INVESTIGATION_OPENAI_BASE  = ENV["INVESTIGATION_OPENAI_BASE"]?.presence || "https://api.openai.com/v1"
  INVESTIGATION_EFFORT       = ENV["INVESTIGATION_EFFORT"]?.presence || "high"
  INVESTIGATION_MAX_TOOLS    = (ENV["INVESTIGATION_MAX_TOOL_CALLS"]? || 40).to_i.clamp(1, 200)
  INVESTIGATION_TIMEOUT      = (ENV["INVESTIGATION_TIMEOUT_SECONDS"]? || 600).to_i.clamp(30, 3600)
  INVESTIGATION_CONCURRENCY  = (ENV["INVESTIGATION_CONCURRENCY"]? || 2).to_i.clamp(1, 16)

  # JSON file listing the PlaceOS instances the agent can investigate, see README
  PLACEOS_ENVIRONMENTS_FILE = ENV["PLACEOS_ENVIRONMENTS_FILE"]?.presence
  # organisations, email domains and names people use for the instance in PLACE_URI, comma separated
  PLACE_ORGANISATIONS = ENV["PLACE_ORGANISATIONS"]?.to_s.split(',').compact_map(&.strip.presence)
  PLACE_EMAIL_DOMAINS = ENV["PLACE_EMAIL_DOMAINS"]?.to_s.split(',').compact_map(&.strip.downcase.presence)
  PLACE_ALIASES       = ENV["PLACE_ALIASES"]?.to_s.split(',').compact_map(&.strip.presence)

  # service desk organisations and reporter email domains whose tickets the agent never acts on
  TICKET_EXCLUDED_ORGANISATIONS = (ENV["TICKET_EXCLUDED_ORGANISATIONS"]? || "McKinsey").split(',').compact_map(&.strip.downcase.presence)
  TICKET_EXCLUDED_EMAIL_DOMAINS = (ENV["TICKET_EXCLUDED_EMAIL_DOMAINS"]? || "mckinsey.com").split(',').compact_map(&.strip.downcase.presence)

  # optional, raises GitHub's limit for the source tools from 60 to 5000 requests an hour
  GITHUB_TOKEN = ENV["GITHUB_TOKEN"]?.presence

  JIRA_URL              = ENV["JIRA_URL"]?.presence
  JIRA_EMAIL            = ENV["JIRA_EMAIL"]?.presence
  JIRA_API_TOKEN        = ENV["JIRA_API_TOKEN"]?.presence
  JIRA_ROOT_CAUSE_FIELD = ENV["JIRA_ROOT_CAUSE_FIELD"]?.presence || "customfield_10035"

  GOOGLE_CHAT_WEBHOOK_URL = ENV["GOOGLE_CHAT_WEBHOOK_URL"]?.presence

  REPORT_WEBHOOK_URL    = ENV["REPORT_WEBHOOK_URL"]?.presence
  REPORT_EMAIL_TO       = ENV["REPORT_EMAIL_TO"]?.to_s.split(',').compact_map(&.strip.presence)
  REPORT_TEMPLATE_ID    = ENV["REPORT_TEMPLATE_ID"]?.presence || "operator-report"
  REPORT_TEMPLATES_PATH = ENV["REPORT_TEMPLATES_PATH"]?.presence

  REPORT_FALLBACK_WEBHOOK_URL = ENV["REPORT_FALLBACK_WEBHOOK_URL"]?.presence
  REPORT_FALLBACK_EMAIL_TO    = ENV["REPORT_FALLBACK_EMAIL_TO"]?.to_s.split(',').compact_map(&.strip.presence)

  REPORT_DELIVERY_TIMEOUT_SECONDS    = (ENV["REPORT_DELIVERY_TIMEOUT_SECONDS"]? || 10).to_i.clamp(1, 120)
  REPORT_DELIVERY_MAX_ATTEMPTS       = (ENV["REPORT_DELIVERY_MAX_ATTEMPTS"]? || 3).to_i.clamp(1, 10)
  REPORT_DELIVERY_RETRY_BASE_SECONDS = (ENV["REPORT_DELIVERY_RETRY_BASE_SECONDS"]? || 30).to_i.clamp(1, 3600)

  SMTP_SERVER      = ENV["SMTP_SERVER"]?.presence
  SMTP_PORT        = (ENV["SMTP_PORT"]? || 25).to_i
  SMTP_USER        = ENV["SMTP_USER"]?.presence
  SMTP_PASS        = ENV["SMTP_PASS"]?.presence
  SMTP_SECURE      = ENV["SMTP_SECURE"]?.presence || "NONE"
  SMTP_FROM_EMAIL  = ENV["SMTP_FROM_EMAIL"]?.presence
  SMTP_FROM_NAME   = ENV["SMTP_FROM_NAME"]?.presence || "PlaceOS Support Agent"
  SMTP_HELO_DOMAIN = ENV["SMTP_HELO_DOMAIN"]?.presence

  INCIDENT_CLAIM_LEASE_SECONDS     = (ENV["INCIDENT_CLAIM_LEASE_SECONDS"]? || 30).to_i.clamp(10, 300)
  INCIDENT_CLAIM_WAIT_MILLISECONDS = (ENV["INCIDENT_CLAIM_WAIT_MILLISECONDS"]? || 2_000).to_i.clamp(0, 30_000)
  INCIDENT_CLAIM_POLL_MILLISECONDS = (ENV["INCIDENT_CLAIM_POLL_MILLISECONDS"]? || 100).to_i.clamp(10, 1_000)
  INCIDENT_CLAIM_RENEWAL_SECONDS   = {INCIDENT_CLAIM_LEASE_SECONDS // 3, 1}.max

  class_getter? production : Bool = ENVIRONMENT.downcase == "production"

  def self.boolean_environment(key : String) : Bool
    !!ENV[key]?.presence.try(&.downcase.in?("1", "true"))
  end
end
