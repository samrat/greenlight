defmodule Hopin.FeatureFlags do
  @moduledoc """
  Registered feature flags for HopIn.

  Declared as a regular Elixir module implementing `Greenlight.Flags` so Phoenix
  code reloading picks up newly added flags immediately without restarting.
  """

  @behaviour Greenlight.Flags

  @impl true
  def flags do
    [
      # Auto-grouped under "Autonomous" by shared `autonomous_` prefix + prerequisite link
      autonomous_rides:
        "Show the driverless Wayfarer Autonomous robotaxi option in the ride selector",
      autonomous_cabin_audio: [
        description: "In-cabin Wayfarer audio & climate controls during autonomous trips",
        default: true,
        requires: [:autonomous_rides]
      ],

      # Explicitly grouped under "Dispatch"
      priority_pickup: [
        description: "Unlock 2-minute guaranteed express curbside pickup for eligible riders",
        group: :dispatch
      ],
      live_eta_v2: [
        description: "Next-gen traffic-aware live ETA telemetry and animated route breakdown",
        group: :dispatch
      ],

      # Explicitly grouped under "Pricing"
      surge_pricing: [
        description: "Dynamic demand surge multiplier & fare cap (uses JSON payload)",
        group: :pricing,
        default: false,
        payload: %{
          "multiplier" => 1.4,
          "cap" => 2.0,
          "label" => "High demand · 1.4×"
        }
      ],
      split_fare: [
        description: "Allow splitting trip fares with up to 4 fellow riders before booking",
        group: :pricing,
        default: true
      ],
      promo_banner: [
        description: "Top-of-app promotional discount banner & automatic fare discount (JSON payload)",
        group: :pricing,
        default: false,
        payload: %{
          "headline" => "Weekend Greenlight Promo",
          "discount_pct" => 15,
          "code" => "HOP15"
        }
      ]
    ]
  end
end
