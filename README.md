# Greenlight

Self-hosted feature flags for Elixir & Phoenix backed by your existing Ecto database + ETS cache, with zero-boilerplate Ecto schema discovery, runtime targeting rules, `async: true` process test overrides, and a standalone mountable LiveView dashboard.

## Quick Start

1. Add `:greenlight` to your deps and configure it in `config/config.exs`:

```elixir
config :greenlight,
  repo: MyApp.Repo,
  pubsub: MyApp.PubSub,
  flags: [
    new_editor: "Enable the redesigned editor"
  ],
  entities: [
    user: MyApp.Accounts.User,
    team: MyApp.Teams.Team
  ]
```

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
```
