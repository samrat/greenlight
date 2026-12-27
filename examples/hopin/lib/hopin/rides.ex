defmodule Hopin.Rides do
  @moduledoc """
  Ride tier definitions, flag-aware quote calculation, and simulated dispatch.
  """

  alias Hopin.Accounts.Rider
  alias Hopin.Markets.City

  @base_tiers [
    %{
      id: "go",
      name: "HopIn Go",
      tagline: "Everyday affordable rides",
      seats: 4,
      multiplier: 1.0,
      eta_offset: 0,
      badge: nil,
      driver: %{name: "Marcus R.", rating: 4.94, vehicle: "Toyota Prius · Silver", plate: "7KLP209"},
      autonomous?: false
    },
    %{
      id: "comfort",
      name: "HopIn Comfort",
      tagline: "Newer cars with extra legroom",
      seats: 4,
      multiplier: 1.32,
      eta_offset: 2,
      badge: "Popular",
      driver: %{name: "Elena V.", rating: 4.98, vehicle: "Hyundai Ioniq 6 · Pearl", plate: "8EVX412"},
      autonomous?: false
    },
    %{
      id: "black",
      name: "HopIn Black",
      tagline: "Executive sedans & top-rated pros",
      seats: 4,
      multiplier: 1.95,
      eta_offset: 3,
      badge: "Luxury",
      driver: %{name: "Devon K.", rating: 4.99, vehicle: "Mercedes EQE · Obsidian", plate: "BLK908"},
      autonomous?: false
    }
  ]

  @autonomous_tier %{
    id: "autonomous",
    name: "Wayfarer Autonomous",
    tagline: "All-electric driverless Jaguar I-PACE · 360° LiDAR",
    seats: 4,
    multiplier: 1.18,
    eta_offset: 1,
    badge: "Driverless",
    driver: %{
      name: "Wayfarer OS v4.2",
      rating: 5.0,
      vehicle: "Jaguar I-PACE EV · LiDAR Pod #42",
      plate: "AV-042"
    },
    autonomous?: true
  }

  @doc """
  Evaluates all HopIn flags for the active `%Rider{}`, optional `%Company{}`, and `%City{}` context.

  Returns a map of flag evaluations (`%{flag_key => %{enabled: bool, payload: term, reason: term, reason_label: string}}`)
  so the UI can both gate features and inspect *why* each flag evaluated as it did.
  """
  def evaluate_flags(%Rider{} = rider, company, %City{} = city, opts \\ []) do
    ctx = Enum.reject([rider, company, city], &is_nil/1) ++ opts

    # Explicit literal calls let `mix greenlight.audit` statically track every flag call site.
    %{
      autonomous_rides:
        build_eval(:autonomous_rides, Greenlight.evaluate_payload(:autonomous_rides, ctx)),
      surge_pricing:
        build_eval(:surge_pricing, Greenlight.evaluate_payload(:surge_pricing, ctx)),
      priority_pickup:
        build_eval(:priority_pickup, Greenlight.evaluate_payload(:priority_pickup, ctx)),
      live_eta_v2:
        build_eval(:live_eta_v2, Greenlight.evaluate_payload(:live_eta_v2, ctx)),
      split_fare:
        build_eval(:split_fare, Greenlight.evaluate_payload(:split_fare, ctx)),
      promo_banner:
        build_eval(:promo_banner, Greenlight.evaluate_payload(:promo_banner, ctx))
    }
  end

  defp build_eval(key, {enabled, payload, reason}) do
    %{
      key: key,
      enabled: enabled,
      payload: payload,
      reason: reason,
      reason_label: Greenlight.format_reason(reason)
    }
  end

  @doc """
  Builds available ride quotes for a city, route, and evaluated flag map.
  """
  def quote_rides(%City{} = city, route, flags, opts \\ []) do
    priority? = Keyword.get(opts, :priority?, false) and flags.priority_pickup.enabled
    split_count = if flags.split_fare.enabled, do: max(1, Keyword.get(opts, :split_count, 1)), else: 1

    tiers =
      if flags.autonomous_rides.enabled do
        [@autonomous_tier | @base_tiers]
      else
        @base_tiers
      end

    surge_multiplier = parse_surge_multiplier(flags.surge_pricing)
    promo_discount_pct = parse_promo_discount(flags.promo_banner)
    priority_fee_cents = if priority?, do: 350, else: 0

    Enum.map(tiers, fn tier ->
      raw_subtotal =
        round((city.base_fare_cents + route.distance_km * city.per_km_cents) * tier.multiplier)

      surged_cents = round(raw_subtotal * surge_multiplier)
      discount_cents = round(surged_cents * (promo_discount_pct / 100.0))
      total_cents = max(300, surged_cents - discount_cents + priority_fee_cents)
      per_person_cents = round(total_cents / split_count)

      base_eta = max(2, 4 + tier.eta_offset - if(priority?, do: 2, else: 0))

      Map.merge(tier, %{
        eta_min: base_eta,
        trip_min: route.base_minutes,
        subtotal_cents: raw_subtotal,
        surged_cents: surged_cents,
        discount_cents: discount_cents,
        priority_fee_cents: priority_fee_cents,
        total_cents: total_cents,
        per_person_cents: per_person_cents,
        split_count: split_count,
        surge_multiplier: surge_multiplier,
        promo_discount_pct: promo_discount_pct
      })
    end)
  end

  def format_money(cents, "¥") when is_integer(cents) do
    # Display approximate Yen nicely without decimals
    yen = round(cents * 1.5)
    "¥#{format_thousands(yen)}"
  end

  def format_money(cents, symbol) when is_integer(cents) do
    dollars = div(cents, 100)
    rem_cents = rem(abs(cents), 100) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{symbol}#{dollars}.#{rem_cents}"
  end

  defp format_thousands(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map(&Enum.reverse/1)
    |> Enum.reverse()
    |> Enum.map_join(",", &Enum.join/1)
  end

  defp parse_surge_multiplier(%{enabled: true, payload: %{} = payload}) do
    mult = parse_number(payload["multiplier"], 1.4)
    cap = parse_number(payload["cap"], 3.0)
    min(max(mult, 1.0), max(cap, 1.0))
  end

  defp parse_surge_multiplier(%{enabled: true}), do: 1.4
  defp parse_surge_multiplier(_), do: 1.0

  defp parse_promo_discount(%{enabled: true, payload: %{} = payload}) do
    payload["discount_pct"]
    |> parse_number(0)
    |> max(0)
    |> min(80)
  end

  defp parse_promo_discount(_), do: 0

  defp parse_number(val, _default) when is_number(val), do: val

  defp parse_number(val, default) when is_binary(val) do
    case Float.parse(val) do
      {n, _} -> n
      :error -> default
    end
  end

  defp parse_number(_, default), do: default
end
