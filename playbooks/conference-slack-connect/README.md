# Conference Slack Connect Pipeline (Playbook)

**Pack:** GTMOps > playbooks > conference-slack-connect
**Status:** v1 — extracted from a production run, battle-tested on live traffic
**Applies to:** Any B2B tech client hosting a conference, product launch, webinar, or signup push where qualified sign-ups should land in a direct, high-touch Slack Connect channel within seconds of signing up.

---

## What this playbook does

Turns raw product signups into qualified, enriched, deduped, and auto-invited Slack Connect channels with an internal CS team pre-seated in each channel. Zero touch from the sales team until the customer replies.

```
Signup (WorkOS or equivalent)
    |
    +--> Clay (enrichment + qualification + dedupe gate)
              |
              | outbound webhook on QUALIFIED only
              v
          n8n workflow
              - Dedupe against CS tool (Pylon or Attio)
              - Generate channel slug
              - Create private Slack channel
              - Invite internal bot + rotating team
              - Fire Slack Connect invite to work email
              - Link channel in CS tool (if present)
              - Upsert Company + Person in Attio
              - Log result
```

**Latency target:** qualified signup -> customer receives Slack Connect invite in **under 60 seconds** end-to-end.

---

## When to use this

Use it when every single one of these is true:

1. Client is B2B tech (SaaS, AI, devtools, cloud, infra, platform).
2. Client already has a self-serve signup flow that fires a webhook per new user (WorkOS, Clerk, Auth0, custom, etc.).
3. Client is on Slack **Business+ or Enterprise Grid** (Slack Connect is not on Free or Pro for all features).
4. Client wants a white-glove onboarding motion for their best-fit signups, not a generic welcome email.
5. There is a measurable, time-bounded signal window you want to capitalize on — a conference, a Product Hunt launch, a webinar, a paid campaign landing page. The playbook is built to handle bursts.

Do not use it when:

- The client has no work-email filter appetite (i.e. they want to auto-Slack everyone). This playbook enforces a personal-email filter by design.
- The client wants channels created for every signup regardless of fit. Overkill and expensive.
- The client lacks a CS team to actually staff the channels once created. Empty channels are worse than no channels.

---

## Playbook ISC (is this playbook actually reusable?)

These are state-based criteria for the playbook artifact itself. They answer: "can a new operator pick this up on a Monday and ship it by Friday for a new client?"

| # | Criterion | Verify |
|---|-----------|--------|
| 1 | Zero client-specific names, domains, Slack user IDs, or workspace IDs appear in `Playbook.md`, `AdoptionChecklist.md`, `Gotchas.md`, or `README.md` | Grep for any client names |
| 2 | Every API key, workspace ID, and assignee ID is referenced as `{{PLACEHOLDER}}` in `templates/` | Grep `templates/` for live secrets |
| 3 | A new client can be stood up end-to-end in one working day by following `AdoptionChecklist.md` | Dry run against the checklist |
| 4 | Every baked-in gotcha in `Gotchas.md` has symptom -> root cause -> fix -> prevention | Read each entry |
| 5 | Playbook documents both "Pylon-primary" mode and "Attio-only" mode | Read `Playbook.md` Modes section |
| 6 | Playbook includes a Deployment ISC that tells users how to verify their own running pipeline | Read `Playbook.md` Deployment ISC section |
| 7 | Qualification thresholds (headcount, tech signal keywords, executive titles) live in a single config block a deployer edits | Read `templates/clay-qualification.formula.txt` |

---

## File index

| File | Purpose |
|------|---------|
| `README.md` | This file. TL;DR, when-to-use, index, playbook ISC. |
| `Playbook.md` | The full technical spec: architecture, Clay waterfall, n8n node-by-node, qualification rubric, modes, campaign ISC, verification steps. |
| `AdoptionChecklist.md` | Ordered day-of deployment checklist. Zero to first qualified signup in channel. |
| `Gotchas.md` | Catalog of baked-in learnings. Symptom -> root cause -> fix -> prevention. |
| `templates/env.template` | Environment variable names with "how to get each" notes. |
| `templates/n8n-workflow.template.json` | Sanitized n8n workflow JSON, fully placeholderized. Import, replace, activate. |
| `templates/clay-qualification.formula.txt` | Parameterized qualification logic with a config block at the top. |

---

## Stack this playbook assumes

| Tool | Role | Substitutable? |
|------|------|----------------|
| **WorkOS** | Signup event source (`user.created` webhook) | Yes — any auth provider that fires a webhook on signup (Clerk, Auth0, Supabase Auth, custom) |
| **Clay** | Enrichment waterfall + qualification formula + outbound webhook | No — the playbook's qualification logic is built in Clay's column-and-formula model |
| **n8n Cloud** | Orchestrator for the post-qualification side | Partially — can be rebuilt in Zapier but Code nodes and rate limiting get ugly |
| **Slack Business+** | Channel creation and Slack Connect invite | No — Slack Connect is Slack-only |
| **Pylon** | CS tool, source of truth for channel existence | **Yes (optional)** — Attio-only mode is documented in `Playbook.md` |
| **Attio** | CRM for Company + Person records and dedupe fallback | Substitutable with HubSpot or Salesforce but requires rebuilding the upsert nodes |

---

## Quick start

```
1. Read Playbook.md end-to-end (~20 min).
2. Open AdoptionChecklist.md and work top to bottom.
3. When you hit a gotcha, consult Gotchas.md before Googling.
4. When something breaks in production, check the Deployment ISC in Playbook.md.
5. If you improve the playbook, add your learning to Gotchas.md and bump the version in README.md.
```

---

## Version history

| Version | Date | What changed |
|---------|------|--------------|
| v1 | 2026-04-10 | Extracted from a live production run at a B2B AI conference. 14 qualified prospects auto-invited end-to-end over the event window. |
