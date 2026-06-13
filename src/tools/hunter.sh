#!/usr/bin/env bash
# GTMOps: Hunter.io API wrapper
# Usage: hunter.sh <command> [options]
#
# Commands:
#   domain-search     Find emails for a domain
#   email-finder      Find specific person's email
#   email-verifier    Verify if an email is deliverable
#   account           Check account/credits status
#
# GOTCHAS BAKED IN:
#   - API key goes as query param (?api_key=), not header
#   - domain-search returns role emails (info@, admin@) by default, filter them
#   - email-finder needs first_name + last_name + domain
#   - Verifier returns status: valid, invalid, accept_all, webmail, disposable, unknown
#   - accept_all means the server accepts anything, can't confirm the mailbox exists

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAI_DIR="${PAI_DIR:-$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")}"
GTMOPS_DIR="${GTMOPS_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")}"
# Prefer the repo-root .env (public convention); PAI paths below remain as fallback.
[[ -f "$GTMOPS_DIR/.env" ]] && { set -a; . "$GTMOPS_DIR/.env" 2>/dev/null || true; set +a; }

if [[ -f "$PAI_DIR/.env" ]]; then
  HUNTER_API_KEY="${HUNTER_API_KEY:-$(grep '^HUNTER_API_KEY=' "$PAI_DIR/.env" | cut -d'=' -f2-)}"
fi

if [[ -z "${HUNTER_API_KEY:-}" ]]; then
  echo "Error: HUNTER_API_KEY not set in environment or $PAI_DIR/.env" >&2
  exit 1
fi

BASE_URL="https://api.hunter.io/v2"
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
  local endpoint="$1"
  local url="${BASE_URL}${endpoint}"

  # Add API key as query param
  if [[ "$url" == *"?"* ]]; then
    url="${url}&api_key=${HUNTER_API_KEY}"
  else
    url="${url}?api_key=${HUNTER_API_KEY}"
  fi

  if $DRY_RUN; then
    echo "curl -sS '$url'"
    return 0
  fi

  local response
  response=$(curl -sS "$url" 2>&1)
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
  domain-search)
    parse_kv_args "${ARGS[@]}"
    domain="${ARG_domain:?--domain required}"
    limit="${ARG_limit:-10}"
    type="${ARG_type:-}" # personal or generic

    endpoint="/domain-search?domain=$domain&limit=$limit"
    [[ -n "$type" ]] && endpoint="$endpoint&type=$type"

    api_call "$endpoint"
    ;;

  email-finder)
    parse_kv_args "${ARGS[@]}"
    domain="${ARG_domain:?--domain required}"
    first="${ARG_first_name:?--first-name required}"
    last="${ARG_last_name:?--last-name required}"

    api_call "/email-finder?domain=$domain&first_name=$first&last_name=$last"
    ;;

  email-verifier)
    parse_kv_args "${ARGS[@]}"
    email="${ARG_email:?--email required}"

    api_call "/email-verifier?email=$email"
    ;;

  account)
    api_call "/account"
    ;;

  help|*)
    cat <<'USAGE'
Hunter.io API wrapper (GTMOps)

Usage: hunter.sh <command> [--dry-run] [options]

Commands:
  domain-search     --domain DOMAIN [--limit N] [--type personal|generic]
  email-finder      --domain DOMAIN --first-name FIRST --last-name LAST
  email-verifier    --email EMAIL
  account           (check credits and plan)

Flags:
  --dry-run    Print curl command without executing
  --help       Show this help

GOTCHAS:
  - API key is a query param, not a header
  - domain-search returns role emails by default, use --type personal to filter
  - email-finder needs all 3: domain, first_name, last_name
  - Verifier statuses: valid, invalid, accept_all, webmail, disposable, unknown
  - accept_all = server accepts anything, not a real verification
USAGE
    ;;
esac
