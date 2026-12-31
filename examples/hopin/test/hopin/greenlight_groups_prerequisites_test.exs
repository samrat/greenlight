defmodule Hopin.GreenlightGroupsPrerequisitesTest do
  use HopinWeb.ConnCase, async: false

  alias Hopin.{Accounts, Markets}

  setup do
    original_flags = Application.get_env(:greenlight, :flags)

    on_exit(fn ->
      Application.put_env(:greenlight, :flags, original_flags)
      Greenlight.Cache.invalidate(:all)
      Greenlight.clear_test_overrides()
    end)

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

    {:ok, globex} =
      Accounts.create_company(%{
        name: "Globex",
        slug: "globex",
        plan: "starter",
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

    %{sf: sf, acme: acme, globex: globex, alice: alice}
  end

  defp put_flags(flags) do
    Application.put_env(:greenlight, :flags, flags)
    Greenlight.Cache.invalidate(:all)
  end

  describe "cycle detection" do
    test "detects self-dependencies, direct cycles, and transitive cycles" do
      put_flags(a: [requires: [:a]])
      assert {:error, {:cycle, ["a", "a"]}} = Greenlight.Config.validate_prerequisites()

      assert_raise ArgumentError, ~r/Circular Greenlight flag prerequisite detected: :a -> :a/, fn ->
        Greenlight.validate_flags!()
      end

      put_flags(
        a: [requires: [:b]],
        b: [requires: [:a]]
      )

      assert {:error, {:cycle, ["a", "b", "a"]}} = Greenlight.Config.validate_prerequisites()

      put_flags(
        root: [requires: [:a]],
        a: [requires: [:b]],
        b: [requires: [:c]],
        c: [requires: [:a]]
      )

      assert {:error, {:cycle, ["a", "b", "c", "a"]}} = Greenlight.Config.validate_prerequisites()

      # Boot-time validation in Cache.init/1 raises immediately on circular dependencies
      assert_raise ArgumentError, ~r/Circular Greenlight flag prerequisite detected/, fn ->
        Greenlight.Cache.init([])
      end
    end

    test "allows diamond DAGs and references to unregistered flags" do
      put_flags(
        leaf: [requires: [:branch_a, :branch_b]],
        branch_a: [requires: [:shared_root]],
        branch_b: [requires: [:shared_root, :unregistered_external]],
        shared_root: "Shared root"
      )

      assert :ok == Greenlight.Config.validate_prerequisites()
      assert :ok == Greenlight.validate_flags!()
    end

    test "runtime evaluation fails closed without infinite recursion if a cycle is hot-reloaded" do
      put_flags(
        loop_a: [requires: [:loop_b], default: true],
        loop_b: [requires: [:loop_a], default: true]
      )

      assert {false, nil, {:prerequisite_failed, "loop_b"}} =
               Greenlight.evaluate_payload(:loop_a, track: false)
    end
  end

  describe "prerequisite evaluation" do
    test "enforces parent kill switch, context scoping, payloads, and stats isolation", %{
      acme: acme,
      globex: globex,
      alice: alice,
      sf: sf
    } do
      put_flags(
        entity_tagging_background: [
          description: "Background AI entity extraction pipeline",
          group: :entity_tagging
        ],
        entity_tagging: [
          description: "Studio Entity Packs UI",
          group: :entity_tagging,
          requires: [:entity_tagging_background],
          payload: %{"panel" => "v1"}
        ]
      )

      Greenlight.reset_stats(:all)

      # Even when child is globally ON and explicitly allowed for Acme, OFF parent blocks it
      {:ok, _} = Greenlight.set_global(:entity_tagging, true)
      {:ok, _} = Greenlight.set_override(:entity_tagging, :company, acme.id, true)

      assert {false, nil, {:prerequisite_failed, "entity_tagging_background"}} =
               Greenlight.evaluate_payload(:entity_tagging, [alice, acme, sf])

      assert Greenlight.enabled?(:entity_tagging, [alice, acme, sf]) == false
      assert Greenlight.payload(:entity_tagging, [alice, acme, sf], :fallback) == :fallback

      assert Greenlight.format_reason({:prerequisite_failed, "entity_tagging_background"}) ==
               "Requires :entity_tagging_background"

      # Evaluating the child must NOT inflate the parent's evaluation stats
      assert Greenlight.stats(:entity_tagging).total == 3
      assert Greenlight.stats(:entity_tagging).false_count == 3
      assert Greenlight.stats(:entity_tagging_background).total == 0

      # Enabling parent for Acme only unlocks child for Acme, not Globex
      {:ok, _} = Greenlight.set_override(:entity_tagging_background, :company, acme.id, true)

      assert {true, %{"panel" => "v1"}, {:override, "company"}} =
               Greenlight.evaluate_payload(:entity_tagging, [alice, acme, sf])

      assert {false, nil, {:prerequisite_failed, "entity_tagging_background"}} =
               Greenlight.evaluate_payload(:entity_tagging, [globex, sf])

      # Turning parent OFF for Acme immediately kills child for Acme again
      {:ok, _} = Greenlight.set_override(:entity_tagging_background, :company, acme.id, false)
      assert Greenlight.enabled?(:entity_tagging, [alice, acme, sf]) == false
    end

    test "supports multi-prerequisite and transitive chains", %{acme: acme} do
      put_flags(
        stage_1: "Stage 1",
        stage_2: [description: "Stage 2", requires: [:stage_1]],
        stage_3: [description: "Stage 3", requires: [:stage_2, :extra_gate]],
        extra_gate: "Extra gate"
      )

      {:ok, _} = Greenlight.set_global(:stage_2, true)
      {:ok, _} = Greenlight.set_global(:stage_3, true)

      # stage_1 is OFF -> stage_2 fails on stage_1 -> stage_3 fails on stage_2
      assert {false, {:prerequisite_failed, "stage_1"}} = Greenlight.evaluate(:stage_2, [acme])
      assert {false, {:prerequisite_failed, "stage_2"}} = Greenlight.evaluate(:stage_3, [acme])

      # Turn stage_1 ON -> stage_2 passes, stage_3 now fails on extra_gate
      {:ok, _} = Greenlight.set_global(:stage_1, true)
      assert {true, :global} = Greenlight.evaluate(:stage_2, [acme])
      assert {false, {:prerequisite_failed, "extra_gate"}} = Greenlight.evaluate(:stage_3, [acme])

      # Turn extra_gate ON -> stage_3 passes
      {:ok, _} = Greenlight.set_global(:extra_gate, true)
      assert {true, :global} = Greenlight.evaluate(:stage_3, [acme])
    end

    test "test overrides work cleanly on both child and parent flags" do
      put_flags(
        parent_flag: "Parent",
        child_flag: [description: "Child", requires: [:parent_flag]]
      )

      {:ok, _} = Greenlight.set_global(:child_flag, true)

      # Direct test override on child wins even while parent is OFF
      Greenlight.put_test_override(:child_flag, true)
      assert {true, :test_override} = Greenlight.evaluate(:child_flag)
      Greenlight.clear_test_overrides()

      # Test override on parent satisfies prerequisite
      Greenlight.put_test_override(:parent_flag, true)
      assert {true, :global} = Greenlight.evaluate(:child_flag)

      # Test override OFF on parent blocks globally-ON child
      {:ok, _} = Greenlight.set_global(:parent_flag, true)
      Greenlight.put_test_override(:parent_flag, false)
      assert {false, {:prerequisite_failed, "parent_flag"}} = Greenlight.evaluate(:child_flag)
    end

    test "flag-scoped subscribe also subscribes to transitive prerequisite flag topics" do
      put_flags(
        root_pipeline: "Root",
        entity_tagging_background: [description: "BG", requires: [:root_pipeline]],
        entity_tagging: [description: "UI", requires: [:entity_tagging_background]]
      )

      :ok = Greenlight.subscribe(flags: [:entity_tagging])

      {:ok, _} = Greenlight.set_global(:root_pipeline, true)
      assert_receive {:greenlight_updated, "root_pipeline"}

      {:ok, _} = Greenlight.set_global(:entity_tagging_background, true)
      assert_receive {:greenlight_updated, "entity_tagging_background"}

      :ok = Greenlight.unsubscribe(flags: [:entity_tagging])
    end
  end

  describe "visual grouping" do
    test "groups explicit tags, auto-groups shared prefixes, and orders parents before children" do
      put_flags(
        entity_tagging: [
          description: "Studio Entity Packs UI",
          group: :entity_tagging,
          requires: [:entity_tagging_background]
        ],
        entity_tagging_background: [
          description: "Background pipeline"
        ],
        billing_seats: "Seat billing",
        billing_invoices: "Invoice downloads",
        dark_mode: "Dark theme"
      )

      sections = Greenlight.list_flags() |> Greenlight.group_flags()

      assert Enum.map(sections, &{&1.id, &1.label}) == [
               {"billing", "Billing"},
               {"entity_tagging", "Entity Tagging"},
               {"__other__", "Other"}
             ]

      billing = Enum.find(sections, &(&1.id == "billing"))
      assert Enum.map(billing.flags, & &1.key) == ["billing_invoices", "billing_seats"]

      # Parent (entity_tagging_background) comes before child (entity_tagging)
      entity_tagging = Enum.find(sections, &(&1.id == "entity_tagging"))

      assert Enum.map(entity_tagging.flags, & &1.key) == [
               "entity_tagging_background",
               "entity_tagging"
             ]

      other = Enum.find(sections, &(&1.id == "__other__"))
      assert Enum.map(other.flags, & &1.key) == ["dark_mode"]
    end

    test "renders flat list without headers when no flags share prefixes or explicit groups" do
      put_flags(
        alpha_flag: "Alpha",
        beta_flag: "Beta",
        gamma_flag: "Gamma"
      )

      sections = Greenlight.list_flags() |> Greenlight.group_flags()
      assert [%{id: nil, label: nil, flags: flags}] = sections
      assert Enum.map(flags, & &1.key) == ["alpha_flag", "beta_flag", "gamma_flag"]
    end
  end

  describe "dashboard UI for groups and prerequisites" do
    test "renders grouped sidebar, collapsible groups, prerequisite badges, warnings, and simulator reason",
         %{conn: conn, acme: acme} do
      put_flags(
        entity_tagging_background: [
          description: "Background AI entity extraction pipeline",
          group: :entity_tagging
        ],
        entity_tagging: [
          description: "Studio Entity Packs UI",
          group: :entity_tagging,
          requires: [:entity_tagging_background]
        ],
        billing_invoices: "Invoice exports",
        billing_seats: "Seat billing",
        dark_mode: "Dark theme"
      )

      {:ok, view, html} = live(conn, ~p"/admin/flags?tab=flags&flag=entity_tagging")

      # Group headers & prerequisite badge render in sidebar and detail header
      assert html =~ "Entity Tagging"
      assert html =~ "Billing"
      assert html =~ "Other"
      assert has_element?(view, "#flag-group-entity_tagging")
      assert has_element?(view, "#flag-group-billing")
      assert has_element?(view, "#flag-group-badge", "Entity Tagging")

      assert has_element?(
               view,
               "#flag-req-badge-entity_tagging-entity_tagging_background",
               "↳ requires :entity_tagging_background"
             )

      assert has_element?(
               view,
               "#detail-req-entity_tagging_background",
               "↳ requires :entity_tagging_background"
             )

      # Collapsing a group hides its flags; filtering auto-expands matching groups; clearing restores
      view |> element("#flag-group-toggle-billing") |> render_click()
      refute has_element?(view, "#flag-row-billing_invoices")

      view |> element("#filter-flags-form") |> render_change(%{"q" => "billing"})
      assert has_element?(view, "#flag-row-billing_invoices")
      refute has_element?(view, "#flag-row-dark_mode")

      view |> element("#filter-flags-form") |> render_change(%{"q" => ""})
      refute has_element?(view, "#flag-row-billing_invoices")
      view |> element("#flag-group-toggle-billing") |> render_click()
      assert has_element?(view, "#flag-row-billing_invoices")

      # Enabling child globally while parent is OFF warns about the OFF prerequisite in modal
      view |> element("#detail-global-toggle") |> render_click()
      modal_html = render(view)
      assert has_element?(view, "#gl-confirm-modal")
      assert modal_html =~ "prerequisite"
      assert modal_html =~ "↳ requires :entity_tagging_background"
      view |> element("#confirm-action-btn") |> render_click()

      # Test simulator shows DISABLED via Requires :entity_tagging_background
      view |> element("#flag-subtab-test") |> render_click()
      assert has_element?(view, "#sim-result-box", "DISABLED")
      assert has_element?(view, "#sim-result-box", "Requires :entity_tagging_background")

      # Clicking the prerequisite pill jumps straight to the parent flag
      view |> element("#detail-req-entity_tagging_background") |> render_click()
      assert has_element?(view, "#detail-dep-entity_tagging", "required by :entity_tagging")

      # Enable parent globally, then click toggle OFF -> modal warns about dependent :entity_tagging
      {:ok, _} = Greenlight.set_global(:entity_tagging_background, true)
      {:ok, view, _html} = live(conn, ~p"/admin/flags?tab=flags&flag=entity_tagging_background")

      view |> element("#detail-global-toggle") |> render_click()
      off_modal_html = render(view)
      assert has_element?(view, "#gl-confirm-modal")
      assert off_modal_html =~ "dependent flags"
      assert off_modal_html =~ ":entity_tagging"
      view |> element("#confirm-action-btn") |> render_click()

      # By Entity matrix shows prerequisite badge & reason
      {:ok, _view, entity_html} =
        live(conn, ~p"/admin/flags?tab=entity&entity_type=company&entity_id=#{acme.id}")

      assert entity_html =~ "↳ requires :entity_tagging_background"
      assert entity_html =~ "Requires :entity_tagging_background"
    end

    test "surfaces blocked ON overrides in search results, active overrides, and toast notice", %{
      conn: conn,
      sf: sf,
      acme: acme,
      alice: alice
    } do
      {:ok, david} =
        Accounts.create_rider(%{
          name: "David Okafor",
          email: "david@indielabs.io",
          tier: "standard",
          company_id: acme.id,
          home_city_id: sf.id
        })

      put_flags(
        autonomous_rides: "Autonomous rides",
        autonomous_cabin_audio: [
          description: "Cabin audio",
          requires: [:autonomous_rides]
        ]
      )

      # SF allows autonomous_rides, but David explicitly denies it
      {:ok, _} = Greenlight.set_override(:autonomous_rides, :city, sf.id, true)
      {:ok, _} = Greenlight.set_override(:autonomous_rides, :rider, david.id, false)

      {:ok, view, _html} = live(conn, ~p"/admin/flags?tab=flags&flag=autonomous_cabin_audio")

      # Searching for David flags that :autonomous_rides is OFF for him before clicking Enable
      view |> element("#override-search-form") |> render_change(%{"q" => "david"})

      assert has_element?(
               view,
               "#search-blocked-rider-#{david.id}",
               "↳ :autonomous_rides OFF"
             )

      # Searching for Alice (inherits SF City Allow) shows NO blocked badge
      view |> element("#override-search-form") |> render_change(%{"q" => "alice"})
      refute has_element?(view, "#search-blocked-rider-#{alice.id}")

      # Enabling cabin audio for David shows warning toast + clickable Blocked badge on the override row
      view |> element("#override-search-form") |> render_change(%{"q" => "david"})
      view |> element("#allow-rider-#{david.id}") |> render_click()

      assert has_element?(
               view,
               "#flags-notice.gl-notice-warn",
               "blocked while :autonomous_rides is OFF for this rider"
             )

      assert has_element?(
               view,
               "#override-blocked-rider-#{david.id}",
               "Blocked · :autonomous_rides OFF →"
             )

      # Removing David's deny on :autonomous_rides clears the Blocked badge live via PubSub
      {:ok, _} = Greenlight.delete_override(:autonomous_rides, :rider, david.id)
      refute has_element?(view, "#override-blocked-rider-#{david.id}")

      # Re-deny and click the Blocked badge to jump straight to :autonomous_rides
      {:ok, _} = Greenlight.set_override(:autonomous_rides, :rider, david.id, false)
      assert has_element?(view, "#override-blocked-rider-#{david.id}")
      view |> element("#override-blocked-rider-#{david.id}") |> render_click()
      assert has_element?(view, "#flag-detail-panel h2", ":autonomous_rides")
    end
  end
end
