# HopIn — Ride-Hailing LiveView Example for Greenlight

A standalone Phoenix LiveView ride-hailing application demonstrating every core `Greenlight` feature with **zero Node/npm/esbuild setup** required.

## What This Example Showcases

- **Automatic Ecto Schema Discovery** — `Hopin.Accounts.Rider`, `Hopin.Accounts.Company`, and `Hopin.Markets.City` are registered in `config/config.exs` with inferred search fields, badges, rule attributes, and associations.
- **3-Level Override Precedence (`Rider` > `Company` > `City`)** — `:split_fare` is Global ON, denied for Acme Corp (`company`), and explicitly allowed for Bob Martinez (`rider`); `:autonomous_rides` is allowed for San Francisco (`city`) and denied for David Okafor (`rider`).
- **Reusable Segments** — `@early_adopters` combines hand-picked members with a `rider.email ends_with @hopin.dev` rule so Alice and Yuki get `:autonomous_rides` in any city.
- **JSON Payloads & Override Payloads** — `:surge_pricing` has a default `1.4×` payload, overridden to `1.8× Midtown Rush` for New York; `:promo_banner` drives the live top banner & discount percentage.
- **Runtime Attribute Rules** — `:priority_pickup` targets `rider.tier in gold,platinum`.
- **Sticky Percentage Rollouts** — `:live_eta_v2` rolls out to 50% of riders deterministically by `rider` ID.
- **Scoped Real-Time LiveView PubSub Sync** — `HopinWeb.RideLive` pipes `socket |> Greenlight.watch([rider, company, city])`, which automatically diffs entity subscriptions and updates live without waking up for unrelated users.
- **Live `Greenlight.evaluate_payload/2` Inspector** — Side panel showing `enabled?`, `Greenlight.format_reason/1`, raw reason tuple, and active JSON payload for every flag.
- **Standalone Dashboard & MCP Endpoint** — Mounted at `/admin/flags` and `/mcp/greenlight`.
- **Async-Safe Tests** — `test/` demonstrates `async: true` tests with `Greenlight.put_test_override/3` and `Greenlight.put_test_payload/2`.

## Quick Start

From `examples/hopin`:

```bash
mix setup
mix phx.server
```

Then open:

- **HopIn App:** [http://localhost:4000](http://localhost:4000)
- **Greenlight Dashboard:** [http://localhost:4000/admin/flags](http://localhost:4000/admin/flags)

> Tip: Open both URLs side by side, switch Riders/Cities in HopIn, and toggle flags or edit JSON payloads in `/admin/flags` to watch the UI react live.

### Database Configuration

By default, `config/dev.exs` connects to Postgres on `localhost:5432` using your local OS `$USER` (or `postgres`) and database `hopin_dev`. Override with standard env vars if needed:

```bash
PGUSER=postgres PGPASSWORD=postgres mix setup
```

### Running Tests & Stale Flag Audit

```bash
mix test
mix greenlight.audit
```
