# PlaceOS AI Support Agent

[PlaceOS](https://place.technology/) service that investigates incident signals and generates evidence-backed diagnostic reports. The current implementation is report-only and does not execute remediation.

## Environment Variables

### Database

- `PG_DATABASE_URL` = PostgreSQL connection URL. Required for persistence, incident claiming, and module changefeed ingestion.

The following PgORM settings can be used instead of `PG_DATABASE_URL`:

- `PG_HOST` = PostgreSQL hostname (default: `localhost`)
- `PG_PORT` = PostgreSQL port (default: `5432`)
- `PG_DATABASE` = PostgreSQL database name (default: `test`)
- `PG_USER` = PostgreSQL username (default: `postgres`)
- `PG_PASSWORD` = PostgreSQL password (default: empty)
- `PG_QUERY` = query parameters appended to the generated PostgreSQL URL (default: empty)
- `PG_LOCK_TIMEOUT` = database lock timeout in seconds (default: `5`)

### PlaceOS API

- `PLACE_URI` = PlaceOS REST API base URL. Required for PlaceOS diagnostic context.
- `PLACE_API_KEY` = PlaceOS API key with administrator access for cluster process evidence. Preferred authentication method.
- `PLACE_INSECURE` = disable TLS certificate verification when set to `1` or `true` (default: `false`)

User authentication can be used instead of `PLACE_API_KEY`. All of the following are required when using user authentication:

- `PLACE_EMAIL` = PlaceOS user email
- `PLACE_PASSWORD` = PlaceOS user password
- `PLACE_AUTH_CLIENT_ID` = PlaceOS OAuth client ID
- `PLACE_AUTH_SECRET` = PlaceOS OAuth client secret

### OpenAI

- `OPENAI_API_KEY` = OpenAI API key. Enables AI-assisted analysis of module incidents, and the fallback model for tickets.
- `OPENAI_API_BASE` = alternate OpenAI-compatible or Azure OpenAI API base URL
- `OPENAI_MODEL` = model used for incident analysis (default: `gpt-4o-mini`)

### Service Desk Tickets

- `TICKET_WEBHOOK_TOKEN` = shared token a service desk must send as the `X-Ticket-Token` header or the `token` query parameter on `POST /api/ai-support/v1/tickets` and `POST /api/ai-support/v1/tickets/jira`. No check when unset.
- `JIRA_URL`, `JIRA_EMAIL`, `JIRA_API_TOKEN` = the Jira Cloud site and the account the agent reads and writes as. The agent reads each new ticket again (organisation, attachments, comments), searches resolved tickets for precedent, posts an internal note on tickets it investigated and fills in Root cause when a person resolves one and leaves it empty. Unset, the writes are recorded as skipped deliveries and the precedent tools are not offered.
- `GOOGLE_CHAT_WEBHOOK_URL` = incoming webhook of the Google Chat space the agent posts its findings to. Unset, the message is recorded as a skipped delivery.
- `JIRA_ROOT_CAUSE_FIELD` = the Root cause custom field id (default: `customfield_10035`).
- `TICKET_EXCLUDED_ORGANISATIONS` = comma-separated service desk organisations the agent never acts on (default: `McKinsey`).
- `TICKET_EXCLUDED_EMAIL_DOMAINS` = comma-separated reporter email domains the agent never acts on, subdomains included (default: `mckinsey.com`).

### Ticket Investigation

- `ANTHROPIC_API_KEY` = Claude API key. Claude triages and investigates tickets.
- `ANTHROPIC_MODEL` = Claude model (default: `claude-opus-5-5`).
- `ANTHROPIC_WORKSPACE_ID` = sent as `anthropic-workspace-id`, for a key that is not scoped to one workspace.
- `ANTHROPIC_BASE_URL` = alternate Messages API base URL (default: `https://api.anthropic.com`).
- `INVESTIGATION_OPENAI_MODEL` = OpenAI model (Responses API, with `OPENAI_API_KEY`) used when Claude is not configured or fails (default: `gpt-6.2-sol`).
- `INVESTIGATION_OPENAI_BASE` = Responses API base URL for that model (default: `https://api.openai.com/v1`).
- `INVESTIGATION_EFFORT` = reasoning effort for investigations (default: `high`); triage always runs at `low`.
- `INVESTIGATION_MAX_TOOL_CALLS` = tool calls per investigation before the model must submit (default: `40`).
- `INVESTIGATION_TIMEOUT_SECONDS` = time after which no more tools run (default: `600`).
- `INVESTIGATION_CONCURRENCY` = tickets investigated at the same time (default: `2`).
- `GITHUB_TOKEN` = optional; raises GitHub's limit for the source tools from 60 to 5000 requests an hour.

### PlaceOS Instances

The agent investigates a ticket only on the instance the ticket is about. The instance in `PLACE_URI` / `PLACE_API_KEY` is one of them; more come from a file:

- `PLACEOS_ENVIRONMENTS_FILE` = path of a JSON array of instances (see below).
- `PLACE_ORGANISATIONS`, `PLACE_EMAIL_DOMAINS`, `PLACE_ALIASES` = comma-separated service desk organisations, reporter email domains and names people use in tickets (for example `PlaceOS dev`) for the instance in `PLACE_URI`. Its host always matches.

```json
[{"name": "Baker McKenzie production", "uri": "https://bakermckenzie.placeos.run",
  "api_key_env": "PLACE_API_KEY_BAKER", "stage": "production",
  "organisations": ["Baker McKenzie"], "email_domains": ["bakermckenzie.com"],
  "hosts": ["bakermckenzie.placeos.run"], "aliases": ["Baker McKenzie production"]}]
```

`api_key_env` names the environment variable holding that instance's API key, so the file carries no secret; an instance without a key is skipped. A ticket is matched by a host it names, then an alias, then its organisation, then the reporter's email domain; with several instances for one customer, the stage the ticket names (`uat`, `ppe`, ...) wins, production otherwise. A host or alias only counts when the instance can belong to the ticket's customer: when the ticket has an organisation, the instance must list it, and when it has a reporter domain, an instance that lists domains must include it. A ticket that matches nothing is investigated without PlaceOS access, never on another instance.

### Playbooks And Report Templates

- `PLAYBOOKS_PATH` = workflow and procedure catalogue root (default: auto-discovered `playbooks` directory)
- `REPORT_TEMPLATES_PATH` = report template directory (default: auto-discovered `templates/reports` directory)
- `REPORT_TEMPLATE_ID` = report template ID (default: `operator-report`)

### Report Delivery

- `REPORT_WEBHOOK_URL` = outbound webhook URL for generated reports
- `REPORT_EMAIL_TO` = comma-separated email recipients. Enables email delivery when SMTP is configured.

- `REPORT_DELIVERY_TIMEOUT_SECONDS` = webhook connect/read and SMTP DNS/connect/read/write timeout, clamped to 1-120 seconds (default: `10`)
- `REPORT_DELIVERY_MAX_ATTEMPTS` = attempts per channel, clamped to 1-10 (default: `3`). Set to `1` to disable retries.
- `REPORT_DELIVERY_RETRY_BASE_SECONDS` = first retry delay, clamped to 1-3600 seconds (default: `30`). Subsequent delays double: 30s, 60s, etc.

The first attempt on each configured channel stays inline. Connection, DNS, TLS and timeout failures, HTTP 408/425/429 and 5xx responses retry in background fibers. Other HTTP responses, configuration errors and rendering errors do not retry. Every attempt is recorded separately.

Pending retries are lost when the process stops. The escalation record keeps the first attempt's outcome even if a retry later succeeds.

- `REPORT_FALLBACK_WEBHOOK_URL` = separate webhook used when a primary channel gives up
- `REPORT_FALLBACK_EMAIL_TO` = comma-separated fallback recipients, using the same SMTP settings

Every configured fallback channel receives the same rendered report once a primary gives up, including non-retryable transport or configuration failures. Fallback starts once per incident in the background, even if both primaries fail. Fallback attempts use the same timeout and retry policy, and their failures do not trigger further fallback. Records use `fallback_generic_webhook` and `fallback_email` destinations.

Skipped deliveries (including maintenance suppression) and rendering failures do not trigger fallback. Fallback settings alone leave delivery disabled and produce a startup warning. The once-per-incident fallback guard is process-local, as are pending retry fibers.

### SMTP

- `SMTP_SERVER` = SMTP server hostname. Required when `REPORT_EMAIL_TO` is configured.
- `SMTP_PORT` = SMTP server port (default: `25`)
- `SMTP_SECURE` = SMTP transport mode: `NONE`, `STARTTLS`, or `SMTPS` (default: `NONE`)
- `SMTP_USER` = SMTP username. Must be set with `SMTP_PASS`.
- `SMTP_PASS` = SMTP password. Must be set with `SMTP_USER`.
- `SMTP_FROM_EMAIL` = report sender address. Required when `REPORT_EMAIL_TO` is configured.
- `SMTP_FROM_NAME` = report sender name (default: `PlaceOS Support Agent`)
- `SMTP_HELO_DOMAIN` = SMTP `HELO`/`EHLO` domain (default: sender email domain)

### Incident Claiming

- `INCIDENT_CLAIM_LEASE_SECONDS` = incident claim lease in seconds, clamped to 10-300 (default: `30`)
- `INCIDENT_CLAIM_WAIT_MILLISECONDS` = maximum wait for another worker to complete a claimed incident, clamped to 0-30000 (default: `2000`)
- `INCIDENT_CLAIM_POLL_MILLISECONDS` = claim polling interval, clamped to 10-1000 (default: `100`)

### Service

- `SG_ENV` = runtime environment (default: `development`)
- `SG_SERVER_HOST` = HTTP server bind address (default: `127.0.0.1`)
- `SG_SERVER_PORT` = HTTP server port (default: `3015`)
- `SG_PROCESS_COUNT` = HTTP server worker count (default: `1`)
- `LOG_LEVEL` = log severity (default: `info` in production, `debug` otherwise)
- `PLACE_COMMIT` = commit identifier embedded at build time (default: `DEV`)

## Service Desk Tickets

A support ticket is triaged, matched to a PlaceOS instance and investigated, see below. `POST /api/ai-support/v1/tickets` takes a normalised ticket:

```json
{
  "reference": "SD-8601",
  "summary": "Module Error Stopping Azure AD to PlaceOS User Sync",
  "description": "One of the modules was throwing an error and stopping the user sync.",
  "organisation": "Suncorp",
  "priority": "Medium",
  "request_type": "Report a bug",
  "reporter_email": "reporter@example.com",
  "event": "created",
  "resolved": false,
  "comments": [{"author": "Reporter", "body": "Still failing today", "public": true}],
  "attachments": [{"filename": "error.png", "mime_type": "image/png", "id": "10041"}]
}
```

Point the Jira webhook at `/tickets/jira` for issue created events. `POST /api/ai-support/v1/tickets/jira` takes a Jira Cloud webhook body or a Jira issue document and normalises it. Both endpoints answer `202` at once with `{"decision": "accepted"}` and work in the background, because an investigation takes minutes. `GET /api/ai-support/v1/tickets/:reference` returns the incident for a ticket. Query parameters:

- `wait=true` processes the ticket before answering and returns the outcome: the decision (`ignored`, `investigated`, `failed`, `repeat`, `resolved`), the triage, the routing and the investigation.
- `dry_run=true` investigates and returns the chat message and note it would post, without recording an incident or posting anything.
- `as_created=true`, on a dry run, investigates the ticket as it was raised: its comments, the ticket itself and later tickets are hidden, which makes old tickets usable to test the agent.

What happens to a ticket:

1. **Triage.** Anything mailed to the support inbox becomes a ticket, so most are not support. Rules drop the obvious ones (DMARC reports, Confluence digests, automated senders, excluded customers); a short model call sorts the rest into incident, change request, question, feature request, security or not support. Only the first five are investigated. A ticket that is not support is recorded as an ignored incident; nothing is posted.
2. **Routing.** The ticket is matched to a PlaceOS instance (see PlaceOS Instances) or to none.
3. **Investigation.** The model reads the ticket and its screenshots and investigates with read-only tools: the instance's MCP servers (`/api/engine/v2/mcp` and `/api/staff/v1/mcp`) through `call_read_only` and module state and log resources, or, where a server answers 404 because its release predates MCP (PlaceOS 2.2610.1), GET requests on an allowlist of its REST resources (`placeos_get`; proxies, downloads, git remote lookups, driver compiles and credential routes are refused), resolved service desk tickets for precedent, and the public PlaceOS source code. Credentials in tool results (settings, headers, connection strings) are hidden from the model, and from its findings. It submits facts with their sources, the likely cause and its confidence, specific actions, questions for the reporter, related tickets and a suggested reply.
4. **Reporting.** The findings go to the ticket as an internal (agent-only) comment, with every check the agent made, and to the chat space as a short message. A failed investigation posts nothing and leaves the incident escalated. When a person resolves the ticket and leaves Root cause empty, the agent fills it with its assessment. Each write leaves a delivery record on the incident (`jira:<key>:investigation`, `google-chat:<key>`, `jira:<key>:root_cause`).

The incident's correlation key is `ticket:<reference>`. A delivery claims it in Postgres before anything else, so a second delivery of the same ticket, from a retry or another worker, is a repeat and is not investigated or posted again. Text from the ticket and the model is escaped in the chat message so it cannot become a link.

## Development

```bash
shards install
./test
```
