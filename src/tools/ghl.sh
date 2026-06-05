#!/usr/bin/env bash
# GTMOps: GoHighLevel / LeadConnector v2 API wrapper
# Usage: ghl.sh <command> [--dry-run] [options]
#
# Commands:
#   location              Get the location (sub-account) — use as auth sanity check
#   list-contacts         List contacts (paginated)
#   get-contact           Get a single contact by id
#   create-contact        Create a contact
#   upsert-contact        Upsert a contact (dedupe-safe — PREFER this over create)
#   update-contact        Update a contact by id
#   delete-contact        Delete a contact by id
#   search-contacts       Search contacts (POST body filters)
#   add-tags              Add tag(s) to a contact (the idiomatic nurture trigger)
#   remove-tags           Remove tag(s) from a contact
#   get-custom-fields     List the location's custom fields (for upsert field ids)
#   add-to-workflow       Enroll a contact into a UI-built workflow
#   remove-from-workflow  Remove a contact from a workflow
#   list-workflows        List workflows for the location
#   create-opportunity    Create an opportunity (deal)
#   get-opportunity       Get an opportunity by id
#   update-opportunity    Update an opportunity by id
#   search-opportunities  Search opportunities (NOTE: uses location_id snake_case)
#   list-pipelines        List opportunity pipelines + stages
#   send-message          Send a message in a conversation (SMS/Email/etc.)
#   search-conversations  Search conversations
#
# GOTCHAS BAKED IN:
#   1. VERSION HEADER IS MANDATORY. Every v2 call needs `Version: 2021-07-28`.
#      Omit it and you get 401/422 with an unhelpful message. Baked into api_call.
#   2. V2 HOST ONLY. Base is services.leadconnectorhq.com. The legacy v1 host
#      rest.gohighlevel.com/v1 is a DIFFERENT API (location API key, no Version
#      header). Never mix. This wrapper is v2 only.
#   3. locationId IS REQUIRED almost everywhere. It identifies the sub-account.
#      A Private Integration Token is location-scoped, but the API still wants the
#      id in the query/body. We inject GHL_LOCATION_ID automatically where needed.
#   4. AUTH = Private Integration Token (PIT). Header `Authorization: Bearer <token>`.
#      (Docs do NOT document a fixed `pit-` prefix — don't assume one.) Generate it
#      in the sub-account: Settings -> Private Integrations -> create, tick the scopes
#      you need. Conversations needs BOTH families: conversations.readonly/write AND
#      conversations/message.readonly/write (read-thread vs send are separate scopes).
#      Also: contacts.readonly/write, opportunities.readonly/write, workflows.readonly,
#      locations/customFields.* if you set custom fields. Max 5 PITs per level; a
#      location-level PIT is location-scoped. No refresh dance (unlike OAuth). A 401/403
#      with "scope" in the body = the PIT is missing that scope; regenerate with it ticked.
#   5. PARAM CASE DRIFTS BY ENDPOINT. Contacts/workflows/pipelines use `locationId`
#      (camelCase). Opportunities SEARCH uses `location_id` (snake_case). This is a
#      real GHL inconsistency — both are honored below per endpoint.
#   6. WORKFLOW BUILDER IS UI-ONLY. The API can ONLY enroll/remove contacts in
#      workflows that already exist (built in the GHL UI). There is no API to create
#      a workflow. add-to-workflow / remove-from-workflow only.
#   7. PHONE MUST BE E.164. e.g. +14155550123. Bare local numbers get rejected or
#      silently mis-stored.
#   8. CUSTOM FIELDS BY ID, NOT NAME. customFields: [{ "id": "<fieldId>", "value": ... }].
#      Get field ids from the location's custom fields endpoint / UI.
#   9. DUPLICATES. POST /contacts/ on an existing email/phone returns 400 with the
#      existing contact id in meta. Use upsert-contact to avoid this entirely.
#   10. RATE LIMITS (v2): burst ~100 requests / 10s and ~200,000 / day per resource.
#       Watch response headers X-RateLimit-Remaining / X-RateLimit-Max. Back off on 429.
#   11. INTERNATIONAL SMS NOTE: sending SMS via GHL LC Phone can be unworkable for some
#       regions' branded sender ids (premium intl rates, no local sender id). send-message
#       is here for Email and internal use; regional SMS nurture may stay manual via a
#       local gateway.
#   12. COMPANY ID != LOCATION ID. Passing an agency/company id to a location-scoped
#       endpoint (contacts/opportunities/conversations) returns 403 or an empty array,
#       not a clear error. GHL_LOCATION_ID must be the SUB-ACCOUNT location id.
#   13. UPSERT dedup depends on the Location's "Allow Duplicate Contact" setting, so the
#       same upsert-contact call can behave differently across sub-accounts. list-contacts
#       limit maxes at 100; page with startAfter + startAfterId from the response meta.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAI_DIR="${PAI_DIR:-$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")}"
GTMOPS_DIR="${GTMOPS_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")}"
# Prefer the repo-root .env (public convention); PAI paths below remain as fallback.
[[ -f "$GTMOPS_DIR/.env" ]] && { set -a; . "$GTMOPS_DIR/.env" 2>/dev/null || true; set +a; }

# Resolve a key from: already-exported env -> $PAI_DIR/.env -> $HOME/.config/PAI/.env.
# First hit wins.
_env_get() {
  local key="$1" val=""
  if [[ -f "$PAI_DIR/.env" ]]; then
    val="$(grep "^$key=" "$PAI_DIR/.env" 2>/dev/null | head -1 | cut -d'=' -f2- || true)"
  fi
  if [[ -z "$val" && -f "$HOME/.config/PAI/.env" ]]; then
    val="$(grep "^$key=" "$HOME/.config/PAI/.env" 2>/dev/null | head -1 | cut -d'=' -f2- || true)"
  fi
  printf '%s' "$val"
}

GHL_API_TOKEN="${GHL_API_TOKEN:-$(_env_get GHL_API_TOKEN)}"
GHL_LOCATION_ID="${GHL_LOCATION_ID:-$(_env_get GHL_LOCATION_ID)}"

BASE_URL="https://services.leadconnectorhq.com"
API_VERSION="2021-07-28"
DRY_RUN=false

ARGS=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    --help|-h) COMMAND="help" ;;
    *) ARGS+=("$arg") ;;
  esac
done

COMMAND="${COMMAND:-${ARGS[0]:-help}}"
if [[ ${#ARGS[@]} -gt 1 ]]; then
  ARGS=("${ARGS[@]:1}")
else
  ARGS=()
fi

require_token() {
  if [[ -z "${GHL_API_TOKEN:-}" ]]; then
    echo "Error: GHL_API_TOKEN not set in environment, $PAI_DIR/.env, or $HOME/.config/PAI/.env" >&2
    echo "Create a Private Integration Token in the GHL sub-account (Settings -> Private Integrations)." >&2
    exit 1
  fi
}

require_location() {
  if [[ -z "${LOCATION_ID:-}" ]]; then
    echo "Error: location id required. Set GHL_LOCATION_ID in your .env or pass --location-id." >&2
    exit 1
  fi
}

# api_call METHOD ENDPOINT [JSON_BODY]
api_call() {
  local method="$1" endpoint="$2" data="${3:-}"
  require_token
  local url="${BASE_URL}${endpoint}"

  local cmd=(curl -sS -X "$method" "$url"
    -H "Authorization: Bearer ${GHL_API_TOKEN}"
    -H "Version: ${API_VERSION}"
    -H "Accept: application/json")

  if [[ -n "$data" ]]; then
    cmd+=(-H "Content-Type: application/json" -d "$data")
  fi

  if $DRY_RUN; then
    # Print a copy-pasteable, shell-quoted curl with the token masked.
    local out="" a
    for a in "${cmd[@]}"; do
      a="${a//${GHL_API_TOKEN}/<GHL_API_TOKEN>}"
      out+="$(printf '%q ' "$a")"
    done
    echo "$out"
    return 0
  fi

  local response exit_code
  response=$("${cmd[@]}" 2>&1)
  exit_code=$?
  if [[ $exit_code -ne 0 ]]; then
    echo "API call failed: $response" >&2
    return 1
  fi
  echo "$response"
}

parse_kv_args() {
  # NOTE: uses printf -v, NOT eval. eval breaks on JSON values containing double
  # quotes (--json '{"a":"b"}') — the embedded quotes collide with the wrapping
  # quotes and the value silently truncates. printf -v assigns the literal safely.
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --*)
        local key="${1#--}"
        key="${key//-/_}"
        shift
        printf -v "ARG_${key}" '%s' "${1:-}"
        shift
        ;;
      *) shift ;;
    esac
  done
}

# Inject locationId into a JSON body if absent (camelCase form, used by contacts/etc.)
inject_location() {
  local json="$1"
  if [[ -n "${LOCATION_ID:-}" ]]; then
    echo "$json" | jq --arg loc "$LOCATION_ID" '. + {locationId: (.locationId // $loc)}'
  else
    echo "$json"
  fi
}

# Resolve effective location id: --location-id flag (parsed into ARG_location_id) wins, else env default.
resolve_location() {
  LOCATION_ID="${ARG_location_id:-$GHL_LOCATION_ID}"
}

case "$COMMAND" in
  location)
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    api_call GET "/locations/${LOCATION_ID}"
    ;;

  list-contacts)
    # GOTCHA: pagination via limit + startAfterId + startAfter (ms epoch). Loop until fewer than limit returned.
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    limit="${ARG_limit:-20}"
    endpoint="/contacts/?locationId=${LOCATION_ID}&limit=${limit}"
    [[ -n "${ARG_start_after_id:-}" ]] && endpoint="${endpoint}&startAfterId=${ARG_start_after_id}"
    [[ -n "${ARG_start_after:-}" ]] && endpoint="${endpoint}&startAfter=${ARG_start_after}"
    [[ -n "${ARG_query:-}" ]] && endpoint="${endpoint}&query=${ARG_query}"
    api_call GET "$endpoint"
    ;;

  get-contact)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_id:?--id required}"
    api_call GET "/contacts/${id}"
    ;;

  create-contact)
    # GOTCHA: 400 on duplicate email/phone (existing id in meta). Prefer upsert-contact.
    parse_kv_args "${ARGS[@]}"; resolve_location
    json="${ARG_json:?--json required (contact fields). Include phone in E.164.}"
    api_call POST "/contacts/" "$(inject_location "$json")"
    ;;

  upsert-contact)
    # Dedupe-safe create-or-update. locationId injected if missing.
    parse_kv_args "${ARGS[@]}"; resolve_location
    json="${ARG_json:?--json required (contact fields)}"
    api_call POST "/contacts/upsert" "$(inject_location "$json")"
    ;;

  update-contact)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_id:?--id required}"
    json="${ARG_json:?--json required (fields to update)}"
    api_call PUT "/contacts/${id}" "$json"
    ;;

  delete-contact)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_id:?--id required}"
    api_call DELETE "/contacts/${id}"
    ;;

  search-contacts)
    # POST body: {locationId, page, pageLimit, filters:[...], sort:[...]}. locationId injected if missing.
    parse_kv_args "${ARGS[@]}"; resolve_location
    json="${ARG_json:-{\}}"
    api_call POST "/contacts/search" "$(inject_location "$json")"
    ;;

  add-tags)
    # The canonical GHL nurture pattern is tag-added -> workflow trigger. Tags survive
    # workflow rebuilds, so prefer this over direct add-to-workflow for nurture enrollment.
    parse_kv_args "${ARGS[@]}"
    cid="${ARG_contact_id:?--contact-id required}"
    tags="${ARG_tags:?--tags required (comma-separated, e.g. nurture,lead)}"
    body="$(jq -nc --arg t "$tags" '{tags: ($t | split(","))}')"
    api_call POST "/contacts/${cid}/tags" "$body"
    ;;

  remove-tags)
    parse_kv_args "${ARGS[@]}"
    cid="${ARG_contact_id:?--contact-id required}"
    tags="${ARG_tags:?--tags required (comma-separated)}"
    body="$(jq -nc --arg t "$tags" '{tags: ($t | split(","))}')"
    api_call DELETE "/contacts/${cid}/tags" "$body"
    ;;

  get-custom-fields)
    # Custom fields are referenced by ID (not label) in contact upsert bodies — list them here.
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    api_call GET "/locations/${LOCATION_ID}/customFields"
    ;;

  add-to-workflow)
    # GOTCHA: workflow must already exist in the UI. Optional --start-time (ISO) body.
    parse_kv_args "${ARGS[@]}"
    cid="${ARG_contact_id:?--contact-id required}"
    wid="${ARG_workflow_id:?--workflow-id required}"
    body=""
    [[ -n "${ARG_start_time:-}" ]] && body="$(jq -n --arg t "$ARG_start_time" '{eventStartTime:$t}')"
    api_call POST "/contacts/${cid}/workflow/${wid}" "$body"
    ;;

  remove-from-workflow)
    parse_kv_args "${ARGS[@]}"
    cid="${ARG_contact_id:?--contact-id required}"
    wid="${ARG_workflow_id:?--workflow-id required}"
    api_call DELETE "/contacts/${cid}/workflow/${wid}"
    ;;

  list-workflows)
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    api_call GET "/workflows/?locationId=${LOCATION_ID}"
    ;;

  create-opportunity)
    # body: {pipelineId, locationId, name, pipelineStageId, status, contactId, monetaryValue}
    parse_kv_args "${ARGS[@]}"; resolve_location
    json="${ARG_json:?--json required (opportunity fields incl. pipelineId, pipelineStageId)}"
    api_call POST "/opportunities/" "$(inject_location "$json")"
    ;;

  get-opportunity)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_id:?--id required}"
    api_call GET "/opportunities/${id}"
    ;;

  update-opportunity)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_id:?--id required}"
    json="${ARG_json:?--json required (fields to update)}"
    api_call PUT "/opportunities/${id}" "$json"
    ;;

  search-opportunities)
    # GOTCHA: this endpoint uses location_id (snake_case), NOT locationId.
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    endpoint="/opportunities/search?location_id=${LOCATION_ID}"
    [[ -n "${ARG_query:-}" ]] && endpoint="${endpoint}&query=${ARG_query}"
    [[ -n "${ARG_pipeline_id:-}" ]] && endpoint="${endpoint}&pipeline_id=${ARG_pipeline_id}"
    [[ -n "${ARG_limit:-}" ]] && endpoint="${endpoint}&limit=${ARG_limit}"
    api_call GET "$endpoint"
    ;;

  list-pipelines)
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    api_call GET "/opportunities/pipelines?locationId=${LOCATION_ID}"
    ;;

  send-message)
    # body: {type:"SMS"|"Email"|..., contactId, message, ...}. See gotcha 11 re international SMS.
    parse_kv_args "${ARGS[@]}"
    json="${ARG_json:?--json required (e.g. {\"type\":\"Email\",\"contactId\":\"...\",\"message\":\"...\"})}"
    api_call POST "/conversations/messages" "$json"
    ;;

  search-conversations)
    parse_kv_args "${ARGS[@]}"; resolve_location; require_location
    endpoint="/conversations/search?locationId=${LOCATION_ID}"
    [[ -n "${ARG_contact_id:-}" ]] && endpoint="${endpoint}&contactId=${ARG_contact_id}"
    [[ -n "${ARG_limit:-}" ]] && endpoint="${endpoint}&limit=${ARG_limit}"
    api_call GET "$endpoint"
    ;;

  help|*)
    cat <<'USAGE'
GoHighLevel / LeadConnector v2 API wrapper (GTMOps)

Usage: ghl.sh <command> [--dry-run] [options]

Auth:    Private Integration Token in GHL_API_TOKEN (env / $PAI_DIR/.env)
Location: GHL_LOCATION_ID (env / $PAI_DIR/.env) or --location-id on any command

First run sanity check: `ghl.sh list-contacts --limit 1` (needs only contacts.readonly,
the scope you'll definitely enable). `location` needs locations.readonly which may be off.

Contacts:
  location              [--location-id ID]                       (needs locations.readonly)
  list-contacts         [--limit N] [--query Q] [--start-after-id ID] [--start-after MS]
  get-contact           --id CONTACT_ID
  create-contact        --json '{"firstName":"..","email":"..","phone":"+1.."}'
  upsert-contact        --json '{...}'                            (dedupe-safe, PREFER)
  update-contact        --id CONTACT_ID --json '{...}'
  delete-contact        --id CONTACT_ID
  search-contacts       --json '{"pageLimit":20,"filters":[...]}'
  add-tags              --contact-id CID --tags nurture,lead     (idiomatic nurture trigger)
  remove-tags           --contact-id CID --tags nurture
  get-custom-fields     [--location-id ID]                       (field ids for upsert)

Workflows (enroll only — builder is UI-only):
  add-to-workflow       --contact-id CID --workflow-id WID [--start-time ISO]
  remove-from-workflow  --contact-id CID --workflow-id WID
  list-workflows        [--location-id ID]

Opportunities:
  create-opportunity    --json '{"pipelineId":"..","pipelineStageId":"..","name":".."}'
  get-opportunity       --id OPP_ID
  update-opportunity    --id OPP_ID --json '{...}'
  search-opportunities  [--query Q] [--pipeline-id PID] [--limit N]   (uses location_id!)
  list-pipelines        [--location-id ID]

Conversations:
  send-message          --json '{"type":"Email","contactId":"..","message":".."}'
  search-conversations  [--contact-id CID] [--limit N]

Flags:
  --dry-run    Print the curl command (token masked) without executing
  --help       Show this help

REQUIRED PIT SCOPES (tick at token creation):
  contacts.readonly/write, opportunities.readonly/write, workflows.readonly,
  conversations.readonly/write AND conversations/message.readonly/write (both families),
  locations.readonly (for `location`), locations/customFields.readonly (for get-custom-fields).

KEY GOTCHAS:
  - Version: 2021-07-28 header is MANDATORY (baked in). Omit it -> 401/422.
  - v2 host only (services.leadconnectorhq.com). v1 rest.gohighlevel.com is a different API.
  - locationId required almost everywhere (auto-injected from GHL_LOCATION_ID).
  - search-opportunities uses location_id (snake_case); everything else uses locationId.
  - Workflow Builder is UI-only: API can enroll/remove contacts, not create workflows.
  - Nurture trigger: prefer add-tags (tag -> workflow trigger) over direct add-to-workflow.
  - Phone must be E.164 (+1...). Custom fields by id, not name (run get-custom-fields).
  - Duplicate contact on create -> 400; use upsert-contact.
  - Company id != location id -> 403/empty. Rate limit ~100 req/10s, ~200k/day (429 over).
USAGE
    ;;
esac
