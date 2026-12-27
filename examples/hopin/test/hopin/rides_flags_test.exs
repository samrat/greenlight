defmodule Hopin.RidesFlagsTest do
  use Hopin.DataCase, async: true

  alias Hopin.{Accounts, Markets, Rides}

  setup do
    {:ok, sf} =
      Markets.create_city(%{
        name: "San Francisco",
        slug: "sf",
        tier: "flagship",
        status: "active",
        region: "us_west",
        currency_symbol: "$",
        base_fare_cents: 450,
        per_km_cents: 195
      })

    {:ok, nyc} =
      Markets.create_city(%{
        name: "New York",
        slug: "nyc",
        tier: "flagship",
        status: "active",
        region: "us_east",
        currency_symbol: "$",
        base_fare_cents: 525,
        per_km_cents: 225
      })

    {:ok, acme} =
      Accounts.create_company(%{
        name: "Acme Corp",
        slug: "acme",
        plan: "enterprise",
        status: "active"
      })

    {:ok, alice} =
      Accounts.create_rider(%{
        name: "Alice Chen",
        email: "alice@hopin.dev",
        tier: "platinum",
        company_id: acme.id,
        home_city_id: sf.id
      })

    {:ok, david} =
      Accounts.create_rider(%{
        name: "David Okafor",
        email: "david@example.com",
        tier: "standard",
        company_id: acme.id,
        home_city_id: sf.id
      })

    %{sf: sf, nyc: nyc, acme: acme, alice: alice, david: david}
  end

  test "3-level precedence: rider > company > city", %{
    sf: sf,
    acme: acme,
    alice: alice,
    david: david
  } do
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :city, sf.id, true)
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :company, acme.id, false)
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :rider, alice.id, true)

    # Alice has Rider Allow -> beats Company Deny and City Allow
    assert {true, {:override, "rider"}} =
             Greenlight.evaluate(:autonomous_rides, [alice, acme, sf])

    # David has no rider override -> inherits Company Deny over City Allow
    assert {false, {:override, "company"}} =
             Greenlight.evaluate(:autonomous_rides, [david, acme, sf])

    # Without a company (personal ride) -> falls through to City Allow
    assert {true, {:override, "city"}} =
             Greenlight.evaluate(:autonomous_rides, [david, sf])

    # Override list order is stable (precedence + label) and does not jump when toggled
    before_order =
      Greenlight.get_flag(:autonomous_rides).overrides
      |> Enum.map(&{&1.entity_type, &1.entity_id})

    assert before_order == [{"rider", alice.id}, {"company", acme.id}, {"city", sf.id}]

    {:ok, _} = Greenlight.set_override(:autonomous_rides, :city, sf.id, false)

    after_order =
      Greenlight.get_flag(:autonomous_rides).overrides
      |> Enum.map(&{&1.entity_type, &1.entity_id})

    assert after_order == before_order
  end

  test "scoped Greenlight.watch/1 diffs topics and only delivers relevant updates", %{
    sf: sf,
    nyc: nyc,
    acme: acme,
    alice: alice,
    david: david
  } do
    :ok = Greenlight.watch([alice, acme, sf])

    # Overriding a different rider or different city should NOT notify Alice's subscriber
    {:ok, _} = Greenlight.set_override(:scoped_rider_probe, :rider, david.id, false)
    {:ok, _} = Greenlight.set_override(:scoped_city_probe, :city, nyc.id, true)
    refute_receive {:greenlight_updated, "scoped_rider_probe"}, 50
    refute_receive {:greenlight_updated, "scoped_city_probe"}, 50

    # Overriding Alice's company DOES notify
    {:ok, _} = Greenlight.set_override(:scoped_company_probe, :company, acme.id, false)
    assert_receive {:greenlight_updated, "scoped_company_probe"}

    # Switching watched entities automatically unsubscribes removed entities (acme, sf) and ignores nil
    :ok = Greenlight.watch([david, nil, nyc])

    {:ok, _} = Greenlight.set_override(:scoped_old_company, :company, acme.id, true)
    refute_receive {:greenlight_updated, "scoped_old_company"}, 50

    {:ok, _} = Greenlight.set_override(:scoped_new_city, :city, nyc.id, false)
    assert_receive {:greenlight_updated, "scoped_new_city"}

    # Global toggle still notifies
    {:ok, _} = Greenlight.set_global(:scoped_global_probe, true)
    assert_receive {:greenlight_updated, "scoped_global_probe"}

    :ok = Greenlight.unwatch()
  end

  test "attribute targeting rule matches gold/platinum riders only", %{
    sf: sf,
    acme: acme,
    alice: alice,
    david: david
  } do
    {:ok, _} =
      Greenlight.add_rule(:priority_pickup, %{
        field: "rider.tier",
        op: "in",
        value: "gold,platinum"
      })

    assert {true, {:rule, %{"field" => "rider.tier"}}} =
             Greenlight.evaluate(:priority_pickup, [alice, acme, sf])

    assert {false, :default} = Greenlight.evaluate(:priority_pickup, [david, acme, sf])
  end

  test "city override JSON payload overrides default flag payload", %{
    nyc: nyc,
    acme: acme,
    alice: alice
  } do
    {:ok, _} =
      Greenlight.set_override(:surge_pricing, :city, nyc.id, true,
        payload: %{"multiplier" => 1.8, "cap" => 2.5, "label" => "Midtown Rush · 1.8×"}
      )

    assert {true, %{"multiplier" => 1.8, "label" => "Midtown Rush · 1.8×"}, {:override, "city"}} =
             Greenlight.evaluate_payload(:surge_pricing, [alice, acme, nyc])
  end

  test "async-safe process test overrides and payloads drive quote calculation", %{
    sf: sf,
    acme: acme,
    david: david
  } do
    Greenlight.put_test_override(:autonomous_rides, true)

    Greenlight.put_test_payload(:promo_banner, %{
      "headline" => "Test Promo",
      "discount_pct" => 50,
      "code" => "HALF"
    })

    Greenlight.put_test_override(:surge_pricing, false)

    flags = Rides.evaluate_flags(david, acme, sf, track: false)
    route = hd(Markets.routes_for_city(sf))
    quotes = Rides.quote_rides(sf, route, flags)

    assert flags.autonomous_rides.enabled == true
    assert flags.autonomous_rides.reason == :test_override
    assert Enum.any?(quotes, &(&1.id == "autonomous"))

    go_quote = Enum.find(quotes, &(&1.id == "go"))
    assert go_quote.promo_discount_pct == 50
    assert go_quote.discount_cents > 0
  end
end
