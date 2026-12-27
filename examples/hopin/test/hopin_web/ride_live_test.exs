defmodule HopinWeb.RideLiveTest do
  use HopinWeb.ConnCase, async: true

  alias Hopin.{Accounts, Markets}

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

    %{sf: sf, acme: acme, alice: alice}
  end

  test "renders HopIn ride selector, inspector, and honors async test overrides", %{conn: conn} do
    Greenlight.put_test_override(:autonomous_rides, true)

    Greenlight.put_test_payload(:promo_banner, %{
      "headline" => "Flash Deal",
      "discount_pct" => 20,
      "code" => "GL20"
    })

    Greenlight.put_test_override(:live_eta_v2, true)

    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "HopIn"
    assert html =~ "Acme Corp"
    assert html =~ "Wayfarer Autonomous"
    assert html =~ "Flash Deal"
    assert html =~ "GL20"
    assert html =~ "Live ETA v2"
    assert has_element?(view, "[data-testid='tier-autonomous']")
    assert has_element?(view, "[data-testid='flag-inspector']")

    # Book a ride
    view |> element("[data-testid='tier-autonomous']") |> render_click()
    view |> element("[data-testid='book-btn']") |> render_click()

    assert has_element?(view, "[data-testid='active-trip']")
    assert render(view) =~ "Wayfarer OS v4.2"
  end

  test "reacts live to scoped company and global PubSub updates", %{conn: conn, acme: acme} do
    {:ok, view, _html} = live(conn, ~p"/")

    refute has_element?(view, "[data-testid='tier-autonomous']")

    # Company override notifies Alice's subscribed LiveView
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :company, acme.id, true)
    assert has_element?(view, "[data-testid='tier-autonomous']")

    # Switching to Personal (no company) removes company override effect
    view
    |> element("#company-switcher-form")
    |> render_change(%{"company_id" => ""})

    refute has_element?(view, "[data-testid='tier-autonomous']")

    # Global toggle updates live
    {:ok, _} = Greenlight.set_global(:autonomous_rides, true)
    assert has_element?(view, "[data-testid='tier-autonomous']")
  end

  test "mounts the Greenlight admin dashboard at /admin/flags", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/admin/flags")

    assert html =~ "HopIn · Greenlight"
    assert html =~ "autonomous_rides"
    assert html =~ "Companies"
  end
end
