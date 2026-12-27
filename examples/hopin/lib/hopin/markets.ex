defmodule Hopin.Markets do
  @moduledoc """
  City markets and sample routes for the HopIn ride-hailing demo.
  """

  import Ecto.Query
  alias Hopin.Markets.City
  alias Hopin.Repo

  def list_cities do
    from(c in City, order_by: [asc: c.name])
    |> Repo.all()
  end

  def get_city(id), do: Repo.get(City, id)
  def get_city_by_slug(slug), do: Repo.get_by(City, slug: slug)

  def create_city(attrs) do
    %City{}
    |> City.changeset(attrs)
    |> Repo.insert()
  end

  @routes_by_slug %{
    "sf" => [
      %{
        id: "sf_sfo",
        pickup: "Ferry Building Marketplace",
        dropoff: "SFO International Terminal",
        distance_km: 22.4,
        base_minutes: 24,
        traffic_note: "Light traffic via US-101 S",
        on_time_pct: 96
      },
      %{
        id: "sf_mission",
        pickup: "Salesforce Transit Center",
        dropoff: "Dolores Park · Mission",
        distance_km: 5.1,
        base_minutes: 11,
        traffic_note: "Clear flow along Valencia St",
        on_time_pct: 94
      },
      %{
        id: "sf_presidio",
        pickup: "Union Square",
        dropoff: "Presidio Tunnel Tops",
        distance_km: 6.8,
        base_minutes: 14,
        traffic_note: "Moderate traffic near Marina Blvd",
        on_time_pct: 91
      }
    ],
    "nyc" => [
      %{
        id: "nyc_jfk",
        pickup: "SoHo · Broadway & Spring",
        dropoff: "JFK Terminal 4",
        distance_km: 27.8,
        base_minutes: 39,
        traffic_note: "Heavy Midtown tunnel flow via I-678",
        on_time_pct: 87
      },
      %{
        id: "nyc_dumbo",
        pickup: "Flatiron Building",
        dropoff: "DUMBO Waterfront",
        distance_km: 7.2,
        base_minutes: 18,
        traffic_note: "Smooth across Manhattan Bridge",
        on_time_pct: 92
      },
      %{
        id: "nyc_central",
        pickup: "Penn Station",
        dropoff: "Upper East Side · The Met",
        distance_km: 6.4,
        base_minutes: 16,
        traffic_note: "Steady northbound traffic on 5th Ave",
        on_time_pct: 89
      }
    ],
    "ldn" => [
      %{
        id: "ldn_lhr",
        pickup: "King's Cross St Pancras",
        dropoff: "Heathrow Terminal 5",
        distance_km: 29.5,
        base_minutes: 42,
        traffic_note: "Clear Westway & M4 corridor",
        on_time_pct: 93
      },
      %{
        id: "ldn_shoreditch",
        pickup: "Soho Square",
        dropoff: "Shoreditch High Street",
        distance_km: 5.4,
        base_minutes: 17,
        traffic_note: "Light City traffic via Clerkenwell Rd",
        on_time_pct: 90
      },
      %{
        id: "ldn_canary",
        pickup: "London Bridge",
        dropoff: "Canary Wharf Plaza",
        distance_km: 6.9,
        base_minutes: 15,
        traffic_note: "Fast Limehouse Link approach",
        on_time_pct: 95
      }
    ],
    "tok" => [
      %{
        id: "tok_hnd",
        pickup: "Shibuya Scramble Crossing",
        dropoff: "Haneda Airport Terminal 3",
        distance_km: 19.6,
        base_minutes: 26,
        traffic_note: "Smooth Shuto Expressway Route 1",
        on_time_pct: 98
      },
      %{
        id: "tok_ginza",
        pickup: "Shinjuku Station South",
        dropoff: "Ginza Six",
        distance_km: 7.4,
        base_minutes: 19,
        traffic_note: "Moderate flow past Imperial Palace",
        on_time_pct: 95
      },
      %{
        id: "tok_roppongi",
        pickup: "Tokyo Station Marunouchi",
        dropoff: "Roppongi Hills Mori Tower",
        distance_km: 5.2,
        base_minutes: 13,
        traffic_note: "Clear streets via Sakurada-dori",
        on_time_pct: 97
      }
    ]
  }

  def routes_for_city(%City{slug: slug}) do
    Map.get(@routes_by_slug, slug, Map.fetch!(@routes_by_slug, "sf"))
  end

  def routes_for_city(_), do: Map.fetch!(@routes_by_slug, "sf")
end
