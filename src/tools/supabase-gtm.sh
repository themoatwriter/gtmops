#!/usr/bin/env bash
# GTMOps: Supabase GTM operations wrapper
# Usage: supabase-gtm.sh <command> [options]
#
# Commands:
#   lead-upsert       Upsert a lead record
#   dnc-check         Check if email is on DNC list
#   dnc-add           Add email to DNC list
#   campaign-log      Log a campaign send event
#   query             Run a custom query on a table
#
# GOTCHAS BAKED IN:
#   - Uses Supabase REST API (PostgREST), not the JS client
#   - Upsert requires on_conflict column specification
#   - DNC check should happen BEFORE any send operation
#   - Supabase bookends the GTM flow: stores validated records before send,
#     tracks campaign results after send

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAI_DIR="${PAI_DIR:-$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")}"
GTMOPS_DIR="${GTMOPS_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")}"
# Prefer the repo-root .env (public convention); PAI paths below remain as fallback.
[[ -f "$GTMOPS_DIR/.env" ]] && { set -a; . "$GTMOPS_DIR/.env" 2>/dev/null || true; set +a; }

if [[ -f "$PAI_DIR/.env" ]]; then
  SUPABASE_URL="${SUPABASE_URL:-$(grep '^SUPABASE_URL=' "$PAI_DIR/.env" | cut -d'=' -f2-)}"
  SUPABASE_SERVICE_KEY="${SUPABASE_SERVICE_KEY:-$(grep '^SUPABASE_SERVICE_KEY=' "$PAI_DIR/.env" | cut -d'=' -f2-)}"
fi

if [[ -z "${SUPABASE_URL:-}" || -z "${SUPABASE_SERVICE_KEY:-}" ]]; then
  echo "Error: SUPABASE_URL and SUPABASE_SERVICE_KEY must be set in environment or $PAI_DIR/.env" >&2
  exit 1
fi

REST_URL="${SUPABASE_URL}/rest/v1"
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

api_call() {
  local method="$1" endpoint="$2" data="${3:-}"
  shift 2
  shift 2>/dev/null || true
  local extra_headers=("$@")

  local url="${REST_URL}${endpoint}"
  local cmd=(curl -sS -X "$method" "$url"
    -H "apikey: $SUPABASE_SERVICE_KEY"
    -H "Authorization: Bearer $SUPABASE_SERVICE_KEY"
    -H "Content-Type: application/json"
  )

  for h in "${extra_headers[@]}"; do
    cmd+=(-H "$h")
  done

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
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --*)
        local key="${1#--}"
        key="${key//-/_}"
        shift
        eval "ARG_${key}=\"${1:-}\""
        shift
        ;;
      *) shift ;;
    esac
  done
}

case "$COMMAND" in
  lead-upsert)
    # Upsert by email (on_conflict=email)
    parse_kv_args "${ARGS[@]}"
    email="${ARG_email:?--email required}"
    table="${ARG_table:-leads}"

    json="${ARG_json:-}"
    if [[ -z "$json" ]]; then
      json=$(jq -n \
        --arg email "$email" \
        --arg first "${ARG_first_name:-}" \
        --arg last "${ARG_last_name:-}" \
        --arg company "${ARG_company:-}" \
        --arg campaign "${ARG_campaign:-}" \
        --arg signal "${ARG_signal:-}" \
        --arg status "${ARG_status:-validated}" \
        '{email: $email, status: $status} +
         (if $first != "" then {first_name: $first} else {} end) +
         (if $last != "" then {last_name: $last} else {} end) +
         (if $company != "" then {company: $company} else {} end) +
         (if $campaign != "" then {campaign: $campaign} else {} end) +
         (if $signal != "" then {signal_thesis: $signal} else {} end)')
    fi

    api_call POST "/$table?on_conflict=email" "$json" "" \
      "Prefer: resolution=merge-duplicates"
    ;;

  dnc-check)
    parse_kv_args "${ARGS[@]}"
    email="${ARG_email:?--email required}"
    table="${ARG_table:-leads}"

    api_call GET "/$table?email=eq.${email}&dnc=eq.true&select=email,dnc,dnc_reason"
    ;;

  dnc-add)
    parse_kv_args "${ARGS[@]}"
    email="${ARG_email:?--email required}"
    reason="${ARG_reason:?--reason required}"
    table="${ARG_table:-leads}"

    json=$(jq -n \
      --arg email "$email" \
      --arg reason "$reason" \
      '{email: $email, dnc: true, dnc_reason: $reason}')

    api_call POST "/$table?on_conflict=email" "$json" "" \
      "Prefer: resolution=merge-duplicates"
    ;;

  campaign-log)
    parse_kv_args "${ARGS[@]}"
    email="${ARG_email:?--email required}"
    campaign="${ARG_campaign:?--campaign required}"
    table="${ARG_table:-campaign_sends}"

    json=$(jq -n \
      --arg email "$email" \
      --arg campaign "$campaign" \
      --arg sent_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{email: $email, campaign: $campaign, sent_at: $sent_at}')

    api_call POST "/$table" "$json"
    ;;

  query)
    parse_kv_args "${ARGS[@]}"
    table="${ARG_table:?--table required}"
    select="${ARG_select:-*}"
    filter="${ARG_filter:-}"

    endpoint="/$table?select=$select"
    [[ -n "$filter" ]] && endpoint="$endpoint&$filter"

    api_call GET "$endpoint"
    ;;

  help|*)
    cat <<'USAGE'
Supabase GTM wrapper (GTMOps)

Usage: supabase-gtm.sh <command> [--dry-run] [options]

Commands:
  lead-upsert     --email EMAIL [--first-name] [--last-name] [--company] [--campaign] [--signal] [--status] [--table TABLE] [--json RAW_JSON]
  dnc-check       --email EMAIL [--table TABLE]
  dnc-add         --email EMAIL --reason REASON [--table TABLE]
  campaign-log    --email EMAIL --campaign CAMPAIGN [--table TABLE]
  query           --table TABLE [--select COLS] [--filter "col=eq.value"]

Flags:
  --dry-run    Print curl command without executing
  --help       Show this help

GOTCHAS:
  - Uses PostgREST (REST API), not JS client
  - Upsert uses on_conflict=email with merge-duplicates
  - DNC check should happen BEFORE any send operation
  - Default table is "leads" for lead ops, "campaign_sends" for campaign-log
USAGE
    ;;
esac
