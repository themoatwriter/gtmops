#!/usr/bin/env bash
# GTMOps: HeyReach Public API wrapper
# Usage: heyreach.sh <command> [options]
#
# Commands:
#   check-auth            Verify API key is valid (GET /auth/CheckApiKey)
#   list-campaigns        List all campaigns (POST /campaign/GetAll)
#   get-campaign          Get campaign by id (GET /campaign/GetById)
#   pause-campaign        Pause campaign (POST /campaign/Pause)
#   resume-campaign       Resume campaign (POST /campaign/Resume)
#   add-leads             Add leads to an ACTIVE campaign (POST /campaign/AddLeadsToListV2)
#   get-lead              Lookup a lead by LinkedIn profile URL (POST /lead/GetLead)
#   list-conversations    Pull inbox conversations (POST /inbox/GetConversationsV2)  <-- PRIMARY USE CASE
#   get-stats             Pull overall stats (POST /stats/GetOverallStats)
#   list-lists            List lead lists (POST /list/GetAll)
#   create-list           Create an empty lead list (POST /list/CreateEmptyList)
#   list-network          Pull my LinkedIn network for a sender (POST /MyNetwork/GetMyNetworkForSender)
#
# UI-ONLY OPS (DO NOT ATTEMPT VIA API - endpoints return 404):
#   - Creating campaigns (/campaign/Create does NOT exist, use UI)
#   - Sending direct messages (/message/Send does NOT exist, use UI or campaign automation)
#   - Listing message templates (/templates/GetAll does NOT exist)
#   - Social actions (/social/Action does NOT exist)
#   - Per-campaign analytics (/analytics/campaign/{id} does NOT exist, use get-stats)
#   - Updating lead status (/lead/UpdateStatus does NOT exist)
#   - Listing LinkedIn accounts (/linkedinaccount/GetAll does NOT exist)
#
# GOTCHAS BAKED IN:
#   - Auth header is `X-API-KEY`, NOT `Authorization: Bearer`. Lowercase variants also work but ship the canonical.
#   - Base URL: https://api.heyreach.io/api/public
#   - Mixed request pattern: POST /campaign/Pause uses QUERY param `campaignId`, NOT a JSON body.
#     Same for /campaign/Resume and /campaign/GetById (which is GET).
#   - add-leads path string is `/campaign/AddLeadsToListV2` — some docs label it
#     "AddLeadsToCampaignV2" but the actual URL segment is "AddLeadsToListV2". Use the path.
#   - add-leads REQUIRES the campaign to be in ACTIVE state. Adding to a paused/draft campaign 404s or silently fails.
#   - get-lead uses `profileUrl` (LinkedIn URL) as the primary key, NOT an internal id.
#   - list-conversations body shape is docs-unverified. Safe default body is `{}`; pagination
#     fields (offset/limit/filters) are inferred and may need tuning once you have a key.
#   - stats response shape is docs-unverified. POST body should include date range filters but
#     exact keys (from/to vs startDate/endDate) are unknown until verified.
#   - Response pagination: GetAll-style endpoints return `{items: [...], totalCount: N}`.
#   - Known API gaps force a hybrid workflow: wrapper + HeyReach UI for sends + campaign create.
#   - Pricing/rate limits not documented publicly. Expect throttling on bulk add-leads.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAI_DIR="${PAI_DIR:-$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")}"
GTMOPS_DIR="${GTMOPS_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")}"
# Prefer the repo-root .env (public convention); PAI paths below remain as fallback.
[[ -f "$GTMOPS_DIR/.env" ]] && { set -a; . "$GTMOPS_DIR/.env" 2>/dev/null || true; set +a; }

# Load API key (tolerate missing key for --dry-run flows)
if [[ -f "$PAI_DIR/.env" ]] && [[ -z "${HEYREACH_API_KEY:-}" ]]; then
  HEYREACH_API_KEY="$(grep '^HEYREACH_API_KEY=' "$PAI_DIR/.env" | cut -d'=' -f2- || true)"
fi

BASE_URL="https://api.heyreach.io/api/public"
DRY_RUN=false

# Parse global flags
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

# Check key for non-dry, non-help commands
if [[ "$COMMAND" != "help" ]] && ! $DRY_RUN; then
  if [[ -z "${HEYREACH_API_KEY:-}" ]]; then
    echo "Error: HEYREACH_API_KEY not set in environment or $PAI_DIR/.env" >&2
    echo "Hint: use --dry-run to preview the curl without a key." >&2
    exit 1
  fi
fi

api_call() {
  local method="$1" endpoint="$2" data="${3:-}"
  local url="${BASE_URL}${endpoint}"
  local cmd=(curl -sS -X "$method" "$url" -H "X-API-KEY: ${HEYREACH_API_KEY:-REDACTED}" -H "Content-Type: application/json" -H "Accept: application/json")

  if [[ -n "$data" ]]; then
    cmd+=(-d "$data")
  fi

  if $DRY_RUN; then
    echo "${cmd[@]}"
    return 0
  fi

  local response
  response=$("${cmd[@]}" 2>&1)
  local exit_code=$?

  if [[ $exit_code -ne 0 ]]; then
    echo "API call failed: $response" >&2
    return 1
  fi

  echo "$response"
}

parse_kv_args() {
  # printf -v safe kv parser. No eval.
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

load_json_arg() {
  # Prefer --json-file (safe); fall back to --json (unsafe for bodies with quotes/braces).
  if [[ -n "${ARG_json_file:-}" ]]; then
    if [[ ! -f "$ARG_json_file" ]]; then
      echo "Error: --json-file $ARG_json_file not found" >&2
      exit 1
    fi
    cat "$ARG_json_file"
  elif [[ -n "${ARG_json:-}" ]]; then
    printf '%s' "$ARG_json"
  else
    printf '%s' "{}"
  fi
}

case "$COMMAND" in
  check-auth)
    # GET /auth/CheckApiKey
    # 200 = key valid. Used as the Phase 1 step 4 smoke test.
    api_call GET "/auth/CheckApiKey"
    ;;

  list-campaigns)
    # POST /campaign/GetAll with empty body. Returns {items, totalCount}.
    parse_kv_args "${ARGS[@]}"
    json=$(load_json_arg)
    api_call POST "/campaign/GetAll" "$json"
    ;;

  get-campaign)
    # GET /campaign/GetById?campaignId=UUID
    parse_kv_args "${ARGS[@]}"
    id="${ARG_campaign_id:?--campaign-id required}"
    api_call GET "/campaign/GetById?campaignId=${id}"
    ;;

  pause-campaign)
    # POST /campaign/Pause?campaignId=UUID (empty body, querystring id)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_campaign_id:?--campaign-id required}"
    api_call POST "/campaign/Pause?campaignId=${id}"
    ;;

  resume-campaign)
    # POST /campaign/Resume?campaignId=UUID (empty body, querystring id)
    parse_kv_args "${ARGS[@]}"
    id="${ARG_campaign_id:?--campaign-id required}"
    api_call POST "/campaign/Resume?campaignId=${id}"
    ;;

  add-leads)
    # POST /campaign/AddLeadsToListV2 with {campaignId, leads: [...]}.
    # GOTCHA: campaign MUST be ACTIVE (not paused, not draft). Resume first if needed.
    # GOTCHA: path is AddLeadsToListV2 even though doc labels it AddLeadsToCampaignV2.
    parse_kv_args "${ARGS[@]}"
    id="${ARG_campaign_id:?--campaign-id required}"
    if [[ -n "${ARG_json_file:-}" ]]; then
      leads=$(cat "$ARG_json_file")
    elif [[ -n "${ARG_json:-}" ]]; then
      leads="$ARG_json"
    else
      echo "Error: --json-file or --json required (leads array)" >&2
      exit 1
    fi
    json=$(jq -n --arg id "$id" --argjson leads "$leads" '{campaignId: $id, leads: $leads}')
    api_call POST "/campaign/AddLeadsToListV2" "$json"
    ;;

  get-lead)
    # POST /lead/GetLead with {profileUrl}. PK is LinkedIn URL.
    parse_kv_args "${ARGS[@]}"
    url="${ARG_profile_url:?--profile-url required (LinkedIn profile URL)}"
    json=$(jq -n --arg u "$url" '{profileUrl: $u}')
    api_call POST "/lead/GetLead" "$json"
    ;;

  list-conversations)
    # POST /inbox/GetConversationsV2 — THE endpoint for the inbox search pain point.
    # Body shape docs-unverified. Defaults to {} (fetch all). Override with --json-file.
    # Expected response: {items: [{id, subject, messages: [{sender, body, timestamp}], ...}]}
    # USE: pipe to jq / ripgrep for search, dump to disk for offline context retrieval.
    parse_kv_args "${ARGS[@]}"
    json=$(load_json_arg)
    api_call POST "/inbox/GetConversationsV2" "$json"
    ;;

  get-stats)
    # POST /stats/GetOverallStats. Date range fields are docs-unverified.
    # Likely keys: {startDate, endDate} or {from, to}. Test with empty body first.
    parse_kv_args "${ARGS[@]}"
    json=$(load_json_arg)
    api_call POST "/stats/GetOverallStats" "$json"
    ;;

  list-lists)
    # POST /list/GetAll — the LEAD-LIST containers, not campaigns.
    parse_kv_args "${ARGS[@]}"
    json=$(load_json_arg)
    api_call POST "/list/GetAll" "$json"
    ;;

  create-list)
    # POST /list/CreateEmptyList with {name}.
    parse_kv_args "${ARGS[@]}"
    name="${ARG_name:?--name required}"
    json=$(jq -n --arg n "$name" '{name: $n}')
    api_call POST "/list/CreateEmptyList" "$json"
    ;;

  list-network)
    # POST /MyNetwork/GetMyNetworkForSender — requires a sender (LinkedIn account) id.
    parse_kv_args "${ARGS[@]}"
    sender="${ARG_sender_id:?--sender-id required (LinkedIn account id)}"
    json=$(jq -n --arg s "$sender" '{senderId: $s}')
    api_call POST "/MyNetwork/GetMyNetworkForSender" "$json"
    ;;

  help|*)
    cat <<'USAGE'
HeyReach Public API wrapper (GTMOps)

Usage: heyreach.sh <command> [--dry-run] [options]

Commands:
  check-auth                                  Verify API key
  list-campaigns        [--json-file FILE]    POST /campaign/GetAll
  get-campaign          --campaign-id UUID
  pause-campaign        --campaign-id UUID
  resume-campaign       --campaign-id UUID
  add-leads             --campaign-id UUID --json-file leads.json   (campaign MUST be active)
  get-lead              --profile-url "https://linkedin.com/in/..."
  list-conversations    [--json-file FILE]    POST /inbox/GetConversationsV2  [PRIMARY USE]
  get-stats             [--json-file FILE]    POST /stats/GetOverallStats
  list-lists            [--json-file FILE]    POST /list/GetAll
  create-list           --name "List name"
  list-network          --sender-id ID

Flags:
  --dry-run    Print curl command without executing (no key required)
  --help       Show this help

GOTCHAS:
  - Auth header: X-API-KEY (not Authorization: Bearer)
  - Base URL: https://api.heyreach.io/api/public
  - pause/resume/get-campaign use QUERYSTRING campaignId, not JSON body
  - add-leads requires ACTIVE campaign; path is AddLeadsToListV2
  - get-lead PK is profileUrl (LinkedIn URL)
  - list-conversations body shape is docs-unverified until live test
  - get-stats date-range field names are docs-unverified

UI-ONLY OPS (API returns 404):
  - Campaign creation, message sending, template management, social actions,
    per-campaign analytics, lead status updates, LinkedIn account listing
USAGE
    ;;
esac
