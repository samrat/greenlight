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

  test "reacts live to scoped company and global PubSub updates", %{
    conn: conn,
    acme: acme,
    sf: sf
  } do
    {:ok, solo} =
      Accounts.create_rider(%{
        name: "Zoe Patel",
        email: "zoe@example.com",
        tier: "standard",
        company_id: nil,
        home_city_id: sf.id
      })

    {:ok, view, _html} = live(conn, ~p"/")

    refute has_element?(view, "[data-testid='tier-autonomous']")

    # Company override notifies Alice's subscribed LiveView
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :company, acme.id, true)
    assert has_element?(view, "[data-testid='tier-autonomous']")

    # Switching to a rider outside Acme Corp removes company override effect
    view
    |> element("#rider-switcher-form")
    |> render_change(%{"rider_id" => solo.id})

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

  test "asks for confirmation before toggling a flag globally in the dashboard", %{
    conn: conn,
    acme: acme
  } do
    {:ok, view, _html} = live(conn, ~p"/admin/flags?tab=flags&flag=autonomous_rides")

    refute Greenlight.enabled?(:autonomous_rides)
    refute has_element?(view, "#gl-confirm-modal")

    # Clicking the detail global toggle opens confirmation without changing the flag
    view |> element("#detail-global-toggle") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    assert render(view) =~ "Enable"
    assert render(view) =~ ":autonomous_rides"
    refute Greenlight.enabled?(:autonomous_rides)

    # Canceling closes the modal and leaves the flag disabled
    view |> element("#cancel-confirm-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    refute Greenlight.enabled?(:autonomous_rides)

    # Clicking the sidebar quick-toggle also asks for confirmation, and confirming enables it
    view |> element("#quick-toggle-autonomous_rides") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    refute Greenlight.enabled?(:autonomous_rides)

    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert Greenlight.enabled?(:autonomous_rides)

    # Add an override and toggle OFF globally to verify targeting fallback notice in modal
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :company, acme.id, true)
    view |> element("#detail-global-toggle") |> render_click()

    html = render(view)
    assert has_element?(view, "#gl-confirm-modal")
    assert html =~ "Disable"
    assert html =~ "1 override"
    assert Greenlight.enabled?(:autonomous_rides)

    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    refute Greenlight.enabled?(:autonomous_rides)
  end

  test "asks for confirmation for rollback, payload clear, stats reset, deletes, and MCP revoke",
       %{conn: conn} do
    # 1. Clear payload + Audit rollback + Reset stats on :autonomous_rides
    {:ok, _} = Greenlight.set_payload(:autonomous_rides, %{"mode" => "lidar"}, actor: "test")
    {:ok, _} = Greenlight.set_global(:autonomous_rides, true, actor: "test")

    {:ok, view, _html} =
      live(conn, ~p"/admin/flags?tab=flags&flag=autonomous_rides&section=payload")

    # Clear payload: cancel leaves payload intact, confirm clears it
    view |> element("#clear-payload-btn") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    assert render(view) =~ "Clear default payload"
    view |> element("#cancel-confirm-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert Greenlight.payload(:autonomous_rides) == %{"mode" => "lidar"}

    view |> element("#clear-payload-btn") |> render_click()
    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert is_nil(Greenlight.payload(:autonomous_rides))

    # Audit rollback: cancel leaves flag enabled, confirm rolls back global toggle
    {:ok, view, _html} =
      live(conn, ~p"/admin/flags?tab=flags&flag=autonomous_rides&section=history")

    [latest | _] = Greenlight.list_audit_logs(flag: :autonomous_rides, limit: 5)
    assert latest.can_rollback?

    view |> element("#rollback-audit-#{latest.id}") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    assert render(view) =~ "Roll back"
    view |> element("#cancel-confirm-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert is_nil(Greenlight.payload(:autonomous_rides))

    view |> element("#rollback-audit-#{latest.id}") |> render_click()
    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert Greenlight.payload(:autonomous_rides) == %{"mode" => "lidar"}

    # Reset stats: cancel then confirm
    view |> element("#reset-stats-btn") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    assert render(view) =~ "Reset eval stats"
    view |> element("#cancel-confirm-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")

    view |> element("#reset-stats-btn") |> render_click()
    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert render(view) =~ "Reset evaluation stats for :autonomous_rides"

    # 2. Delete custom flag
    {:ok, _} = Greenlight.create_flag(%{key: "temp_confirm_flag", description: "Temp"})
    {:ok, view, _html} = live(conn, ~p"/admin/flags?tab=flags&flag=temp_confirm_flag")

    view |> element("#delete-flag-btn") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    assert render(view) =~ "Delete flag"
    view |> element("#cancel-confirm-btn") |> render_click()
    assert Enum.any?(Greenlight.list_flags(), &(&1.key == "temp_confirm_flag"))

    view |> element("#delete-flag-btn") |> render_click()
    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    refute Enum.any?(Greenlight.list_flags(), &(&1.key == "temp_confirm_flag"))

    # 3. Delete segment (attached to a flag)
    {:ok, _} =
      Greenlight.create_segment(%{key: "temp_confirm_seg", name: "Temp Seg", description: ""})

    {:ok, _} = Greenlight.attach_segment(:autonomous_rides, "temp_confirm_seg")
    {:ok, view, _html} = live(conn, ~p"/admin/flags?tab=segments&segment=temp_confirm_seg")

    view |> element("#delete-segment-btn") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    html = render(view)
    assert html =~ "Delete segment"
    assert html =~ "detach it from 1 flag"
    view |> element("#cancel-confirm-btn") |> render_click()
    assert Enum.any?(Greenlight.list_segments(), &(&1.key == "temp_confirm_seg"))

    view |> element("#delete-segment-btn") |> render_click()
    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    refute Enum.any?(Greenlight.list_segments(), &(&1.key == "temp_confirm_seg"))

    # 4. Revoke MCP lease stacked over MCP modal
    {:ok, tok, _raw} = Greenlight.create_mcp_token(%{label: "Temp Lease", permissions: ["read"]})
    {:ok, view, _html} = live(conn, ~p"/admin/flags")

    view |> element("#open-mcp-btn") |> render_click()
    assert has_element?(view, "#gl-mcp-modal")

    view |> element("#revoke-mcp-token-#{tok.id}") |> render_click()
    assert has_element?(view, "#gl-confirm-modal")
    assert has_element?(view, "#gl-mcp-modal")
    assert render(view) =~ "Revoke MCP lease"

    # Cancel keeps MCP modal open and lease active
    view |> element("#cancel-confirm-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert has_element?(view, "#gl-mcp-modal")
    assert Enum.find(Greenlight.list_mcp_tokens(), &(&1.id == tok.id)).status == :active

    # Confirm revokes lease and keeps MCP modal open
    view |> element("#revoke-mcp-token-#{tok.id}") |> render_click()
    view |> element("#confirm-action-btn") |> render_click()
    refute has_element?(view, "#gl-confirm-modal")
    assert has_element?(view, "#gl-mcp-modal")
    assert Enum.find(Greenlight.list_mcp_tokens(), &(&1.id == tok.id)).status == :revoked
  end

  test "shows human-readable entity diffs for override edits and rollback preview", %{
    conn: conn,
    alice: alice,
    sf: sf
  } do
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :city, sf.id, true, actor: "test")
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :rider, alice.id, false, actor: "test")
    # Flip Alice's existing override from OFF -> ON (override count stays 2 -> 2)
    {:ok, _} = Greenlight.set_override(:autonomous_rides, :rider, alice.id, true, actor: "test")
    # Update SF override payload from null -> {"blah":true}
    {:ok, _} =
      Greenlight.set_override(:autonomous_rides, :city, sf.id, true,
        payload: %{"blah" => true},
        actor: "test"
      )

    {:ok, view, html} =
      live(conn, ~p"/admin/flags?tab=flags&flag=autonomous_rides&section=history")

    refute html =~ "overrides: 2 → 2"
    assert html =~ "override city San Francisco payload:"
    assert html =~ ~s(<span class="gl-diff-old">null</span>)
    assert html =~ ~s(<span class="gl-diff-new">{&quot;blah&quot;:true}</span>)
    assert html =~ "override rider alice@hopin.dev:"
    assert html =~ ~s(<span class="gl-diff-old">OFF</span>)
    assert html =~ ~s(<span class="gl-diff-new">ON</span>)
    assert html =~ "gl-diff-add"
    assert html =~ "+override city San Francisco: ON"

    [latest, older | _] = Greenlight.list_audit_logs(flag: :autonomous_rides, limit: 5)
    assert latest.diff == [~s(override city San Francisco payload: null → {"blah":true})]

    # Latest entry shows "Undo", older entries show "Undo to here"
    assert has_element?(view, "#rollback-audit-#{latest.id}", "Undo")
    assert has_element?(view, "#rollback-audit-#{older.id}", "Undo to here")

    # Rollback preview modal on latest entry shows the reverse diff with diff colors
    view |> element("#rollback-audit-#{latest.id}") |> render_click()
    modal_html = render(view)
    assert has_element?(view, "#gl-confirm-modal")
    assert modal_html =~ ~s(<span class="gl-diff-old">{&quot;blah&quot;:true}</span>)
    assert modal_html =~ ~s(<span class="gl-diff-new">null</span>)
    view |> element("#cancel-confirm-btn") |> render_click()

    # Clicking Restore before on an older entry warns about reverting newer changes
    view |> element("#rollback-audit-#{older.id}") |> render_click()
    older_modal = render(view)
    assert has_element?(view, "#gl-confirm-modal")
    assert older_modal =~ "also reverting 1 newer change"
    assert older_modal =~ "Restore snapshot"
  end
end
