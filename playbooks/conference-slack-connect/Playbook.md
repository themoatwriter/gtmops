# Conference Slack Connect Pipeline — Technical Playbook

**Version:** v1
**Extracted from:** A first production run at a B2B tech conference
**Scope:** Client-agnostic. Any B2B tech client with a self-serve signup flow and a CS motion that warrants white-glove onboarding.

This is the long-form spec. If you are standing up a new client, read this end to end once, then use `AdoptionChecklist.md` as your working document.

---

## Table of contents

1. [Goal and operating model](#1-goal-and-operating-model)
2. [Architecture](#2-architecture)
3. [Modes: Pylon-primary vs Attio-only](#3-modes-pylon-primary-vs-attio-only)
4. [Clay: enrichment, qualification, dedupe](#4-clay-enrichment-qualification-dedupe)
5. [n8n: orchestration](#5-n8n-orchestration)
6. [Slack setup and scopes](#6-slack-setup-and-scopes)
7. [Pylon and Attio setup](#7-pylon-and-attio-setup)
8. [Qualification rubric as config](#8-qualification-rubric-as-config)
9. [Internal team pre-seating](#9-internal-team-pre-seating)
10. [Error handling and alerts](#10-error-handling-and-alerts)
11. [Zapier companion: Pylon -> Attio channel ID sync](#11-zapier-companion-pylon---attio-channel-id-sync)
12. [Deployment ISC (verify your running pipeline)](#12-deployment-isc-verify-your-running-pipeline)
13. [Post-launch operations](#13-post-launch-operations)

---

## 1. Goal and operating model

### 1.1 Goal

When a qualified user signs up for the client's product, automatically:

1. Enrich, qualify, and dedupe the signup (Clay).
2. Create a private Slack channel named using a client-configurable slug convention.
3. Pre-seat the channel with the CS lead (always) and 2 rotating internal team members so the channel is warm.
4. Send a Slack Connect invite to the user's work email (Slack sends its own invite email).
5. Link the channel to the CS tool (Pylon) for tracking, if present.
6. Upsert the Company and Person into Attio with a `slack_qualified` flag and `slack_invite_sent_at` timestamp.

### 1.2 Out of scope

- **Welcome email to every signup.** That is a parallel flow the client already owns (typically WorkOS -> transactional email provider). This playbook only handles the subset of signups that pass qualification.
- **Invite acceptance detection.** Slack `conversations.info` can surface `is_pending_ext_shared=true` on a daily cron — spec'd as a post-launch extension, not in the core pipeline.
- **Reply triage.** Replies are human-in-the-loop. The internal team pre-seated in the channel owns replies.

### 1.3 Non-negotiables (the lines you do not cross)

- **Personal email + no discoverable work domain = hard OUT.** Slack Connect requires a work email. Personal email signups become a `CHASE` task for an owner lookup, not an auto-invite.
- **Existing customers get zero duplicate channels.** Pylon (or Attio in Mode B) is the source of truth for "already has a Slack Connect channel."
- **One qualified signup = one channel per company.** First qualifier triggers the channel. Later signups from the same company are added to the existing channel via `conversations.inviteShared`.

---

## 2. Architecture

```
                                +----------------------+
                                |  Signup provider     |
                                |  (WorkOS / Clerk /   |
                                |  Auth0 / custom)     |
                                +----------+-----------+
                                           | user.created webhook
                                           v
                                +----------------------+
                                |  Clay workbook       |
                                |  - A: email/domain   |
                                |  - B: company enrich |
                                |  - C: seniority      |
                                |  - D: dedupe + qual  |
                                |  - E: webhook out    |
                                +----------+-----------+
                                           | outbound webhook
                                           | (QUALIFIED only)
                                           v
                                +----------------------+
                                |  n8n workflow        |
                                |  (webhook trigger)   |
                                +----------+-----------+
                                           |
                                   [dedupe branch]
                                           |
                              +------------+------------+
                              |                         |
                              v                         v
                 [channel exists]              [new company]
                              |                         |
                              v                         v
                  inviteShared existing      create + pre-seat + inviteShared
                              |                         |
                              +-----------+-------------+
                                          |
                                          v
                               Upsert Attio Company
                                          |
                                          v
                               Upsert Attio Person
                                          |
                                          v
                                    Log + done
```

### Latency budget

- Clay webhook fires within 5–30 seconds of signup (depends on Clay enrichment credits and queue).
- n8n workflow takes ~20–25 seconds per execution in the new-company happy path (due to 2–3s wait nodes between API calls to dodge rate limits).
- **End-to-end target: under 60 seconds** from signup to Slack Connect invite email hitting the customer's inbox.

### Execution concurrency

Set n8n workflow concurrency to **1** in the n8n Cloud UI settings. This cannot be set via API. Serial execution eliminates race conditions between duplicate signups from the same company within the same minute (common at conference bursts).

---

## 3. Modes: Pylon-primary vs Attio-only

The playbook supports two deployment modes. Pick based on the client's CS stack.

### Mode A: Pylon-primary (recommended when client uses Pylon)

- Pylon is the source of truth for "does this company have a channel."
- n8n searches Pylon by domain first. If a Pylon account with a `channels[]` entry exists, use that channel for the new invite.
- Attio is the fallback dedupe and the CRM of record for Company/Person data.
- Pylon account creation is a separate n8n node that runs only when the company is net-new.

### Mode B: Attio-only (when client has no Pylon or equivalent CS tool)

- Attio becomes the source of truth. Add two custom fields to the Company object:
  - `slack_connect_channel_id` (text)
  - `slack_connect_created_at` (timestamp)
- n8n skips the Pylon search node and relies entirely on the Attio Company GET to determine channel existence.
- The Check Company State code node reads `slack_connect_channel_id` from the Attio record instead of from Pylon's channels array.
- The Pylon create-account nodes are deleted from the workflow.
- The Attio company upsert writes `slack_connect_channel_id` instead of `pylon_slack_channel_id`.

Both modes share the same Clay waterfall, the same qualification logic, the same Slack nodes, and the same internal team pre-seating. Only the dedupe-source and the CS-tool-creation nodes differ.

---

## 4. Clay: enrichment, qualification, dedupe

### 4.1 Workbook layout

- **Workbook name convention:** `{{CLIENT_NAME}} Signup Enrichment`
- **Primary table:** `{{CLIENT_NAME}} Signup Enrichment` — receives the WorkOS (or equivalent) webhook, one row per signup.
- **Backtest table (optional):** `{{CLIENT_NAME}} Backtest 100` — a static sample of past signups you run the qualification formula against before going live, to sanity-check the thresholds.

### 4.2 Columns in build order

Work through the phases sequentially. Each phase has a "run condition" that gates enrichment spend.

#### Phase A: Email and domain resolution

| # | Column | Type | Input | Run condition | Notes |
|---|--------|------|-------|---------------|-------|
| A1 | `email` | Webhook field | Signup payload | Always | Required. |
| A2 | `first_name` | Webhook field | Signup payload | Always | Required. |
| A3 | `last_name` | Webhook field | Signup payload | Always | Required. |
| A4 | `email_type` | Formula | `email` | Always | Returns `"Personal"` if domain in `{gmail.com, yahoo.com, hotmail.com, outlook.com, icloud.com, proton.me, protonmail.com, aol.com, msn.com, live.com}`, else `"Work"`. |
| A5 | `work_domain` | Formula | `email` | `email_type = "Work"` | `split(email, "@")[1]`. |
| A6 | `people_enrich` | Enrichment (Apollo or PDL) | `email` | Always | Enrich **everyone**. Seniority is a signal, not a gate. |
| A7 | `discovered_domain` | Formula | `people_enrich` | `email_type = "Personal"` | Pull `people_enrich.current_company.domain` or equivalent. |
| A8 | `final_domain` | Formula | `work_domain`, `discovered_domain` | Always | `COALESCE(work_domain, discovered_domain)`. |

#### Phase B: Existing customer gate (saves enrichment credits)

| # | Column | Type | Input | Run condition | Notes |
|---|--------|------|-------|---------------|-------|
| B1 | `attio_company_lookup` | HTTP API (Attio) | `final_domain` | `final_domain is not empty` | POST `/v2/objects/companies/records/query` with `{ filter: { domains: { "$contains": final_domain } }, limit: 1 }`. |
| B2 | `has_cs_channel` | Formula | `attio_company_lookup` | Always | Reads `has_pylon_slack` (Mode A) or `slack_connect_channel_id is not empty` (Mode B). |

**Optimization:** Put the `has_cs_channel` gate **before** company enrichment. If a company already has a channel, skip Phase C and D entirely — you save the enrichment credit and the Pylon dedupe API call.

#### Phase C: Company enrichment

| # | Column | Type | Input | Run condition | Notes |
|---|--------|------|-------|---------------|-------|
| C1 | `company_enrich` | Enrichment (Clearbit/Apollo) | `final_domain` | `final_domain is not empty AND has_cs_channel = false` | Company data from domain. |
| C2 | `company_name` | Formula | `company_enrich`, `people_enrich` | Always | `COALESCE(company_enrich.name, people_enrich.company_name, final_domain.split(".")[0])`. |
| C3 | `employee_count` | Formula | `company_enrich` | `company_enrich exists` | Extract total headcount. Use `employee_range` midpoint if exact count is missing. |
| C4 | `industry` | Formula | `company_enrich` | `company_enrich exists` | Normalize to a short list: `{AI, SaaS, DevTools, Cloud, Infra, Data, Security, other}`. |
| C5 | `tech_signal` | Formula | `industry`, `company_enrich.tags` | `company_enrich exists` | Boolean. `true` if industry matches the client's tech-signal allowlist (editable in `templates/clay-qualification.formula.txt`). |

#### Phase D: Seniority (signal only, never a gate)

| # | Column | Type | Input | Run condition | Notes |
|---|--------|------|-------|---------------|-------|
| D1 | `job_title` | Formula | `people_enrich` | `people_enrich exists` | Extract title. |
| D2 | `seniority_level` | Formula | `job_title` | `job_title is not empty` | Map to `{Executive, Senior, IC}` using the config in Section 8. |
| D3 | `is_executive` | Formula | `seniority_level` | Always | Boolean. Feeds the exec alert, does not gate qualification. |

#### Phase E: Qualification and outbound

| # | Column | Type | Input | Run condition | Notes |
|---|--------|------|-------|---------------|-------|
| E1 | `qualification` | Formula | `email_type`, `final_domain`, `employee_count`, `tech_signal`, `has_cs_channel`, `is_executive` | Always | See Section 8 for the full decision tree. |
| E2 | `webhook_to_n8n` | Outbound webhook | All fields | `qualification = "QUALIFIED"` | Fires to the n8n webhook URL. |
| E3 | `exec_alert` | Outbound webhook (Slack incoming webhook) | `company_name, first_name, last_name, job_title, qualification` | `is_executive = true AND qualification != "OUT"` | Notifies the CS lead of an executive signup regardless of auto-channel outcome. |

### 4.3 Qualification values (exhaustive)

Clay's qualification formula must return exactly one of these strings. n8n only fires on `QUALIFIED`; the others are for analytics and follow-up.

| Value | Meaning | Who handles it |
|-------|---------|----------------|
| `QUALIFIED` | Work email, passes thresholds, not an existing customer. Fires n8n. | Automated. |
| `CHASE` | Personal email but company enrichment found a qualified company. Needs Clay owner lookup to find a work email. | Manual queue for CS lead. |
| `MAYBE` | Small company with a tech signal and/or exec signup. Too small for auto-channel but worth a human look. | Manual queue. |
| `EXISTING_SLACK` | Company already has a Slack Connect channel. Add the new person to the existing channel via `conversations.inviteShared`. | Automated via Mode A "existing channel" branch. |
| `OUT` | Personal email with no discoverable work domain, or fails all thresholds. | Silently dropped. |
| `UNKNOWN` | Enrichment failed (no employee count, no domain). | Manual queue for retry. |

---

## 5. n8n: orchestration

### 5.1 Workflow settings (set in UI — not in JSON)

- **Execution concurrency:** 1
- **Timezone:** match the client's ops timezone
- **Error workflow:** optional, recommended for production

### 5.2 Node sequence (Mode A, Pylon-primary)

Nodes in the order they execute. For each node, the playbook JSON (`templates/n8n-workflow.template.json`) has the full parameters pre-wired with `{{PLACEHOLDER}}` tokens.

**Phase 1: Ingestion**

| # | Node | Type | Purpose |
|---|------|------|---------|
| 1 | `Clay Webhook` | Webhook | POST trigger. Responds immediately. |
| 2 | `Validate Payload` | Code | Assert required fields (`email, company_domain, qualification`). Throw if missing. Normalize into a clean object. |

**Phase 2: Dedupe**

| # | Node | Type | Purpose |
|---|------|------|---------|
| 3 | `Pylon: Search Account` | HTTP | `POST /accounts/search` by domain. |
| 4 | `Wait: After Pylon` | Wait (3s) | Pylon rate limit is 20 req/min. |
| 5 | `Attio: GET Company` | HTTP | `POST /v2/objects/companies/records/query` by domain. Returns empty if record does not exist yet (normal in Attio). |
| 6 | `Check Company State` | Code | Merge Pylon + Attio results. Set `channelExists`, `existingChannelId`, `pylonAccountExists`, `companyRecordId`. **Pylon wins, Attio fallback.** |
| 7 | `IF: Channel Exists?` | IF | Branch on `channelExists`. |

**Phase 3A: Existing channel branch (channel exists)**

| # | Node | Type | Purpose |
|---|------|------|---------|
| 8 | `Slack: Invite to Existing` | HTTP | `conversations.inviteShared` on the existing channel. |
| 9 | `Wait: After Invite (Existing)` | Wait (2s) | |
| 10 | `Attio: Upsert Person (E)` | HTTP | `PUT /v2/objects/people/records?matching_attribute=email_addresses`. Sets `slack_qualified=true, slack_invite_sent_at=now`. Creates person if net new. |
| 11 | `Log: Invited to Existing` | Code | Emit structured log line: `status=SUCCESS, action=invited_to_existing_channel, email, company, channelId, timestamp`. |

**Phase 3B: New channel branch (channel does not exist)**

| # | Node | Type | Purpose |
|---|------|------|---------|
| 12 | `Generate Channel Name` | Code | Build slug: `{{CHANNEL_NAME_PREFIX}}-{companyNameSlug}` (max 60 chars, lowercase, dash-separated, strip leading/trailing dashes). |
| 13 | `Slack: Create Channel` | HTTP | `conversations.create` with `is_private=true`. **Requires user token (see Section 6).** |
| 14 | `Handle Create Response` | Code | Three branches: `ok=true` -> continue. `error=name_taken` -> set `needsLookup=true`. Any other error -> `throw new Error(...)` with full context to hard stop. |
| 15 | `IF: Name Taken?` | IF | |
| 16 | `Slack: Lookup Channel` | HTTP | `conversations.list` with `types=private_channel, limit=200`. Only fires on name_taken. |
| 17 | `Find Channel ID` | Code | Search the list by name. Sets `channelId` from the match. |
| 18 | `Resolve Channel ID` | Code | Receives from both IF branches. Throws if `channelId` is still empty. |
| 19 | `Invite Bot to Channel` | HTTP | `conversations.invite` with the internal bot user ID. Makes the bot a channel member so downstream automation (Pylon webhook ingestion, CS tool bots) can see messages. |
| 20 | `Wait: After Bot Invite` | Wait (2s) | |
| 21 | `Pick Team Members` | Code | Always adds the CS lead. Randomly picks 2 from the rotating internal team pool. Returns a comma-separated user ID string. See Section 9. |
| 22 | `Slack: Invite Team` | HTTP | `conversations.invite` with the selected user IDs. |
| 23 | `Wait: After Team Invite` | Wait (1s) | |
| 24 | `Wait: After Channel` | Wait (3s) | Buffer before the external-facing Slack Connect invite fires. |
| 25 | `Slack: Invite Shared (New)` | HTTP | `conversations.inviteShared` on the new channel to the customer's work email. |
| 26 | `Wait: After Invite (New)` | Wait (3s) | |
| 27 | `Check Pylon Needed` | Code | Skip Pylon create if `pylonAccountExists = true` (Mode A). In Mode B, skip this node entirely. |
| 28 | `IF: Pylon Needed?` | IF | |
| 29 | `Pylon: Create Account` | HTTP | `POST /accounts` with `name, domains, primary_domain, account_type=customer`. |
| 30 | `Wait: After Pylon Create` | Wait (15s) | See Gotcha G5 — Pylon needs time to propagate the account before the Zapier sync fires. |
| 31 | `Skip Pylon` | Code | Pass-through for the false branch. |
| 32 | `Attio: Upsert Company` | HTTP | `PUT /v2/objects/companies/records?matching_attribute=domains`. Sets `has_pylon_slack=true, pylon_slack_channel_id=<channelId>` (Mode A) or `slack_connect_channel_id=<channelId>, slack_connect_created_at=now` (Mode B). |
| 33 | `Wait: After Company Upsert` | Wait (2s) | |
| 34 | `Attio: Upsert Person (N)` | HTTP | `PUT /v2/objects/people/records?matching_attribute=email_addresses`. Sets `slack_qualified=true, slack_invite_sent_at=now`. |
| 35 | `Log: Channel Created` | Code | Emit structured log: `status=SUCCESS, action=channel_created_and_invited, email, company, channelId, channelName, timestamp`. |

**Total nodes (Mode A, happy path):** 35. Mode B removes nodes 29, 30, 31 (Pylon creation branch) for a total of 32.

### 5.3 Why every API call has a Wait node after it

This is not decorative. Every external API in the chain has a per-minute rate limit:

| API | Limit | Notes |
|-----|-------|-------|
| Pylon `/accounts/search` | 20/min | Most restrictive in the chain. |
| Pylon `POST /accounts` | 60/min | |
| Slack `conversations.create` | Tier 2 (~20/min on Pro, higher on Business+) | Limited by tier and token type. |
| Slack `conversations.inviteShared` | Tier 2 | |
| Slack `conversations.invite` | Tier 3 (~50/min) | |
| Attio query/upsert | ~60/min | Soft limit. |

With concurrency=1 and 2–3s waits between calls, the pipeline processes ~3 signups/minute in the worst-case happy path. That's plenty for a conference burst (typical peak: 20–50 signups in an hour, most dedupe against existing customers).

---

## 6. Slack setup and scopes

### 6.1 User token vs bot token (the single biggest gotcha)

**Slack bot tokens (`xoxb-`) cannot create Slack Connect channels.** This is the #1 gotcha that eats a day if you miss it. The `conversations.create` endpoint for Slack Connect-capable private channels requires a **user token (`xoxp-`)** with the scopes below.

`conversations.inviteShared` will work on some tiers with a bot token if the bot is already a channel member, but the user token is the safer default. The playbook's template JSON uses user tokens for all Slack nodes to keep it consistent.

### 6.2 Required scopes (user token)

| Scope | Used by | Why |
|-------|---------|-----|
| `channels:write` | `conversations.create` (public fallback) | Create public channels if you ever switch modes. |
| `groups:write` | `conversations.create` with `is_private=true` | Create private channels. |
| `mpim:write` | defensive | Some workspaces require this for channel creation flows. |
| `im:write` | defensive | Same. |
| `chat:write` | `conversations.invite` | Required alongside channel membership operations. |
| `chat:write.customize` | Slack audit | Needed for some workspaces' Connect flows. |
| `conversations.connect:write` | `conversations.inviteShared` | The Slack Connect external invite scope. |
| `channels:read` | `conversations.list` (name_taken recovery) | Read workspace channels to find a `name_taken` collision. |
| `groups:read` | `conversations.list` for private channels | Same, for private channels. |

**Getting a user token with these scopes requires a Slack workspace admin to install a custom Slack app into the workspace.** You cannot bootstrap this from n8n. See `AdoptionChecklist.md` step 3.

### 6.3 Slack Connect channel naming

The playbook hardcodes a slug convention:

```
{{CHANNEL_NAME_PREFIX}}-{companyNameSlug}
```

where `companyNameSlug` is the lowercased company name with non-alphanumeric runs replaced by a single dash, leading/trailing dashes stripped, truncated to 55 chars to stay under Slack's 80-char limit including the prefix.

Common prefix values: `user-`, `customer-`, `cs-`, `connect-`. Pick one with the client and do not change it after launch (breaks dedupe assumptions).

---

## 7. Pylon and Attio setup

### 7.1 Attio custom fields (required for both modes)

Create these on the Company object:

| Field | Type | Mode A purpose | Mode B purpose |
|-------|------|----------------|----------------|
| `has_pylon_slack` | checkbox | Fast dedupe signal in Clay | Unused |
| `pylon_account_id` | text | Link back to Pylon account | Unused |
| `pylon_slack_channel_id` | text | Stores the Slack channel ID | Unused |
| `slack_connect_channel_id` | text | Unused | Primary dedupe key |
| `slack_connect_created_at` | timestamp | Unused | Creation audit |

Create these on the Person object (both modes):

| Field | Type | Purpose |
|-------|------|---------|
| `slack_qualified` | checkbox | "This person was auto-invited" |
| `slack_invite_sent_at` | timestamp | When the invite fired |
| `pylon_slack_invite_url` | text | Optional: deep link into the channel |

All of these can be created via the Attio API or the Attio UI. The API path is faster for repeatable deployments and worth scripting.

### 7.2 Pylon account schema (Mode A only)

The playbook creates Pylon accounts with this minimal payload:

```json
{
  "name": "{{companyName}}",
  "domains": ["{{companyDomain}}"],
  "primary_domain": "{{companyDomain}}",
  "account_type": "customer"
}
```

The channel link is **not** included in the create payload. Pylon has a separate Zapier sync that picks up new accounts and pushes the channel ID back into Attio. See Section 11.

This is deliberate. Trying to link the Slack channel directly in the Pylon create call sometimes fails silently if Pylon has not yet seen the channel on its side. The two-step pattern (create account, wait, sync via Zapier) is more robust.

---

## 8. Qualification rubric as config

### 8.1 Config block

This is the only file a deployer should need to edit per client. Lives in `templates/clay-qualification.formula.txt`. Copy it into a Clay formula column.

```
# --- CONFIG: edit these per client ---
MIN_HEADCOUNT_STRONG = 50            # Unconditional qualification floor.
MIN_HEADCOUNT_WITH_SIGNAL = 10       # Qualification floor if tech_signal = true.
MIN_HEADCOUNT_MAYBE = 3              # MAYBE floor, usually for exec signups from small tech companies.
TECH_SIGNAL_INDUSTRIES = ["AI", "Machine Learning", "SaaS", "DevTools", "Cloud", "Infrastructure", "Data", "Security"]
EXECUTIVE_TITLES = ["Founder", "Co-Founder", "CEO", "CTO", "COO", "CPO", "VP", "SVP", "Chief", "Head of", "Director"]
SENIOR_TITLES = ["Senior", "Staff", "Principal", "Lead", "Architect"]
PERSONAL_EMAIL_DOMAINS = ["gmail.com", "yahoo.com", "hotmail.com", "outlook.com", "icloud.com", "proton.me", "protonmail.com", "aol.com", "msn.com", "live.com"]
```

### 8.2 Decision tree (parameterized)

```
IF email_type = "Personal" AND final_domain is empty
    RETURN "OUT"                             # Hard out: no work email possible.

IF has_cs_channel = true
    RETURN "EXISTING_SLACK"                  # Add to existing channel, do not create new.

IF email_type = "Personal" AND final_domain is not empty AND employee_count is not empty
    # Company was discovered via people enrichment.
    IF employee_count >= MIN_HEADCOUNT_STRONG
        RETURN "CHASE"                       # Qualified company, personal email. Human lookup needed.
    IF employee_count >= MIN_HEADCOUNT_WITH_SIGNAL AND tech_signal = true
        RETURN "CHASE"
    RETURN "OUT"

IF employee_count is empty
    RETURN "UNKNOWN"                         # Enrichment failed. Manual retry.

IF employee_count >= MIN_HEADCOUNT_STRONG
    RETURN "QUALIFIED"

IF employee_count >= MIN_HEADCOUNT_WITH_SIGNAL AND tech_signal = true
    RETURN "QUALIFIED"

IF employee_count >= MIN_HEADCOUNT_MAYBE AND tech_signal = true
    RETURN "MAYBE"

IF is_executive = true AND employee_count >= MIN_HEADCOUNT_MAYBE
    RETURN "MAYBE"

RETURN "OUT"
```

Binary, auditable, all parameters in the config block. A deployer adjusting for a new client edits only the config block, never the tree.

---

## 9. Internal team pre-seating

One of the non-obvious design choices from the production run: before the external customer invite fires, the workflow adds internal team members to the channel so it is "warm" the moment the customer joins. No empty channels. No "hey is anyone there" from the customer.

### 9.1 The Pick Team Members node

A Code node with this shape:

```javascript
// Always includes the CS lead. Randomly picks 2 from a rotating pool.
const CS_LEAD = "{{SLACK_USER_CS_LEAD}}";
const POOL = [
  {name: "{{TEAM_MEMBER_1_NAME}}", id: "{{SLACK_USER_TEAM_MEMBER_1}}"},
  {name: "{{TEAM_MEMBER_2_NAME}}", id: "{{SLACK_USER_TEAM_MEMBER_2}}"},
  {name: "{{TEAM_MEMBER_3_NAME}}", id: "{{SLACK_USER_TEAM_MEMBER_3}}"},
  {name: "{{TEAM_MEMBER_4_NAME}}", id: "{{SLACK_USER_TEAM_MEMBER_4}}"}
];

// Fisher-Yates shuffle.
for (let i = POOL.length - 1; i > 0; i--) {
  const j = Math.floor(Math.random() * (i + 1));
  [POOL[i], POOL[j]] = [POOL[j], POOL[i]];
}
const picked = POOL.slice(0, 2);

const teamIds = [CS_LEAD, ...picked.map(p => p.id)];
return [{json: { ...$json, teamUserIds: teamIds.join(",") }}];
```

The pool size (4) and the pick count (2) are tunable per client. Most B2B tech CS orgs have a ~4–6 person team and want the load spread randomly. A solo CS lead just uses `CS_LEAD` alone.

### 9.2 Why random-within-pool

- **Load balancing** without a round-robin table in a database.
- **Rotating exposure** so no single team member becomes the face of every new account.
- **Graceful if someone is OOO** — the other 3 still get picked.
- **Simple to explain** to the CS team. No one feels gamed.

### 9.3 Bot user invite (node 19)

Before the team members go in, the workflow also invites a specific Slack bot user via `conversations.invite`. This is the account that represents the CS tool's (or observability tool's) Slack app inside the channel. Private channels do not auto-add bots; they have to be explicitly invited. Skipping this means the CS tool never sees the channel and Pylon ingestion silently fails. See Gotcha G6.

---

## 10. Error handling and alerts

### 10.1 Error strategy by node class

| Node class | On error | Why |
|------------|----------|-----|
| `Validate Payload` | Throw | Bad input from Clay is a config error, not a runtime error. Halt immediately so you see it in the execution log. |
| `Pylon: Search Account` | Throw | Dedupe is non-negotiable. Better to fail loudly than to create duplicate channels. |
| `Attio: GET Company` | Continue regular output | Empty result is normal. Downstream Code node handles the empty case. |
| `Slack: Create Channel` | Handle in Code node | The `Handle Create Response` node explicitly branches on `name_taken` (recoverable) vs any other error (throw). |
| `Slack: Lookup Channel` | Continue | The `Find Channel ID` Code node checks for a match and sets `lookupFailed=true` if none found. |
| `Resolve Channel ID` | Throw | If we got here with no channel ID, the workflow cannot proceed. |
| `Slack: Invite to Existing`, `Slack: Invite Shared (New)` | Throw on failure | A failed invite means the customer never gets the channel. Do not proceed to Attio writes. |
| `Pylon: Create Account` | Throw | Same as above — if we cannot persist the account on the CS tool side, later dedupe will break. |
| `Attio: Upsert Company`, `Attio: Upsert Person` | Continue regular output + alert | A failed Attio write leaves the channel orphaned in the CRM. Alert to Slack ops channel for manual reconciliation. |

### 10.2 Error alert node (recommended)

Attach a final `Slack: Alert Ops` node to every critical failure branch. Payload:

```
*Conference Slack Connect Pipeline: execution failed*
Client: {{CLIENT_NAME}}
Step: {{failed_node_name}}
Email: {{email}}
Company: {{company_name}}
Error: {{error.message}}
Execution: {{$execution.id}}
```

Send it to the client's internal `#cs-ops` or `#gtm-ops` channel, not the customer-facing one.

---

## 11. Zapier companion: Pylon -> Attio channel ID sync

This is a small but load-bearing side car that lives outside n8n.

### 11.1 What it does

Pylon fires a webhook when a new account is created. The Zap:

1. Catches the Pylon webhook.
2. Waits 15 seconds (critical — see Gotcha G5).
3. Makes a Code step call to `GET https://api.usepylon.com/accounts/{id}` to fetch the current `channels[0].channel_id` value. The raw webhook payload does not reliably include the channel ID yet because Pylon's internal state is still propagating.
4. Uses a Path filter to only write back to Attio if the channel ID is non-empty.
5. Makes a custom Attio API request to `PUT /v2/objects/companies/records` with the channel ID.

### 11.2 Why not do this in n8n?

You could. The reason the production version uses Zapier is that the Pylon webhook arrives asynchronously from the n8n workflow's `POST /accounts` call, and running a second n8n workflow purely for this sidecar feels like overkill. Either tool works. If you are Zapier-averse, spec a second n8n workflow listening on a webhook URL you register in Pylon's webhook settings.

---

## 12. Deployment ISC (verify your running pipeline)

When you have deployed the playbook for a new client, run through these criteria before telling the client it is live. Every one is binary.

| # | Criterion | Verify method |
|---|-----------|---------------|
| D1 | A signup with a work email passing the thresholds triggers a channel within 60 seconds | Send a test signup, time it |
| D2 | A signup with a personal email and no discoverable work domain is marked `OUT` and fires nothing | Send test, read Clay row |
| D3 | A signup from an existing customer (company already has `has_cs_channel=true`) adds the person to the existing channel and does **not** create a new one | Send test with a known customer domain |
| D4 | A duplicate signup from the same company within 60 seconds results in exactly one channel, not two | Fire two test signups back to back |
| D5 | A `name_taken` collision (channel slug already exists) is recovered via lookup, not a hard error | Pre-create a channel with the target slug, fire test |
| D6 | The CS lead is always in the channel; 2 additional team members from the pool are present | Inspect channel membership after test |
| D7 | The CS tool bot is a member of the channel | Inspect membership |
| D8 | Attio Company record has `has_cs_channel=true` and the correct channel ID within 90 seconds | Open Attio, read the record |
| D9 | Attio Person record has `slack_qualified=true` and a non-null `slack_invite_sent_at` timestamp | Same |
| D10 | A failing Attio write triggers a Slack ops alert | Temporarily break the Attio API key, fire test, confirm alert |
| D11 | The customer receives a Slack Connect invite email from Slack (not from Resend or your app) | Use a real work email in the test |
| D12 | Qualification formula returns one of the seven values for every test case in the backtest table | Run backtest, grep output |

Do not declare the pipeline live until all 12 pass.

---

## 13. Post-launch operations

### 13.1 Daily health check (first week)

- Read the n8n execution log for any failed executions.
- Diff Clay's `QUALIFIED` count against n8n's success count. They should match within 1–2 (the delta is executions in flight at query time).
- Spot-check 3 random channels to confirm the internal team is present and the customer accepted the invite.

### 13.2 Weekly optimization

- Review the Clay qualification distribution. If `UNKNOWN` is more than 10% of signups, enrichment is failing — investigate Apollo/Clearbit credits or switch vendors.
- Review `CHASE` queue. If it is growing unmanaged, lower `MIN_HEADCOUNT_STRONG` for `CHASE` or accept it as a backlog.
- Review `MAYBE` queue. Decide whether to promote the threshold or drop the tier entirely.

### 13.3 Pending-invite reminders (post-launch extension)

Slack's `conversations.info` returns `is_pending_ext_shared=true` when an invite has been sent but not accepted. Spec a daily cron that:

1. Queries Attio for all Person records with `slack_qualified=true AND slack_invite_sent_at > 3 days ago AND slack_invite_accepted_at is null`.
2. For each, calls `conversations.info` on the company's channel ID.
3. If `is_pending_ext_shared=true`, fires a reminder task to the CS lead (not an automated email — human-in-the-loop).

This is not part of the core playbook but is the natural next feature. Stub it now.

### 13.4 Stakeholder update cadence

After the first week of a conference run, send the client a one-page update with:

- Total signups
- Qualified count
- Channels created
- Channels with customer accept
- Avg time-to-invite
- Top 5 companies by seniority of signup

This is not automated by the playbook. It is how you keep the client excited about the asset they are paying for.
