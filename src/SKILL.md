---
name: GTMOps
description: Deterministic API tool layer for the GTM stack. 15 wrapper scripts (Instantly, Slack, Attio, Pylon, Gamma, Bigin, n8n, Serper, Firecrawl, GoHighLevel, HeyReach, Hunter, OpenRouter, Supabase, Meta) + 30+ payload templates with curl commands + a Conference Slack Connect playbook. USE WHEN hitting GTM APIs, creating leads, inviting to Slack, upserting CRM contacts, generating decks, managing GoHighLevel contacts/opportunities/workflows, pulling HeyReach conversations, finding/verifying emails, querying a Supabase lead DB, managing Meta Lead Ads forms/leads/insights, managing n8n workflows, web scraping, or Google search.
---

# GTMOps

Deterministic API operations for the GTM stack. Wrapper scripts that bake in validated patterns, gotchas, and error handling so your AI never builds a curl command from scratch.

## Tools

| Tool | API | Operations |
|------|-----|------------|
| `tools/instantly.sh` | Instantly v2 | create-lead, list-leads, create-campaign, get-stats, supersearch-count, supersearch-enrich |
| `tools/slack-connect.sh` | Slack API | create-channel, invite-shared, rename-channel |
| `tools/attio.sh` | Attio v2 | upsert-person, upsert-company, list-records, update-field |
| `tools/pylon.sh` | Pylon API | link-channel, list-accounts, get-issues |
| `tools/gamma.sh` | Gamma API | generate, status, themes, folders |
| `tools/bigin.sh` | Zoho Bigin | list-deals, create-deal, update-stage, search, contacts |
| `tools/n8n.sh` | n8n (self-hosted + Cloud) | list-workflows, executions, execution-detail, activate, trigger |
| `tools/serper.sh` | Serper.dev | search, maps, reviews, news, images |
| `tools/firecrawl.sh` | Firecrawl | scrape, search, crawl, crawl-status, map |
| `tools/ghl.sh` | GoHighLevel / LeadConnector v2 | contacts CRUD/upsert/search, add/remove-tags, custom-fields, workflow enroll/remove, list-workflows, opportunities CRUD/search, list-pipelines, send-message, search-conversations, calendars + appointments (list-calendars, free-slots, book/get/update/delete-appointment) |
| `tools/heyreach.sh` | HeyReach Public API | check-auth, campaigns list/get/pause/resume, add-leads, list-conversations, get-stats, lists, network |
| `tools/hunter.sh` | Hunter.io | domain-search, email-finder, email-verifier, account |
| `tools/openrouter.sh` | OpenRouter | chat, models, credits |
| `tools/supabase-gtm.sh` | Supabase | lead-upsert, dnc-check, campaign-log |
| `tools/meta.sh` | Meta Marketing API + Lead Ads | me, debug-token, list/get/create/archive-form, list-leads, get-lead, insights, list-campaigns/adsets/ads, subscribe-webhook, list-subscriptions |

## Tool Conventions

Every tool script follows the same contract:
- `--help` prints usage (works without API keys configured)
- `--dry-run` prints the curl without executing (token redacted)
- Reads API keys from `.env` (see `.env.example` for the full key list)
- Returns JSON to stdout
- Exits non-zero on API error with a message to stderr
- All gotchas from production use are baked into the script

## Payload Templates

JSON reference docs per operation: exact shape, `_curl`, `_tool`, `_field_map`, `_gotchas`, example response. You don't need to read them to use the tools.

**Core APIs:** `payloads/instantly/`, `payloads/attio/`, `payloads/slack/`, `payloads/gamma/`, `payloads/bigin/`, `payloads/n8n/`, `payloads/serper/`, `payloads/firecrawl/`

**CRM + nurture (GoHighLevel):** `payloads/ghl/` — contact-upsert, add-tags, opportunity-create, workflow-enroll, send-message, contact-search

**Outreach + enrichment:** `payloads/heyreach/` (conversations, campaign-ops, clay-to-heyreach), `payloads/hunter/email-discovery.json`

**Lead DB + LLM:** `payloads/supabase/` (dnc-flow, lead-query, clay-to-supabase), `payloads/openrouter/chat.json`

**Meta Lead Ads:** `payloads/meta/` — lead-form-create, lead-retrieval

**Cross-API (Clay -> destination):** `payloads/clay/` — clay-to-instantly, clay-to-attio, clay-to-attio-company

## Playbooks

End-to-end, client-agnostic GTM motions that chain the wrappers and payloads. Each lives in `playbooks/<name>/` with a README, full spec, adoption checklist, gotchas, and parameterized templates.

| Playbook | What it does |
|----------|--------------|
| **conference-slack-connect** | Signup webhook to a qualified Slack Connect channel with a pre-seated internal team. For any B2B tech client running a conference, launch, or signup push. |

## Onboarding New APIs

See `OnboardAPI.md`: Discover > Catalog Gotchas > Build Tool > Build Payloads > Register > Validate.

## API Reference

See `ApiReference.md` for consolidated endpoint docs, gotchas, and working examples.

## Examples

**Add a lead to an Instantly campaign**
```
tools/instantly.sh create-lead --email "john@example.com" --first-name "John" --campaign "YOUR_CAMPAIGN_UUID"
```

**Upsert a contact and tag it in GoHighLevel (tag fires the nurture workflow)**
```
tools/ghl.sh upsert-contact --email "contact@example.com" --first-name "Jane"
tools/ghl.sh add-tags --contact CONTACT_ID --tags "nurture"
```

**Pull Meta Lead Ads leads with full attribution**
```
tools/meta.sh list-leads --form FORM_ID --all
```
