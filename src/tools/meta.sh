#!/usr/bin/env bash
# GTMOps: Meta Marketing API + Lead Ads wrapper
# Usage: Meta.sh <command> [--dry-run] [options]
#
# Global flags:
#   --dry-run     Print the curl command (token redacted to $META_PAGE_ACCESS_TOKEN)
#                 instead of executing. Works on every command.
#
# Commands:
#   list-forms          List Lead Forms on your Page
#   get-form            Get a single form with questions + metadata
#   list-leads          List leads on a form (paginated, with full attribution)
#   get-lead            Get a single lead with field_data
#   create-form         Deploy a new Lead Form from a JSON spec (--spec PATH)
#   archive-form        Set form status=ARCHIVED (cannot be reverted via API)
#   debug-token         Verify Page token is valid + show granted scopes + expiry
#   me                  Quick identity check (returns Page name + id)
#   insights            Get insights at account/campaign/adset/ad level
#   list-campaigns      List campaigns on your ad account
#   list-adsets         List adsets in a campaign
#   list-ads            List ads in an adset
#   subscribe-webhook   Subscribe the app to leadgen webhook on the Page
#   list-subscriptions  Show what the app is subscribed to
#
# GOTCHAS BAKED IN:
#   - Marketing API version: v24.0 (Oct 2025). v25 expected Q1 2026.
#   - If your Business has no claimable Portfolio, use a never-expires PAGE
#     access token tied to a Page Admin role.
#     Stored in .env as META_PAGE_ACCESS_TOKEN.
#   - The "silent-fail trio" — without ALL THREE, lead retrieval silently 400s:
#       (1) Lead Generation TOS accepted by a Page Admin (Page Settings → Leads Access)
#       (2) Lead Access Manager grant on the Page for the token-bearer
#       (3) leads_retrieval scope on the token
#     Make sure all three are in place before you expect leads to return.
#   - DEFAULT FIELDS DROP ATTRIBUTION. /leads with no fields= param returns
#     ad_id, adset_id, campaign_id, platform as null. ALWAYS pass an explicit
#     fields= when you need attribution. Wrapper does this for list-leads.
#   - LEAD COUNT GOTCHA: insights.actions returns the SAME lead conversion
#     under FIVE different action_type buckets:
#       lead, onsite_conversion.lead_grouped,
#       offsite_complete_registration_add_meta_leads,
#       offsite_search_add_meta_leads,
#       offsite_content_view_add_meta_leads
#     They all show the SAME value for the same conversion. Summing them
#     double-counts by 5x. Always filter to action_type == "lead" only.
#     (Seen in production: summing the buckets reported 5x the real lead count.)
#   - Pagination: leadgen endpoints use cursor pagination. .paging.next is a
#     full URL. Wrapper auto-paginates list-leads with --all flag.
#   - Idempotency key for any downstream sync: lead.id (a.k.a. leadgen_id).
#     Meta retries non-2xx webhooks for ~36 hours; CRM writes must be safe
#     under double delivery.
#   - Rate limits: per-app + per-user + per-page. Practical safe gap: 0.5s
#     between calls when paginating.
#   - Webhook verification: META_WEBHOOK_VERIFY_TOKEN is the string Meta echoes
#     back to your endpoint during the subscription handshake. Pick any random
#     string; it just has to match what the receiver expects.
#   - App-secret-proof: Meta recommends adding appsecret_proof=HMAC-SHA256(token, app_secret)
#     to every call for production. Wrapper computes this automatically when
#     META_APP_SECRET is set in env.
#   - TENANT IDS all come from your .env (never hardcode them):
#       META_PAGE_ID               your Page's numeric id
#       META_AD_ACCOUNT_ID         act_<your_ad_account_id>
#       META_APP_ID                your App's id
#       META_LEAD_FORM_ID_PRIMARY  your primary Lead Form id (optional default)
#   - Form schema (for normalize logic): your form's own field names, e.g.
#       full_name, email, phone | phone_number, company_name, position
#     Note: some form versions use "phone", others "phone_number". Normalize either.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Find .env: prefer the repo-root .env (public convention), then PAI paths (fallback).
GTMOPS_DIR="${GTMOPS_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")}"
if [[ -f "$GTMOPS_DIR/.env" ]]; then
  set -a; source "$GTMOPS_DIR/.env" 2>/dev/null || true; set +a
elif [[ -f "$HOME/.config/PAI/.env" ]]; then
  set -a; source "$HOME/.config/PAI/.env" 2>/dev/null || true; set +a
elif [[ -n "${PAI_DIR:-}" && -f "$PAI_DIR/.env" ]]; then
  set -a; source "$PAI_DIR/.env" 2>/dev/null || true; set +a
fi

API_VERSION="${META_API_VERSION:-v24.0}"
API_BASE="https://graph.facebook.com/${API_VERSION}"

# --dry-run: strip from args and set the flag
DRY_RUN=false
ARGS=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=true ;;
    *) ARGS+=("$arg") ;;
  esac
done
set -- "${ARGS[@]}"

require_var() {
  local var="$1"
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: $var is not set in .env" >&2
    exit 2
  fi
}

# Compute appsecret_proof if app secret is available (recommended for prod)
appsecret_proof_value() {
  local token="$1"
  if [[ -n "${META_APP_SECRET:-}" ]]; then
    printf '%s' "$token" | openssl dgst -sha256 -hmac "$META_APP_SECRET" -hex | awk '{print $2}'
  fi
}

# Echo a printable, copy-pasteable curl command with the token redacted
# to a shell variable reference. Used by --dry-run mode.
print_dry_run() {
  local method="$1"; shift
  local url="$1"; shift
  local args=("$@")
  printf 'curl -s'
  [[ "$method" == "GET" ]] && printf 'G' || printf 'X %s' "$method"
  printf ' "%s" \\\n' "$url"
  local i
  for ((i=0; i<${#args[@]}; i+=2)); do
    local flag="${args[i]}"
    local val="${args[i+1]:-}"
    # Redact the actual token value
    if [[ "$val" == access_token=* ]]; then
      val='access_token=${META_PAGE_ACCESS_TOKEN}'
    elif [[ "$val" == appsecret_proof=* ]]; then
      val='appsecret_proof=$(echo -n "$META_PAGE_ACCESS_TOKEN" | openssl dgst -sha256 -hmac "$META_APP_SECRET" -hex | awk "{print \$2}")'
    fi
    printf '  %s "%s"' "$flag" "$val"
    [[ $((i+2)) -lt ${#args[@]} ]] && printf ' \\'
    printf '\n'
  done
}

api_get() {
  local path="$1"
  shift
  local token="${TOKEN:-$META_PAGE_ACCESS_TOKEN}"
  local args=(--data-urlencode "access_token=${token}")
  local proof
  proof="$(appsecret_proof_value "$token")"
  [[ -n "$proof" ]] && args+=(--data-urlencode "appsecret_proof=${proof}")
  while [[ $# -gt 0 ]]; do args+=("$1"); shift; done

  if $DRY_RUN; then
    print_dry_run GET "${API_BASE}${path}" "${args[@]}"
    return 0
  fi
  curl -sG "${API_BASE}${path}" "${args[@]}"
}

api_post() {
  local path="$1"
  shift
  local token="${TOKEN:-$META_PAGE_ACCESS_TOKEN}"
  local args=(--data-urlencode "access_token=${token}")
  while [[ $# -gt 0 ]]; do args+=("$1"); shift; done

  if $DRY_RUN; then
    print_dry_run POST "${API_BASE}${path}" "${args[@]}"
    return 0
  fi
  curl -sX POST "${API_BASE}${path}" "${args[@]}"
}

cmd_me() {
  require_var META_PAGE_ACCESS_TOKEN
  api_get "/me" --data-urlencode "fields=id,name,category,fan_count,verification_status"
}

cmd_debug_token() {
  require_var META_PAGE_ACCESS_TOKEN
  require_var META_APP_ID
  require_var META_APP_SECRET
  if $DRY_RUN; then
    print_dry_run GET "${API_BASE}/debug_token" \
      --data-urlencode "input_token=\${META_PAGE_ACCESS_TOKEN}" \
      --data-urlencode "access_token=\${META_APP_ID}|\${META_APP_SECRET}"
    return 0
  fi
  curl -sG "${API_BASE}/debug_token" \
    --data-urlencode "input_token=${META_PAGE_ACCESS_TOKEN}" \
    --data-urlencode "access_token=${META_APP_ID}|${META_APP_SECRET}"
}

cmd_list_forms() {
  require_var META_PAGE_ACCESS_TOKEN
  require_var META_PAGE_ID
  local fields="id,name,status,leads_count,created_time,locale,page_id,privacy_policy_url"
  api_get "/${META_PAGE_ID}/leadgen_forms" \
    --data-urlencode "fields=${fields}" \
    --data-urlencode "limit=100"
}

cmd_get_form() {
  require_var META_PAGE_ACCESS_TOKEN
  local form_id="${1:-${META_LEAD_FORM_ID_PRIMARY:-}}"
  [[ -z "$form_id" ]] && { echo "Usage: Meta.sh get-form <form_id>" >&2; exit 2; }
  local fields="id,name,status,leads_count,created_time,locale,questions,question_page_custom_headline,thank_you_page,context_card,page_id,privacy_policy_url,follow_up_action_url"
  api_get "/${form_id}" --data-urlencode "fields=${fields}"
}

cmd_list_leads() {
  require_var META_PAGE_ACCESS_TOKEN
  local form_id=""
  local all_pages=false
  local limit="100"
  local since=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --form)   form_id="$2"; shift 2;;
      --all)    all_pages=true; shift;;
      --limit)  limit="$2"; shift 2;;
      --since)  since="$2"; shift 2;;
      *) echo "Unknown arg: $1" >&2; exit 2;;
    esac
  done
  [[ -z "$form_id" ]] && form_id="${META_LEAD_FORM_ID_PRIMARY:-}"
  [[ -z "$form_id" ]] && { echo "Usage: Meta.sh list-leads --form <form_id> [--all] [--limit N] [--since UNIX_TS]" >&2; exit 2; }

  local fields="id,created_time,ad_id,ad_name,adset_id,adset_name,campaign_id,campaign_name,form_id,platform,is_organic,partner_name,field_data"
  local args=(--data-urlencode "fields=${fields}" --data-urlencode "limit=${limit}")
  [[ -n "$since" ]] && args+=(--data-urlencode "filtering=[{\"field\":\"time_created\",\"operator\":\"GREATER_THAN\",\"value\":${since}}]")

  if [[ "$all_pages" == "true" ]]; then
    if $DRY_RUN; then
      echo "# --all paginates; first page would be:"
      print_dry_run GET "${API_BASE}/${form_id}/leads" \
        --data-urlencode "access_token=\${META_PAGE_ACCESS_TOKEN}" \
        "${args[@]}"
      echo "# subsequent pages: GET on .paging.next URL with 0.5s sleep between."
      return 0
    fi
    local url="${API_BASE}/${form_id}/leads"
    local first=true
    echo '{"data":['
    while [[ -n "$url" ]]; do
      local resp
      if $first; then
        resp=$(curl -sG "$url" --data-urlencode "access_token=${META_PAGE_ACCESS_TOKEN}" "${args[@]}")
        first=false
      else
        resp=$(curl -s "$url")
      fi
      echo "$resp" | jq -c '.data[]' | sed 's/$/,/' | sed '$ s/,$//'
      url=$(echo "$resp" | jq -r '.paging.next // empty')
      [[ -n "$url" ]] && sleep 0.5 && echo ','
    done
    echo ']}'
  else
    api_get "/${form_id}/leads" "${args[@]}"
  fi
}

cmd_get_lead() {
  require_var META_PAGE_ACCESS_TOKEN
  local lead_id="${1:-}"
  [[ -z "$lead_id" ]] && { echo "Usage: Meta.sh get-lead <lead_id>" >&2; exit 2; }
  local fields="id,created_time,ad_id,ad_name,adset_id,adset_name,campaign_id,campaign_name,form_id,platform,is_organic,partner_name,field_data"
  api_get "/${lead_id}" --data-urlencode "fields=${fields}"
}

cmd_insights() {
  require_var META_PAGE_ACCESS_TOKEN
  local object_id=""
  local level="ad"  # ad | adset | campaign | account
  local date_preset="last_7d"
  local fields="impressions,reach,clicks,ctr,cpm,frequency,spend,actions,cost_per_action_type,date_start,date_stop,campaign_id,campaign_name,adset_id,adset_name,ad_id,ad_name"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --id)            object_id="$2"; shift 2;;
      --level)         level="$2"; shift 2;;
      --preset)        date_preset="$2"; shift 2;;
      --account)       object_id="${META_AD_ACCOUNT_ID}"; level="account"; shift;;
      *) echo "Unknown arg: $1" >&2; exit 2;;
    esac
  done
  [[ -z "$object_id" ]] && object_id="${META_AD_ACCOUNT_ID:-}"
  [[ -z "$object_id" ]] && { echo "Usage: Meta.sh insights --id <id> --level <ad|adset|campaign|account> [--preset last_7d]" >&2; exit 2; }
  api_get "/${object_id}/insights" \
    --data-urlencode "level=${level}" \
    --data-urlencode "date_preset=${date_preset}" \
    --data-urlencode "fields=${fields}" \
    --data-urlencode "limit=500"
}

cmd_list_campaigns() {
  require_var META_PAGE_ACCESS_TOKEN
  require_var META_AD_ACCOUNT_ID
  local fields="id,name,status,objective,daily_budget,lifetime_budget,start_time,stop_time,buying_type,created_time"
  api_get "/${META_AD_ACCOUNT_ID}/campaigns" \
    --data-urlencode "fields=${fields}" \
    --data-urlencode "limit=200"
}

cmd_list_adsets() {
  require_var META_PAGE_ACCESS_TOKEN
  local campaign_id="${1:-}"
  [[ -z "$campaign_id" ]] && { echo "Usage: Meta.sh list-adsets <campaign_id>" >&2; exit 2; }
  local fields="id,name,status,daily_budget,billing_event,optimization_goal,targeting,destination_type,promoted_object,created_time"
  api_get "/${campaign_id}/adsets" \
    --data-urlencode "fields=${fields}" \
    --data-urlencode "limit=200"
}

cmd_list_ads() {
  require_var META_PAGE_ACCESS_TOKEN
  local adset_id="${1:-}"
  [[ -z "$adset_id" ]] && { echo "Usage: Meta.sh list-ads <adset_id>" >&2; exit 2; }
  local fields="id,name,status,creative,effective_status,created_time"
  api_get "/${adset_id}/ads" \
    --data-urlencode "fields=${fields}" \
    --data-urlencode "limit=200"
}

cmd_create_form() {
  require_var META_PAGE_ACCESS_TOKEN
  require_var META_PAGE_ID
  local spec_path=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --spec) spec_path="$2"; shift 2;;
      *) echo "Unknown arg: $1" >&2; exit 2;;
    esac
  done
  [[ -z "$spec_path" ]] && { echo "Usage: Meta.sh create-form --spec <path-to-json>" >&2; exit 2; }
  [[ ! -f "$spec_path" ]] && { echo "Spec file not found: $spec_path" >&2; exit 2; }

  # Strip _meta key (documentation only) and extract per-field
  local body name locale form_type privacy follow_up questions thank_you
  body=$(jq 'del(._meta)' "$spec_path")
  name=$(echo "$body" | jq -r '.name')
  locale=$(echo "$body" | jq -r '.locale // "en_US"')
  form_type=$(echo "$body" | jq -r '.form_type // "MORE_VOLUME"')
  privacy=$(echo "$body" | jq -c '.privacy_policy')
  follow_up=$(echo "$body" | jq -r '.follow_up_action_url // empty')
  questions=$(echo "$body" | jq -c '.questions')
  thank_you=$(echo "$body" | jq -c '.thank_you_page // empty')

  local args=(
    --data-urlencode "name=${name}"
    --data-urlencode "locale=${locale}"
    --data-urlencode "form_type=${form_type}"
    --data-urlencode "privacy_policy=${privacy}"
    --data-urlencode "questions=${questions}"
  )
  [[ -n "$follow_up" && "$follow_up" != "null" ]] && args+=(--data-urlencode "follow_up_action_url=${follow_up}")
  [[ -n "$thank_you" && "$thank_you" != "null" ]] && args+=(--data-urlencode "thank_you_page=${thank_you}")

  api_post "/${META_PAGE_ID}/leadgen_forms" "${args[@]}"
}

cmd_archive_form() {
  require_var META_PAGE_ACCESS_TOKEN
  local form_id="${1:-}"
  [[ -z "$form_id" ]] && { echo "Usage: Meta.sh archive-form <form_id>" >&2; exit 2; }
  api_post "/${form_id}" --data-urlencode "status=ARCHIVED"
}

cmd_subscribe_webhook() {
  require_var META_PAGE_ACCESS_TOKEN
  require_var META_PAGE_ID
  local fields="${1:-leadgen}"
  api_post "/${META_PAGE_ID}/subscribed_apps" \
    --data-urlencode "subscribed_fields=${fields}"
}

cmd_list_subscriptions() {
  require_var META_PAGE_ACCESS_TOKEN
  require_var META_PAGE_ID
  api_get "/${META_PAGE_ID}/subscribed_apps"
}

cmd_help() {
  sed -n '/^# Usage:/,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d'
}

cmd="${1:-help}"
[[ $# -gt 0 ]] && shift
case "$cmd" in
  me)                  cmd_me "$@";;
  debug-token)         cmd_debug_token "$@";;
  list-forms)          cmd_list_forms "$@";;
  get-form)            cmd_get_form "$@";;
  list-leads)          cmd_list_leads "$@";;
  get-lead)            cmd_get_lead "$@";;
  insights)            cmd_insights "$@";;
  list-campaigns)      cmd_list_campaigns "$@";;
  list-adsets)         cmd_list_adsets "$@";;
  list-ads)            cmd_list_ads "$@";;
  create-form)         cmd_create_form "$@";;
  archive-form)        cmd_archive_form "$@";;
  subscribe-webhook)   cmd_subscribe_webhook "$@";;
  list-subscriptions)  cmd_list_subscriptions "$@";;
  -h|--help|help)      cmd_help;;
  *) echo "Unknown command: $cmd. Try: Meta.sh help" >&2; exit 2;;
esac
