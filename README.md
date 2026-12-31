# Greenlight

Self-hosted feature flags for Elixir & Phoenix backed by your existing Ecto database + ETS cache, with zero-boilerplate Ecto schema discovery, runtime targeting rules, JSON payloads, audit log + rollback, `async: true` process test overrides, a standalone LiveView dashboard, and a built-in MCP server for AI agents.

Built and used in production at **[OctoCut](https://octocut.com)** (real-time live stream clipping & broadcast sponsor recaps).

## Highlights

- **Ecto + ETS + PubSub:** Zero extra infrastructure — persists to Postgres via your existing `Ecto.Repo`, serves flag checks out of ETS, and broadcasts changes across nodes with `Phoenix.PubSub`.
- **Targeting & Rollouts:** Multi-entity overrides (`User`, `Team`, etc. discovered directly from Ecto schemas), reusable segments, attribute rules, sticky percentage rollouts, typed JSON payloads (`Greenlight.evaluate_payload/2`), visual flag groups, and flag prerequisites (`requires: [:parent_flag]`) with boot-time cycle detection.
- **Standalone LiveView Dashboard:** Mountable via `greenlight_dashboard "/flags"` with zero host CSS dependencies, `/` fuzzy command palette, live evaluation telemetry, and full audit history with one-click rollback.
- **Built-In MCP Server (`greenlight_mcp`):** Optional Streamable HTTP MCP endpoint with time-bounded, flag-scoped agent leases (`gl_lease_...`) and browser human-in-the-loop approvals.
- **Developer Ergonomics:** Hot-reloaded flag definitions, `mix greenlight.audit` AST scan for stale/undeclared flags, and process-isolated overrides for `async: true` ExUnit tests.

## Quick Start

1. Add `:greenlight` to your deps and configure it in `config/config.exs`:

```elixir
config :greenlight,
  repo: MyApp.Repo,
  pubsub: MyApp.PubSub,
  flags: MyApp.FeatureFlags,
  entities: [
    user: MyApp.Accounts.User,
    team: MyApp.Teams.Team
  ]
```

Define your flags in a regular Elixir module so Phoenix hot-reloads new flags without restarting the server (inline lists in `flags: [...]` are also supported):

```elixir
defmodule MyApp.FeatureFlags do
  @behaviour Greenlight.Flags

  @impl true
  def flags do
    [
      new_editor: "Enable the redesigned editor",
      entity_tagging_background: [
        description: "Background AI entity extraction pipeline",
        group: :entity_tagging
      ],
      entity_tagging: [
        description: "Studio Entity Packs UI",
        group: :entity_tagging,
        requires: [:entity_tagging_background]
      ]
    ]
  end
end
```

Flags sharing a common prefix (e.g. `billing_seats`, `billing_invoices`) are automatically grouped in `/admin/flags` even without an explicit `group:`. When `requires:` is declared, Greenlight validates the dependency graph for cycles on boot and short-circuits evaluation to `{false, {:prerequisite_failed, parent_key}}` whenever a prerequisite evaluates to `false` for the same context.

2. Add `Greenlight` to your supervision tree in `application.ex`:

```elixir
children = [
  MyApp.Repo,
  {Phoenix.PubSub, name: MyApp.PubSub},
  Greenlight
]
```

3. Generate a migration calling `Greenlight.Migration.up/0`:

```elixir
defmodule MyApp.Repo.Migrations.CreateGreenlight do
  use Ecto.Migration
  def up, do: Greenlight.Migration.up()
  def down, do: Greenlight.Migration.down()
end
```

4. Mount the standalone LiveView dashboard in `router.ex`:

```elixir
import Greenlight.Web.Router

scope "/admin" do
  pipe_through [:browser, :require_admin]

  greenlight_dashboard "/flags",
    on_mount: [{MyAppWeb.UserAuth, :ensure_admin}],
    back_link: {"Admin", "/admin"}
end
```

5. Check flags anywhere:

```elixir
Greenlight.enabled?(:new_editor, [user, team])
Greenlight.evaluate(:new_editor, user: user, team_id: team.id)
Greenlight.evaluate_payload(:new_editor, user: user)
```

## Optional MCP Server

Mount the Streamable HTTP MCP endpoint behind `Greenlight.Web.MCPAuth` (fails closed by default):

```elixir
pipeline :greenlight_mcp_auth do
  plug Greenlight.Web.MCPAuth,
    token: {Application, :get_env, [:my_app, :greenlight_mcp_token]},
    permissions: [:read, :write]
end

scope "/admin" do
  pipe_through [:greenlight_mcp_auth]

  greenlight_mcp "/flags/mcp",
    permissions: [:read, :write],
    actor: "mcp"
end
```

## Example App

See [`examples/hopin`](examples/hopin) for a complete, zero-Node Phoenix LiveView ride-hailing demo showcasing multi-entity overrides (`Rider` > `City`), segments, attribute rules, sticky percentage rollouts, JSON payloads, live `Greenlight.evaluate_payload/2` inspection, real-time PubSub updates, and the mounted `/admin/flags` dashboard:

```bash
cd examples/hopin
mix setup
mix phx.server
```

## License

MIT — built by [Samrat Man Singh](https://github.com/samrat) at [OctoCut](https://octocut.com).
