#!/usr/bin/env bash
# GTMOps: OpenRouter API wrapper (LLM routing)
# Usage: openrouter.sh <command> [options]
#
# Commands:
#   chat              Send a chat completion request
#   models            List available models
#   credits           Check remaining credits
#
# GOTCHAS BAKED IN:
#   - OpenAI-compatible API at openrouter.ai/api/v1
#   - Auth is Authorization: Bearer (standard)
#   - Model format: "provider/model-name" (e.g. anthropic/claude-3.5-haiku)
#   - Some models require HTTP-Referer and X-Title headers
#   - Response format matches OpenAI chat completions exactly
#   - Streaming supported but this wrapper returns full response

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PAI_DIR="${PAI_DIR:-$(dirname "$(dirname "$(dirname "$SCRIPT_DIR")")")}"
GTMOPS_DIR="${GTMOPS_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")}"
# Prefer the repo-root .env (public convention); PAI paths below remain as fallback.
[[ -f "$GTMOPS_DIR/.env" ]] && { set -a; . "$GTMOPS_DIR/.env" 2>/dev/null || true; set +a; }

if [[ -f "$PAI_DIR/.env" ]]; then
  OPENROUTER_API_KEY="${OPENROUTER_API_KEY:-$(grep '^OPENROUTER_API_KEY=' "$PAI_DIR/.env" | cut -d'=' -f2-)}"
fi

if [[ -z "${OPENROUTER_API_KEY:-}" ]]; then
  echo "Error: OPENROUTER_API_KEY not set in environment or $PAI_DIR/.env" >&2
  exit 1
fi

BASE_URL="https://openrouter.ai/api/v1"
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
  local url="${BASE_URL}${endpoint}"
  local cmd=(curl -sS -X "$method" "$url" -H "Authorization: Bearer $OPENROUTER_API_KEY" -H "Content-Type: application/json")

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
  chat)
    parse_kv_args "${ARGS[@]}"
    model="${ARG_model:-anthropic/claude-3.5-haiku}"
    max_tokens="${ARG_max_tokens:-500}"
    system="${ARG_system:-}"
    file="${ARG_file:-}"
    temperature="${ARG_temperature:-0.7}"

    # --file overrides --prompt; either is required, not both.
    if [[ -n "$file" ]]; then
      prompt=$(cat "$file")
    else
      prompt="${ARG_prompt:?--prompt or --file required}"
    fi

    # Build messages array
    if [[ -n "$system" ]]; then
      messages=$(jq -n \
        --arg sys "$system" \
        --arg user "$prompt" \
        '[{role: "system", content: $sys}, {role: "user", content: $user}]')
    else
      messages=$(jq -n \
        --arg user "$prompt" \
        '[{role: "user", content: $user}]')
    fi

    json=$(jq -n \
      --arg model "$model" \
      --argjson max "$max_tokens" \
      --argjson temp "$temperature" \
      --argjson msgs "$messages" \
      '{model: $model, max_tokens: $max, temperature: $temp, messages: $msgs}')

    api_call POST "/chat/completions" "$json"
    ;;

  models)
    # List available models (large response, pipe to jq)
    api_call GET "/models" | jq '[.data[:20] | .[] | {id, name: .name, context_length, pricing: {prompt: .pricing.prompt, completion: .pricing.completion}}]'
    ;;

  credits)
    api_call GET "/auth/key"
    ;;

  help|*)
    cat <<'USAGE'
OpenRouter API wrapper (GTMOps)

Usage: openrouter.sh <command> [--dry-run] [options]

Commands:
  chat        --prompt "text" [--model MODEL] [--system "system prompt"] [--max-tokens N] [--temperature T] [--file path]
  models      (list available models, first 20)
  credits     (check remaining credits)

Flags:
  --dry-run    Print curl command without executing
  --help       Show this help

Common models:
  anthropic/claude-3.5-haiku     Fast, cheap, good for classification/extraction
  anthropic/claude-3.5-sonnet    Balanced quality and speed
  openai/gpt-4o-mini             Fast and cheap alternative
  google/gemini-flash-1.5        Very cheap, good for bulk ops

GOTCHAS:
  - Model format is "provider/model-name"
  - OpenAI-compatible response format
  - Default model is claude-3.5-haiku (best cost/quality for GTM tasks)
  - Some providers require HTTP-Referer header (not enforced by default)
  - Check credits before bulk operations: openrouter.sh credits
USAGE
    ;;
esac
