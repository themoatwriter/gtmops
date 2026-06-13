# Adoption Checklist — Conference Slack Connect Pipeline

Use this document as your working checklist when standing up the playbook for a new client. Work top to bottom. Do not skip ahead — later steps depend on earlier ones.

**Target time to first qualified signup in a channel: one working day.**

---

## Pre-flight (before you start the clock)

- [ ] You have read `Playbook.md` end to end.
- [ ] Client has a self-serve signup flow that fires a webhook on user creation. Confirm the signup provider (WorkOS, Clerk, Auth0, Supabase Auth, custom).
- [ ] Client is on Slack **Business+ or Enterprise Grid**. Confirm by asking the client's workspace admin. Free and Pro lack full Slack Connect API support.
- [ ] Client has an Attio workspace. If not, create one and import their existing CRM data first — separate project.
- [ ] Client uses Pylon (Mode A) OR you have confirmed with the client that they do not want a CS tool (Mode B). Pick the mode now.
- [ ] You have n8n Cloud access shared with the client or on your agency's workspace.
- [ ] Clay has enrichment credits (Apollo/PDL/Clearbit) sufficient for expected signup volume × 3 (3x buffer covers retries and backtests).

If any pre-flight item is a `no`, resolve it before starting Step 1. These are hard prerequisites.

---

## Step 1: Provision credentials and environment (60 min)

- [ ] Copy `templates/env.template` to a fresh `.env` file.
- [ ] Fill in every `{{PLACEHOLDER}}`. The template has a "how to get" note next to each.
- [ ] Create a custom Slack app in the client's workspace **as a workspace admin** (not as yourself — user tokens inherit the installing admin's permissions).
  - [ ] Add every OAuth user scope listed in `Playbook.md` Section 6.2.
  - [ ] Install the app. Copy the `xoxp-` user token into `.env`.
  - [ ] **Do not use a bot token.** Bot tokens cannot create Slack Connect channels. See Gotcha G1.
- [ ] Generate an Attio API key scoped to the client's workspace. Copy into `.env`.
- [ ] If Mode A: generate a Pylon API key. Copy into `.env`.
- [ ] (Optional) Create an incoming Slack webhook for the client's internal `#cs-ops` channel for error alerts. Copy into `.env`.

**Exit criteria:** `.env` is complete and every placeholder has a real value. No nulls, no TBDs.

---

## Step 2: Create Attio custom fields (15 min)

Run the Attio API calls (or use the UI) to create the custom fields listed in `Playbook.md` Section 7.1.

- [ ] On Company object: `has_pylon_slack` (checkbox), `pylon_account_id` (text), `pylon_slack_channel_id` (text) — if Mode A.
- [ ] On Company object: `slack_connect_channel_id` (text), `slack_connect_created_at` (timestamp) — if Mode B.
- [ ] On Person object: `slack_qualified` (checkbox), `slack_invite_sent_at` (timestamp).
- [ ] (Optional) On Person object: `pylon_slack_invite_url` (text) — Mode A.

**Exit criteria:** Fields visible in Attio UI. Record IDs noted in `.env` if you need to reference them later.

---

## Step 3: Identify internal team pool (15 min)

The playbook pre-seats each new channel with the CS lead plus 2 rotating team members.

- [ ] Identify the CS lead. This person is always added. Get their Slack user ID (via `https://app.slack.com/client/<workspace_id>/<user_id>` URL).
- [ ] Identify 3–5 additional internal team members who should rotate into channels. Get their Slack user IDs.
- [ ] Also identify the CS tool bot user (Pylon bot in Mode A, or skip in Mode B). Private channels do not auto-add bots. Get the bot's user ID.
- [ ] Paste all these IDs into `.env` with the names as comments.

**Exit criteria:** 5–7 Slack user IDs in `.env`: 1 CS lead, 3–5 rotating team members, 1 CS tool bot (Mode A only).

---

## Step 4: Build the Clay workbook (90 min)

- [ ] Create a new Clay workbook named `{{CLIENT_NAME}} Signup Enrichment`.
- [ ] Create the primary table. Wire the client's signup webhook (WorkOS `user.created` or equivalent) into it.
- [ ] Add columns A1–A8 (Phase A: email and domain resolution) per `Playbook.md` Section 4.2.
- [ ] Add column B1 (Attio company lookup) and B2 (has_cs_channel gate). **Put this before enrichment** so existing customers skip Phase C and save credits.
- [ ] Add columns C1–C5 (Phase C: company enrichment).
- [ ] Add columns D1–D3 (Phase D: seniority).
- [ ] Add column E1 (qualification formula). Copy from `templates/clay-qualification.formula.txt`. Edit the config block at the top for the client's thresholds.
- [ ] Create a backtest table with 50–100 static sample rows. Run the qualification formula against it. Eyeball the distribution:
  - Roughly: 10–30% QUALIFIED, 10–20% CHASE, 20–40% OUT, rest EXISTING_SLACK/MAYBE/UNKNOWN.
  - If >50% are OUT, thresholds are too high. If >50% are QUALIFIED, too low.
- [ ] Do NOT add the outbound webhook column (E2) yet. You need the n8n URL first.

**Exit criteria:** Backtest table shows a sane qualification distribution. You can explain every qualification value to the client in one sentence.

---

## Step 5: Import and configure the n8n workflow (60 min)

- [ ] Open n8n Cloud.
- [ ] Create a new workflow via `Import from file` -> `templates/n8n-workflow.template.json`.
- [ ] Open the workflow. It will have every `{{PLACEHOLDER}}` visible in the HTTP node headers and Code nodes.
- [ ] Do a global find-and-replace across the workflow JSON (or click through each node). Replace:
  - `{{PYLON_API_KEY}}` with the real Pylon key (Mode A only — otherwise delete the Pylon nodes).
  - `{{ATTIO_API_KEY}}` with the real Attio key.
  - `{{SLACK_USER_TOKEN}}` with the `xoxp-` token.
  - `{{CHANNEL_NAME_PREFIX}}` with the client's chosen prefix (e.g. `user`, `customer`, `cs`).
  - `{{SLACK_USER_CS_LEAD}}` with the CS lead's user ID.
  - `{{SLACK_USER_TEAM_MEMBER_1}}` through `{{SLACK_USER_TEAM_MEMBER_4}}` with the rotating pool IDs.
  - `{{SLACK_BOT_USER_ID}}` with the CS tool bot user ID (Mode A only).
- [ ] If Mode B: delete nodes `Pylon: Search Account`, `Wait: After Pylon`, `Pylon: Create Account`, `Wait: After Pylon Create`, `Skip Pylon`, and the IF `Pylon Needed?` branch. Rewire `Check Company State` to read dedupe data from the Attio GET result only.
- [ ] **In the workflow settings UI, set Execution Concurrency = 1.** This cannot be done via API or JSON import. Critical.
- [ ] Activate the workflow. Copy the webhook URL.

**Exit criteria:** Workflow is active. Webhook URL is copied. Zero `{{PLACEHOLDER}}` strings remain in any node (verify with a global text search).

---

## Step 6: Wire Clay to n8n (15 min)

- [ ] In the Clay workbook, add column E2 (outbound webhook). Point it at the n8n webhook URL from Step 5.
- [ ] Set the run condition: `qualification = "QUALIFIED"` (and nothing else — CHASE, MAYBE, EXISTING_SLACK, OUT, UNKNOWN should NOT fire n8n).
- [ ] (Optional) Add column E3 (exec alert Slack webhook) for executive signup notifications.

**Exit criteria:** Webhook column is configured. Firing condition is gated strictly to `QUALIFIED`.

---

## Step 7: End-to-end test (45 min)

- [ ] **Test 1 — Work email, qualified:** Create a fake signup through the client's production signup flow using a work email at a real B2B tech company that is NOT an existing customer. Expected: full new-channel path, channel created, team seated, invite sent.
  - Verify in n8n execution log: all nodes green.
  - Verify in Slack: channel exists with correct name, internal team is members, Slack Connect invite fired.
  - Verify in Attio: Company has `has_cs_channel=true` and correct channel ID within 90 seconds.
  - Verify in Attio: Person has `slack_qualified=true` and `slack_invite_sent_at` set.
  - **Time it.** Must be under 60 seconds from signup to invite hitting the customer's inbox.

- [ ] **Test 2 — Existing customer:** Create a fake signup from a known existing customer domain. Expected: existing-channel path. No new channel created. Invite added to existing channel.
  - Verify: Slack shows one channel for that company (not two).
  - Verify: the existing channel has the new person invited.

- [ ] **Test 3 — Personal email, no discoverable domain:** Create a signup with a `@gmail.com` address where the email prefix is a random string (so Apollo/PDL cannot find a company). Expected: `OUT` in Clay. n8n should NOT fire.
  - Verify: no n8n execution recorded.
  - Verify: Clay row shows `qualification=OUT`.

- [ ] **Test 4 — Personal email, qualified company:** Create a signup with a `@gmail.com` address using a real person at a known tech company (verify via LinkedIn first). Expected: `CHASE` in Clay. n8n should NOT fire.
  - Verify: Clay row shows `qualification=CHASE`.
  - Verify: no n8n execution.

- [ ] **Test 5 — `name_taken` collision:** Manually create a Slack channel with the exact slug the next test signup would generate. Fire Test 1 with that company. Expected: recovery via `conversations.list` lookup. New person invited to the manually-created channel instead of a second one being created.
  - Verify: n8n execution log shows the Find Channel ID branch was taken.
  - Verify: no second channel exists in Slack.

- [ ] **Test 6 — Duplicate within 60 seconds:** Fire two test signups from the same new company back to back. Expected: first creates the channel, second hits the existing-channel branch. Exactly one channel at the end.
  - Verify: Slack shows one channel.
  - Verify: both people invited.
  - This is the concurrency=1 check. If you see two channels, concurrency is not set.

- [ ] **Test 7 — Attio failure alert:** Temporarily set `{{ATTIO_API_KEY}}` in n8n to an invalid value. Fire a test signup. Expected: channel is still created (Attio is downstream), but the ops alert fires in the client's internal channel. Then restore the real key.
  - Verify: alert received.
  - Verify: channel was created despite the downstream failure (fail-forward pattern).

**Exit criteria:** All 7 tests pass. The Deployment ISC checklist in `Playbook.md` Section 12 passes every line.

---

## Step 8: Zapier companion (Mode A only, 30 min)

- [ ] Create a new Zap: "{{CLIENT_NAME}}: New Pylon account -> Attio sync".
- [ ] Trigger: Pylon webhook on `account.created`.
- [ ] Step 1: Delay by 15 seconds. **Critical** — see Gotcha G5.
- [ ] Step 2: Code step (JavaScript) that calls `GET https://api.usepylon.com/accounts/{{account_id}}` and extracts `data.channels[0].channel_id`.
- [ ] Step 3: Filter path. Only continue if channel ID is non-empty.
- [ ] Step 4: Custom API request to Attio: `PUT /v2/objects/companies/records?matching_attribute=domains` with `pylon_slack_channel_id` set to the channel ID.
- [ ] Activate the Zap.
- [ ] Test: fire Test 1 again. Confirm the Attio company record has `pylon_slack_channel_id` populated within 30 seconds of channel creation.

**Exit criteria:** Zap active, Attio reflects Pylon's channel ID after create.

---

## Step 9: Observability and alerting (30 min)

- [ ] Create a Slack channel in the client's internal workspace for ops alerts (usually `#cs-ops` or `#gtm-ops`).
- [ ] Wire the n8n error alert node (`Slack: Alert Ops`) at every critical failure branch to post to that channel.
- [ ] Create a Clay observability column that logs every `qualification != QUALIFIED` row to a shared Airtable or Notion database so the CS team can review the CHASE and MAYBE queues.
- [ ] Set up a daily health check: eyeball the n8n execution log for errors once a day for the first week.

**Exit criteria:** Alerts fire to a channel a human watches. CHASE/MAYBE queue is visible to the CS team.

---

## Step 10: Hand off and monitor (30 min)

- [ ] Write a one-page "how this works" doc for the client's CS lead. Template:
  - What the pipeline does (2 sentences).
  - How to add/remove people from the rotation pool.
  - How to adjust the qualification thresholds (point them at the Clay config block).
  - Who to call when something breaks (you).
- [ ] Post a "we're live" message in the client's internal channel with a link to the Deployment ISC checklist so the CS team can verify independently.
- [ ] Set a calendar reminder to review the pipeline's first-week metrics on day 7.

**Exit criteria:** Client knows the pipeline is live and knows how to operate it. You have a day-7 checkpoint on the calendar.

---

## Completion

When every box above is checked, the playbook is deployed for this client. Keep your own running log of deployments (client, date, stack choices, and any gotchas that required a playbook update).

If you hit a gotcha that is not in `Gotchas.md`, **add it before closing out** — that is how the playbook stays useful for the next deployment.
