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

  @maps_by_slug %{
    "sf" => %{
      water_paths: [
        "M 360 0 L 560 0 L 560 220 L 424 220 Q 398 164 392 112 Q 386 58 360 0 Z",
        "M 0 0 L 38 0 Q 30 108 44 220 L 0 220 Z"
      ],
      parks: [
        %{x: 92, y: 18, w: 96, h: 42, rx: 14},
        %{x: 64, y: 92, w: 118, h: 24, rx: 8},
        %{x: 224, y: 136, w: 46, h: 28, rx: 8}
      ],
      roads: [
        "M 42 54 L 372 54",
        "M 46 104 L 388 104",
        "M 52 156 L 404 156",
        "M 148 0 L 154 220",
        "M 232 0 L 244 220",
        "M 316 0 L 352 220",
        "M 368 48 L 210 170"
      ],
      labels: [
        %{x: 118, y: 42, text: "PRESIDIO"},
        %{x: 286, y: 88, text: "SOMA"},
        %{x: 248, y: 178, text: "MISSION"},
        %{x: 472, y: 96, text: "SF BAY", water?: true}
      ],
      cars: [
        %{x: 312, y: 86, av?: false},
        %{x: 274, y: 126, av?: false},
        %{x: 342, y: 58, av?: true}
      ]
    },
    "nyc" => %{
      water_paths: [
        "M 66 0 L 114 0 L 96 220 L 48 220 Z",
        "M 284 0 L 322 0 Q 312 92 288 148 Q 268 188 260 220 L 222 220 Q 238 176 260 132 Q 278 82 284 0 Z"
      ],
      parks: [
        %{x: 178, y: 18, w: 44, h: 68, rx: 6},
        %{x: 348, y: 146, w: 58, h: 42, rx: 12}
      ],
      roads: [
        "M 114 44 L 284 44",
        "M 110 96 L 282 96",
        "M 104 148 L 266 148",
        "M 152 0 L 138 220",
        "M 206 0 L 194 220",
        "M 252 0 L 238 220",
        "M 286 122 L 560 122",
        "M 272 172 L 560 172",
        "M 384 0 L 384 220",
        "M 468 0 L 468 220"
      ],
      labels: [
        %{x: 200, y: 112, text: "MIDTOWN"},
        %{x: 170, y: 174, text: "SOHO"},
        %{x: 376, y: 198, text: "BROOKLYN"},
        %{x: 446, y: 74, text: "QUEENS"},
        %{x: 294, y: 70, text: "EAST RIVER", water?: true}
      ],
      cars: [
        %{x: 192, y: 132, av?: false},
        %{x: 224, y: 88, av?: false},
        %{x: 174, y: 112, av?: true}
      ]
    },
    "ldn" => %{
      water_paths: [
        "M 0 148 C 96 142, 168 158, 242 128 C 310 102, 368 126, 434 150 C 482 166, 522 148, 560 140 L 560 162 C 520 170, 478 186, 428 170 C 362 146, 310 124, 248 150 C 170 180, 94 164, 0 170 Z"
      ],
      parks: [
        %{x: 126, y: 84, w: 68, h: 36, rx: 14},
        %{x: 204, y: 24, w: 48, h: 30, rx: 12},
        %{x: 434, y: 176, w: 54, h: 28, rx: 10}
      ],
      roads: [
        "M 0 64 L 560 64",
        "M 0 108 L 560 108",
        "M 118 0 L 118 220",
        "M 232 0 L 232 220",
        "M 336 0 L 336 220",
        "M 448 0 L 448 220",
        "M 172 18 L 378 128"
      ],
      labels: [
        %{x: 234, y: 116, text: "SOHO"},
        %{x: 344, y: 100, text: "THE CITY"},
        %{x: 392, y: 54, text: "SHOREDITCH"},
        %{x: 470, y: 142, text: "CANARY WHARF"},
        %{x: 196, y: 158, text: "RIVER THAMES", water?: true}
      ],
      cars: [
        %{x: 268, y: 88, av?: false},
        %{x: 318, y: 112, av?: false},
        %{x: 248, y: 76, av?: true}
      ]
    },
    "tok" => %{
      water_paths: [
        "M 334 220 Q 384 164 446 134 Q 506 106 560 92 L 560 220 Z"
      ],
      parks: [
        %{x: 256, y: 64, w: 56, h: 42, rx: 12},
        %{x: 106, y: 86, w: 44, h: 36, rx: 12}
      ],
      roads: [
        "M 0 56 L 560 56",
        "M 0 112 L 478 112",
        "M 0 166 L 382 166",
        "M 158 0 L 158 220",
        "M 244 0 L 244 220",
        "M 332 0 L 332 220",
        "M 134 156 L 392 48"
      ],
      labels: [
        %{x: 154, y: 50, text: "SHINJUKU"},
        %{x: 144, y: 152, text: "SHIBUYA"},
        %{x: 356, y: 102, text: "GINZA"},
        %{x: 468, y: 176, text: "TOKYO BAY", water?: true}
      ],
      cars: [
        %{x: 196, y: 106, av?: false},
        %{x: 298, y: 118, av?: false},
        %{x: 224, y: 128, av?: true}
      ]
    }
  }

  @routes_by_slug %{
    "sf" => [
      %{
        id: "sf_sfo",
        pickup: "Ferry Building Marketplace",
        pickup_short: "Ferry Building",
        dropoff: "SFO International Terminal",
        dropoff_short: "SFO Airport",
        distance_km: 22.4,
        base_minutes: 24,
        traffic_note: "Light traffic via US-101 S",
        on_time_pct: 96,
        pickup_xy: {354, 58},
        dropoff_xy: {392, 192},
        path_d: "M 354 58 C 350 108, 368 150, 392 192"
      },
      %{
        id: "sf_mission",
        pickup: "Salesforce Transit Center",
        pickup_short: "Salesforce Transit",
        dropoff: "Dolores Park · Mission",
        dropoff_short: "Dolores Park",
        distance_km: 5.1,
        base_minutes: 11,
        traffic_note: "Clear flow along Valencia St",
        on_time_pct: 94,
        pickup_xy: {342, 74},
        dropoff_xy: {244, 150},
        path_d: "M 342 74 C 312 102, 278 124, 244 150"
      },
      %{
        id: "sf_presidio",
        pickup: "Union Square",
        pickup_short: "Union Square",
        dropoff: "Presidio Tunnel Tops",
        dropoff_short: "Presidio",
        distance_km: 6.8,
        base_minutes: 14,
        traffic_note: "Moderate traffic near Marina Blvd",
        on_time_pct: 91,
        pickup_xy: {318, 66},
        dropoff_xy: {142, 42},
        path_d: "M 318 66 C 262 56, 200 40, 142 42"
      }
    ],
    "nyc" => [
      %{
        id: "nyc_jfk",
        pickup: "SoHo · Broadway & Spring",
        pickup_short: "SoHo",
        dropoff: "JFK Terminal 4",
        dropoff_short: "JFK Terminal 4",
        distance_km: 27.8,
        base_minutes: 39,
        traffic_note: "Heavy Midtown tunnel flow via I-678",
        on_time_pct: 87,
        pickup_xy: {174, 152},
        dropoff_xy: {488, 174},
        path_d: "M 174 152 C 264 146, 368 134, 488 174"
      },
      %{
        id: "nyc_dumbo",
        pickup: "Flatiron Building",
        pickup_short: "Flatiron",
        dropoff: "DUMBO Waterfront",
        dropoff_short: "DUMBO",
        distance_km: 7.2,
        base_minutes: 18,
        traffic_note: "Smooth across Manhattan Bridge",
        on_time_pct: 92,
        pickup_xy: {194, 118},
        dropoff_xy: {306, 176},
        path_d: "M 194 118 C 216 150, 258 170, 306 176"
      },
      %{
        id: "nyc_central",
        pickup: "Penn Station",
        pickup_short: "Penn Station",
        dropoff: "Upper East Side · The Met",
        dropoff_short: "The Met",
        distance_km: 6.4,
        base_minutes: 16,
        traffic_note: "Steady northbound traffic on 5th Ave",
        on_time_pct: 89,
        pickup_xy: {164, 102},
        dropoff_xy: {234, 46},
        path_d: "M 164 102 C 192 86, 224 72, 234 46"
      }
    ],
    "ldn" => [
      %{
        id: "ldn_lhr",
        pickup: "King's Cross St Pancras",
        pickup_short: "King's Cross",
        dropoff: "Heathrow Terminal 5",
        dropoff_short: "Heathrow T5",
        distance_km: 29.5,
        base_minutes: 42,
        traffic_note: "Clear Westway & M4 corridor",
        on_time_pct: 93,
        pickup_xy: {264, 52},
        dropoff_xy: {64, 142},
        path_d: "M 264 52 C 198 86, 130 112, 64 142"
      },
      %{
        id: "ldn_shoreditch",
        pickup: "Soho Square",
        pickup_short: "Soho Square",
        dropoff: "Shoreditch High Street",
        dropoff_short: "Shoreditch",
        distance_km: 5.4,
        base_minutes: 17,
        traffic_note: "Light City traffic via Clerkenwell Rd",
        on_time_pct: 90,
        pickup_xy: {228, 96},
        dropoff_xy: {364, 72},
        path_d: "M 228 96 C 274 86, 320 82, 364 72"
      },
      %{
        id: "ldn_canary",
        pickup: "London Bridge",
        pickup_short: "London Bridge",
        dropoff: "Canary Wharf Plaza",
        dropoff_short: "Canary Wharf",
        distance_km: 6.9,
        base_minutes: 15,
        traffic_note: "Fast Limehouse Link approach",
        on_time_pct: 95,
        pickup_xy: {318, 124},
        dropoff_xy: {458, 150},
        path_d: "M 318 124 C 366 118, 416 130, 458 150"
      }
    ],
    "tok" => [
      %{
        id: "tok_hnd",
        pickup: "Shibuya Scramble Crossing",
        pickup_short: "Shibuya",
        dropoff: "Haneda Airport Terminal 3",
        dropoff_short: "Haneda T3",
        distance_km: 19.6,
        base_minutes: 26,
        traffic_note: "Smooth Shuto Expressway Route 1",
        on_time_pct: 98,
        pickup_xy: {162, 126},
        dropoff_xy: {384, 192},
        path_d: "M 162 126 C 236 150, 316 172, 384 192"
      },
      %{
        id: "tok_ginza",
        pickup: "Shinjuku Station South",
        pickup_short: "Shinjuku",
        dropoff: "Ginza Six",
        dropoff_short: "Ginza Six",
        distance_km: 7.4,
        base_minutes: 19,
        traffic_note: "Moderate flow past Imperial Palace",
        on_time_pct: 95,
        pickup_xy: {158, 74},
        dropoff_xy: {344, 114},
        path_d: "M 158 74 C 224 84, 286 96, 344 114"
      },
      %{
        id: "tok_roppongi",
        pickup: "Tokyo Station Marunouchi",
        pickup_short: "Tokyo Station",
        dropoff: "Roppongi Hills Mori Tower",
        dropoff_short: "Roppongi Hills",
        distance_km: 5.2,
        base_minutes: 13,
        traffic_note: "Clear streets via Sakurada-dori",
        on_time_pct: 97,
        pickup_xy: {328, 92},
        dropoff_xy: {236, 136},
        path_d: "M 328 92 C 296 110, 268 124, 236 136"
      }
    ]
  }

  def map_for_city(%City{slug: slug}) do
    Map.get(@maps_by_slug, slug, Map.fetch!(@maps_by_slug, "sf"))
  end

  def map_for_city(_), do: Map.fetch!(@maps_by_slug, "sf")

  def routes_for_city(%City{slug: slug}) do
    Map.get(@routes_by_slug, slug, Map.fetch!(@routes_by_slug, "sf"))
  end

  def routes_for_city(_), do: Map.fetch!(@routes_by_slug, "sf")
end
