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
            beta_exports: [description: "New export pipeline", default: false, payload: %{version: 2}]
          ]
        end
      end
  """

  @type flag_key :: atom() | String.t()
  @type flag_definition ::
          flag_key()
          | {flag_key(), String.t()}
          | {flag_key(), keyword() | map()}

  @callback flags() :: [flag_definition()]
end
