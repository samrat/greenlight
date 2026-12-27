# Idempotent seed script for HopIn + Greenlight demo data.
# Run with: mix run priv/repo/seeds.exs

alias Hopin.Accounts.{Company, Rider}
alias Hopin.Markets.City
alias Hopin.Repo

upsert_city = fn attrs ->
  case Repo.get_by(City, slug: attrs.slug) do
    nil ->
      %City{}
      |> City.changeset(attrs)
      |> Repo.insert!()

    existing ->
      existing
  end
end

upsert_company = fn attrs ->
  case Repo.get_by(Company, slug: attrs.slug) do
    nil ->
      %Company{}
      |> Company.changeset(attrs)
      |> Repo.insert!()

    existing ->
      existing
  end
end

upsert_rider = fn attrs ->
  case Repo.get_by(Rider, email: attrs.email) do
    nil ->
      %Rider{}
      |> Rider.changeset(attrs)
      |> Repo.insert!()

    existing ->
      if is_nil(existing.company_id) and not is_nil(attrs[:company_id]) do
        existing
        |> Rider.changeset(%{company_id: attrs.company_id})
        |> Repo.update!()
      else
        existing
      end
  end
end

sf =
  upsert_city.(%{
    name: "San Francisco",
    slug: "sf",
    tier: "flagship",
    status: "active",
    region: "us_west",
    currency_symbol: "$",
    base_fare_cents: 450,
    per_km_cents: 195
  })

nyc =
  upsert_city.(%{
    name: "New York",
    slug: "nyc",
    tier: "flagship",
    status: "active",
    region: "us_east",
    currency_symbol: "$",
    base_fare_cents: 525,
    per_km_cents: 225
  })

ldn =
  upsert_city.(%{
    name: "London",
    slug: "ldn",
    tier: "flagship",
    status: "active",
    region: "eu",
    currency_symbol: "£",
    base_fare_cents: 400,
    per_km_cents: 185
  })

tok =
  upsert_city.(%{
    name: "Tokyo",
    slug: "tok",
    tier: "expansion",
    status: "beta",
    region: "apac",
    currency_symbol: "¥",
    base_fare_cents: 480,
    per_km_cents: 205
  })

acme =
  upsert_company.(%{
    name: "Acme Corp",
    slug: "acme",
    plan: "enterprise",
    status: "active"
  })

hopin_co =
  upsert_company.(%{
    name: "HopIn Internal",
    slug: "hopin",
    plan: "enterprise",
    status: "active"
  })

indie =
  upsert_company.(%{
    name: "Indie Labs",
    slug: "indie",
    plan: "startup",
    status: "active"
  })

alice =
  upsert_rider.(%{
    name: "Alice Chen",
    email: "alice@hopin.dev",
    tier: "platinum",
    status: "active",
    rides_count: 148,
    rating: 4.98,
    company_id: hopin_co.id,
    home_city_id: sf.id
  })

bob =
  upsert_rider.(%{
    name: "Bob Martinez",
    email: "bob@acme.com",
    tier: "gold",
    status: "active",
    rides_count: 64,
    rating: 4.91,
    company_id: acme.id,
    home_city_id: nyc.id
  })

clara =
  upsert_rider.(%{
    name: "Clara Novak",
    email: "clara@acme.com",
    tier: "standard",
    status: "active",
    rides_count: 12,
    rating: 4.89,
    company_id: acme.id,
    home_city_id: ldn.id
  })

david =
  upsert_rider.(%{
    name: "David Okafor",
    email: "david@indielabs.io",
    tier: "standard",
    status: "active",
    rides_count: 27,
    rating: 4.95,
    company_id: indie.id,
    home_city_id: sf.id
  })

yuki =
  upsert_rider.(%{
    name: "Yuki Tanaka",
    email: "yuki@hopin.dev",
    tier: "gold",
    status: "active",
    rides_count: 89,
    rating: 4.97,
    company_id: hopin_co.id,
    home_city_id: tok.id
  })

# ---------------------------------------------------------------------------
# Seed reusable segment & realistic 3-entity targeting rules
# ---------------------------------------------------------------------------

if is_nil(Greenlight.get_segment(:early_adopters)) do
  {:ok, _seg} =
    Greenlight.create_segment(%{
      key: "early_adopters",
      name: "Early Adopters",
      description: "HopIn staff (@hopin.dev) and hand-picked beta riders",
      members: [
        %{"entity_type" => "rider", "entity_id" => alice.id},
        %{"entity_type" => "rider", "entity_id" => yuki.id}
      ],
      rules: [
        %{
          "id" => Ecto.UUID.generate(),
          "field" => "rider.email",
          "op" => "ends_with",
          "value" => "@hopin.dev"
        }
      ]
    })
end

seed_opts = [actor: "seed@hopin.dev"]

# 1. :autonomous_rides
#    - City Allow for San Francisco
#    - Attached to @early_adopters segment (so Alice & Yuki get it in any city)
#    - Rider Deny for David Okafor (Rider > Company > City precedence)
if is_nil(Repo.get_by(Greenlight.Flag, key: "autonomous_rides")) do
  {:ok, _} = Greenlight.ensure_flag(:autonomous_rides)
  {:ok, _} = Greenlight.attach_segment(:autonomous_rides, :early_adopters, seed_opts)

  {:ok, _} =
    Greenlight.set_override(
      :autonomous_rides,
      :city,
      sf.id,
      true,
      Keyword.put(seed_opts, :note, "SF robotaxi fleet approved")
    )

  {:ok, _} =
    Greenlight.set_override(
      :autonomous_rides,
      :rider,
      david.id,
      false,
      Keyword.put(seed_opts, :note, "Rider opted out of driverless cars (beats SF city override)")
    )
end

# 2. :surge_pricing
#    - Off globally, ON for New York with custom City override JSON payload (1.8x Midtown Rush)
if is_nil(Repo.get_by(Greenlight.Flag, key: "surge_pricing")) do
  {:ok, _} = Greenlight.ensure_flag(:surge_pricing)

  {:ok, _} =
    Greenlight.set_override(
      :surge_pricing,
      :city,
      nyc.id,
      true,
      Keyword.merge(seed_opts,
        note: "Midtown rush hour surge",
        payload: %{
          "multiplier" => 1.8,
          "cap" => 2.5,
          "label" => "Midtown Rush · 1.8×"
        }
      )
    )
end

# 3. :priority_pickup
#    - Runtime attribute targeting rule: rider.tier in gold,platinum
if is_nil(Repo.get_by(Greenlight.Flag, key: "priority_pickup")) do
  {:ok, _} = Greenlight.ensure_flag(:priority_pickup)

  {:ok, _} =
    Greenlight.add_rule(
      :priority_pickup,
      %{field: "rider.tier", op: "in", value: "gold,platinum"},
      seed_opts
    )
end

# 4. :live_eta_v2
#    - 50% deterministic sticky percentage rollout by rider
if is_nil(Repo.get_by(Greenlight.Flag, key: "live_eta_v2")) do
  {:ok, _} = Greenlight.ensure_flag(:live_eta_v2)

  {:ok, _} =
    Greenlight.update_flag(
      :live_eta_v2,
      %{rollout_percentage: 50, rollout_by: "rider"},
      Keyword.merge(seed_opts,
        action: "rollout_updated",
        summary: "Seeded 50% sticky rider rollout"
      )
    )
end

# 5. :split_fare
#    - Global ON
#    - Company Deny on Acme Corp (corporate expense policy)
#    - Rider Allow on Bob Martinez (Rider Allow > Company Deny > Global ON!)
if is_nil(Repo.get_by(Greenlight.Flag, key: "split_fare")) do
  {:ok, _} = Greenlight.set_global(:split_fare, true, seed_opts)
end

# Ensure the Acme Corp company override & Bob exception exist even on upgraded dev DBs
{:ok, _} =
  Greenlight.set_override(
    :split_fare,
    :company,
    acme.id,
    false,
    Keyword.put(seed_opts, :note, "Acme corporate card policy — no split fares")
  )

{:ok, _} =
  Greenlight.set_override(
    :split_fare,
    :rider,
    bob.id,
    true,
    Keyword.put(seed_opts, :note, "Exec exception — beats Acme Corp company deny")
  )

# 6. :promo_banner
#    - Global ON with editable JSON payload (15% off with code HOP15)
if is_nil(Repo.get_by(Greenlight.Flag, key: "promo_banner")) do
  {:ok, _} = Greenlight.set_global(:promo_banner, true, seed_opts)

  {:ok, _} =
    Greenlight.set_payload(
      :promo_banner,
      %{
        "headline" => "Weekend Greenlight Promo",
        "discount_pct" => 15,
        "code" => "HOP15"
      },
      seed_opts
    )
end

IO.puts("✓ Seeded HopIn cities, companies, riders, @early_adopters segment, and 6 Greenlight flags.")
IO.puts("  Companies: #{Enum.map_join([acme, hopin_co, indie], ", ", & &1.name)}")
IO.puts("  Riders: #{Enum.map_join([alice, bob, clara, david, yuki], ", ", & &1.name)}")
IO.puts("  Cities: #{Enum.map_join([sf, nyc, ldn, tok], ", ", & &1.name)}")
