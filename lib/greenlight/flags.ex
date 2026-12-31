defmodule Greenlight.Flags do
  @moduledoc """
  Optional behaviour for declaring registered feature flags in a regular Elixir
  module under `lib/` so Phoenix's code reloader picks up new or updated flags
  immediately without restarting the server.

  Configure it once in `config/config.exs`:

      config :greenlight,
        flags: MyApp.FeatureFlags

  Then define `flags/0` returning the same list format accepted by inline config:

      defmodule MyApp.FeatureFlags do
        @behaviour Greenlight.Flags

        @impl true
        def flags do
          [
            new_editor: "Enable the redesigned editor",
            beta_exports: [description: "New export pipeline", default: false, payload: %{version: 2}],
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

  Supported options per flag:
    * `:description` — Human-readable description shown in `/admin/flags`
    * `:default` — Boolean default when no DB record exists (default `false`)
    * `:payload` — Optional default JSON-compatible payload returned by `Greenlight.payload/3`
    * `:group` — Optional visual group tag (atom or string) for stacking related flags in `/admin/flags`
    * `:requires` — Optional prerequisite flag key or list of flag keys that must also evaluate to `true` for the same context
  """

  @type flag_key :: atom() | String.t()
  @type flag_definition ::
          flag_key()
          | {flag_key(), String.t()}
          | {flag_key(), keyword() | map()}

  @callback flags() :: [flag_definition()]
end
