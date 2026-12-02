# bolt-dbt-openaiads-package

dbt models for **OpenAI Ads (ChatGPT Ads)**, by campaign, ad group and ad.

## What makes this package different

Every other `bolt-dbt-*-package` reads a Fivetran-landed schema. **There is no
Fivetran connector for OpenAI Ads.** The `openaiads_raw` schema is written by an
in-house extractor (`openai_ads_sync.py`) that pulls the Ads Management API
directly and runs on our own scheduler.

Two consequences worth knowing before you touch anything:

1. **The transformation cannot be `INTEGRATED`-scheduled.** Sibling channels hang
   their Fivetran transformation off their connector's sync. There is no connector
   here, so instead the extractor calls
   `POST /v1/transformations/{id}/run` itself once the load commits. dbt therefore
   runs strictly behind the data, and a failed load never triggers a run over stale
   rows. Fivetran's own `INTERVAL` schedule is kept only as a slow fallback.
2. **A `dbt deps` step is required the first time, and after every package change.**
   Fivetran caches installed packages: one that was never installed will never
   appear on its own, and — worse — dbt refuses to run at all while `packages.yml`
   lists more packages than `dbt_packages/` holds, so adding this package to a
   client repo breaks *that client's other transformations* until a `dbt deps`
   runs. Once installed it can be dropped from the steps, but it must come back
   whenever this package is updated, or Fivetran keeps serving the cached copy.

The raw tables deliberately mirror the Fivetran shape — `*_history` for entities,
`*_insights` for facts, plus source aliases in `models/base/openaiads.yml` — so
these models read the same way as the tiktok/facebook packages.

## Models

| Model | Grain | Materialization |
|---|---|---|
| `_stg_openaiads_campaigns_insights` | campaign × day | ephemeral |
| `_stg_openaiads_ad_groups_insights` | ad group × day | ephemeral |
| `_stg_openaiads_ads_insights` | ad × day | ephemeral |
| `openaiads_performance_by_campaign` | campaign × date × granularity | table |
| `openaiads_performance_by_ad_group` | ad group × date × granularity | table |
| `openaiads_performance_by_ad` | ad × date × granularity | table |

**Nothing here is incremental, and that is deliberate.** The sibling packages are
incremental because Fivetran lands the vendor payload across child tables (actions,
conversions, action values) that must be joined into one row per entity × date over
millions of rows. This source is a few hundred rows in total — a full rebuild takes
seconds, so the reporting models are plain `table` and the `_stg_*` feeders are
`ephemeral` (compiled into CTEs, persisting nothing, so there is no
`openaiads_base` schema).

That is not just simpler, it removes a real failure mode. An earlier version copied
the sibling packages' `incremental` + `delete+insert` config verbatim. The first run
built fine; the *second* took the `is_incremental()` branch, whose lookback read
`max(date)` from `{{ this }}` (it cannot read the feeder — that one is ephemeral),
and Redshift rejected the generated SQL. Incremental state is only exercised on the
second run, so this passes every first-run smoke test. Do not reintroduce it unless
the volume genuinely demands it — and if you do, run it twice before believing it.

Two things still follow from the ephemeral feeders:

- Column lists are introspected from the **source**, never from `ref('_stg_…')` — an
  ephemeral model has no relation in the warehouse to introspect.
- Schema tests sit on the reporting models, not the feeders — dbt cannot test an
  ephemeral model.

Each reporting model carries all five granularities (`day`, `week`, `month`,
`quarter`, `year`) in one table, keyed by `date_granularity` — same as the other
packages. Always filter on exactly one `date_granularity` value.

## ⚠️ `conversions` is not a fixed metric — check it per account

The API returns `spend`, `impressions`, `clicks` and `conversions`. There is **no
revenue field** (`roas` responds but is always 0), so these models expose **no
`purchases` and no `revenue` column**.

`conversions` counts **whatever conversion event that campaign optimizes for**. It
is not inherently a purchase, and it can differ between accounts, or between
campaigns in the same account. Never assume it means purchases.

To find out what an account is actually counting:

1. Ads Manager → **Herramientas → Conversiones → Eventos de conversión**. The list
   shows every event wired to the pixel (typically `page_viewed`, `contents_viewed`,
   `items_added`, `checkout_started`, `order_created`) and which are **used by a
   campaign**.
2. Cross-check the event id shown there against `conversion_event_setting_ids` on
   the campaign object returned by the API — they match exactly, which is how you
   tie a campaign to its event.

The UI is the only way: every API endpoint that would resolve an event id
(`/conversion_event_settings`, `/conversions`, `/pixels`) returns 404.

Then alias it in the **client repo** model to the house vocabulary — e.g.
`conversions as add_to_cart` when the campaign optimizes `items_added`, or
`conversions as purchases` when it optimizes `order_created`. The package keeps the
source's native name; the client layer does the mapping, same as every other
channel.

A useful sanity check: compare against GA4 for the traffic the campaign tags (its
landing-page template injects `utm_medium=paid`). If the account optimizes an
upper-funnel event, GA4 will attribute **zero purchases** to that traffic while the
API happily reports conversions.

Note `conversions` is also **undocumented on the endpoint the extractor calls** —
OpenAI documents it only for `POST /conversions/insights`, where it equals
`click_through_conversions` (view-through is reported separately). It comes back
from `GET /ad_account/insights` anyway. If it ever stops, the extractor stores NULL
rather than failing.

## ⚠️ Known tracking gap: clicks ≫ GA4 sessions

On the accounts observed so far, OpenAI-reported clicks vastly exceed the paid
sessions GA4 records for the same window — in one case by ~75%, in another almost
entirely. The missing traffic appears to land in the `chatgpt.com / ai-assistant`
bucket, which is where organic ChatGPT traffic goes, meaning paid gets counted as
organic.

This is unresolved and **not** a modeling bug. Treat any click-to-session or
session-based CVR built across OpenAI Ads and GA4 as unreliable until the UTM setup
is verified for that account.

## Cross-level spend differs by ~1 cent

OpenAI rounds spend to cents independently at each aggregation level. Summing
ad-level spend can differ from the campaign total by ~0.01 per day. Campaign and
ad-group levels reconcile exactly. Do not write tests asserting cross-level
equality — allow a cent of tolerance.

## Install

```yaml
# packages.yml
  - git: "https://github.com/superbolt-agency/bolt-dbt-openaiads-package.git"
    revision: main
```

The three thin client-facing models (`openaiads_campaign_performance`,
`openaiads_ad_group_performance`, `openaiads_ad_performance`) live in the client
repo's `models/reporting/`, not here — same split as every other source. They are
identical for every client (`alias` resolves the database name at run time) apart
from the `conversions` alias, which follows that account's optimization event.

Fivetran transformation — include the `dbt deps` step for the first run (see the
caveats at the top of this file), and set the client's transformation id in the
extractor's `CLIENTS` map so it gets triggered on load:

```
step 1  Install packages   dbt deps
step 2  openaiads          dbt run --select +openaiads_campaign_performance +openaiads_ad_group_performance +openaiads_ad_performance
```

Deploy order matters: create the transformation **with** `dbt deps` first, then push
the models and `packages.yml` to the client repo, then trigger it. Pushing first
leaves that client's other transformations failing until deps runs.
