defmodule HopinWeb.RideLive do
  @moduledoc """
  Ride-hailing LiveView demonstrating real-time `Greenlight` feature flags,
  multi-entity precedence (`Rider` > `City`), segments, attribute rules,
  sticky percentage rollouts, JSON payloads, and live PubSub reactivity.
  """

  use HopinWeb, :live_view

  alias Hopin.{Accounts, Markets, Rides}

  @flag_order [
    :autonomous_rides,
    :surge_pricing,
    :priority_pickup,
    :live_eta_v2,
    :split_fare,
    :promo_banner
  ]

  @impl true
  def mount(_params, _session, socket) do
    riders = Accounts.list_riders()
    fallback_city = List.first(Markets.list_cities())

    rider = List.first(riders)
    company = rider && rider.company
    city = (rider && rider.home_city) || fallback_city

    socket =
      socket
      |> assign(:page_title, "HopIn · Ride-Hailing Demo")
      |> assign(:riders, riders)
      |> assign(:fallback_city, fallback_city)
      |> assign(:rider, rider)
      |> assign(:company, company)
      |> assign(:city, city)
      |> assign(:selected_route_id, nil)
      |> assign(:selected_tier_id, "go")
      |> assign(:priority_pickup?, false)
      |> assign(:split_count, 1)
      |> assign(:active_trip, nil)
      |> assign(:show_debug?, true)
      |> assign(:flag_order, @flag_order)
      |> recompute_state()

    {:ok, socket}
  end

  @impl true
  def handle_event("select_rider", %{"rider_id" => rider_id}, socket) do
    rider = Enum.find(socket.assigns.riders, &(&1.id == rider_id)) || socket.assigns.rider
    company = rider && rider.company
    city = (rider && rider.home_city) || socket.assigns.fallback_city

    socket =
      socket
      |> assign(:rider, rider)
      |> assign(:company, company)
      |> assign(:city, city)
      |> assign(:selected_route_id, nil)
      |> assign(:active_trip, nil)
      |> recompute_state()

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_route", %{"route_id" => route_id}, socket) do
    socket =
      socket
      |> assign(:selected_route_id, route_id)
      |> assign(:active_trip, nil)
      |> recompute_state(track: false)

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_tier", %{"tier_id" => tier_id}, socket) do
    {:noreply, assign(socket, :selected_tier_id, tier_id)}
  end

  @impl true
  def handle_event("toggle_priority", _params, socket) do
    socket =
      socket
      |> assign(:priority_pickup?, not socket.assigns.priority_pickup?)
      |> recompute_state(track: false)

    {:noreply, socket}
  end

  @impl true
  def handle_event("change_split", %{"delta" => delta_str}, socket) do
    delta = String.to_integer(delta_str)
    next = socket.assigns.split_count |> Kernel.+(delta) |> max(1) |> min(4)

    socket =
      socket
      |> assign(:split_count, next)
      |> recompute_state(track: false)

    {:noreply, socket}
  end

  @impl true
  def handle_event("book_ride", _params, socket) do
    quote_item = selected_quote(socket.assigns)

    if quote_item do
      trip = %{
        id: "TRIP-" <> (:crypto.strong_rand_bytes(3) |> Base.encode16()),
        tier: quote_item,
        route: socket.assigns.route,
        city: socket.assigns.city,
        rider: socket.assigns.rider,
        eta_seconds: quote_item.eta_min * 15,
        total_seconds: quote_item.eta_min * 15,
        status: :dispatched
      }

      if connected?(socket) do
        Process.send_after(self(), :trip_tick, 1_000)
      end

      {:noreply, assign(socket, :active_trip, trip)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("cancel_trip", _params, socket) do
    {:noreply, assign(socket, :active_trip, nil)}
  end

  @impl true
  def handle_event("toggle_debug", _params, socket) do
    {:noreply, assign(socket, :show_debug?, not socket.assigns.show_debug?)}
  end

  @impl true
  def handle_info({:greenlight_updated, _updated_key}, socket) do
    {:noreply, recompute_state(socket, track: false)}
  end

  @impl true
  def handle_info(:trip_tick, %{assigns: %{active_trip: nil}} = socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_info(:trip_tick, %{assigns: %{active_trip: trip}} = socket) do
    next_seconds = max(0, trip.eta_seconds - 5)

    next_status =
      cond do
        next_seconds == 0 -> :arrived
        next_seconds <= div(trip.total_seconds, 2) -> :approaching
        true -> :dispatched
      end

    updated_trip = %{trip | eta_seconds: next_seconds, status: next_status}

    if next_status != :arrived do
      Process.send_after(self(), :trip_tick, 1_000)
    end

    {:noreply, assign(socket, :active_trip, updated_trip)}
  end

  defp recompute_state(socket, eval_opts \\ []) do
    %{rider: rider, company: company, city: city} = socket.assigns

    if is_nil(rider) or is_nil(city) do
      socket
      |> assign(:city_map, nil)
      |> assign(:routes, [])
      |> assign(:route, nil)
      |> assign(:flags, %{})
      |> assign(:quotes, [])
    else
      routes = Markets.routes_for_city(city)

      route =
        Enum.find(routes, &(&1.id == socket.assigns.selected_route_id)) || List.first(routes)

      flags = Rides.evaluate_flags(rider, company, city, eval_opts)

      priority? = socket.assigns.priority_pickup? and flags.priority_pickup.enabled
      split_count = if flags.split_fare.enabled, do: socket.assigns.split_count, else: 1

      quotes =
        Rides.quote_rides(city, route, flags,
          priority?: priority?,
          split_count: split_count
        )

      selected_tier_id =
        if Enum.any?(quotes, &(&1.id == socket.assigns.selected_tier_id)) do
          socket.assigns.selected_tier_id
        else
          List.first(quotes).id
        end

      socket
      |> Greenlight.watch([rider, company, city])
      |> assign(:city_map, Markets.map_for_city(city))
      |> assign(:routes, routes)
      |> assign(:route, route)
      |> assign(:selected_route_id, route.id)
      |> assign(:flags, flags)
      |> assign(:priority_pickup?, priority?)
      |> assign(:split_count, split_count)
      |> assign(:quotes, quotes)
      |> assign(:selected_tier_id, selected_tier_id)
    end
  end

  defp rider_option_label(rider) do
    parts =
      [
        rider.name,
        rider.company && rider.company.name,
        rider.home_city && rider.home_city.name
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(parts, " · ")
  end

  defp selected_quote(assigns) do
    Enum.find(assigns.quotes, &(&1.id == assigns.selected_tier_id)) || List.first(assigns.quotes)
  end

  defp summarize_payload(%{"multiplier" => mult, "cap" => cap}) do
    "#{mult}× surge · cap #{cap}×"
  end

  defp summarize_payload(%{"discount_pct" => pct, "code" => code}) do
    "#{pct}% off · #{code}"
  end

  defp summarize_payload(map) when is_map(map), do: Jason.encode!(map)
  defp summarize_payload(other), do: inspect(other)

  defp pin_label_x(x) when x > 430, do: x - 12
  defp pin_label_x(x), do: x + 12

  defp pin_label_anchor(x) when x > 430, do: "end"
  defp pin_label_anchor(_x), do: "start"

  defp pin_label_y(y) when y < 44, do: y + 18
  defp pin_label_y(y), do: y - 10

  defp trip_progress_pct(%{total_seconds: total, eta_seconds: rem}) when total > 0 do
    round((total - rem) / total * 100) |> max(10) |> min(100)
  end

  defp trip_progress_pct(_), do: 100

  defp trip_status_label(:dispatched, true), do: "Robotaxi dispatched"
  defp trip_status_label(:dispatched, false), do: "Driver en route"
  defp trip_status_label(:approaching, true), do: "Robotaxi approaching pickup"
  defp trip_status_label(:approaching, false), do: "Driver arriving soon"
  defp trip_status_label(:arrived, true), do: "Robotaxi has arrived"
  defp trip_status_label(:arrived, false), do: "Your driver has arrived"

  @impl true
  def render(assigns) do
    ~H"""
    <header class="topbar">
      <div class="topbar-inner">
        <div class="brand">
          <span class="brand-mark">H</span>
          <span>HopIn</span>
        </div>

        <div :if={@rider && @city} class="controls">
          <form id="rider-switcher-form" phx-change="select_rider" class="switcher">
            <label for="rider-select" class="switcher-label">Rider</label>
            <select id="rider-select" name="rider_id" class="switcher-select">
              <option :for={r <- @riders} value={r.id} selected={r.id == @rider.id}>
                <%= rider_option_label(r) %>
              </option>
            </select>
          </form>

          <a href="/admin/flags" target="_blank" rel="noopener" class="btn-link">
            Flags ↗
          </a>
        </div>
      </div>
    </header>

    <div
      :if={@flags[:promo_banner] && @flags[:promo_banner].enabled}
      class="promo-bar"
      data-testid="promo-banner"
    >
      <div class="promo-inner">
        <span>
          <strong><%= (@flags[:promo_banner].payload || %{})["headline"] || "Promo" %></strong>
          — <%= (@flags[:promo_banner].payload || %{})["discount_pct"] || 0 %>% off
        </span>
        <span :if={(@flags[:promo_banner].payload || %{})["code"]} class="promo-code mono">
          <%= @flags[:promo_banner].payload["code"] %>
        </span>
      </div>
    </div>

    <div :if={is_nil(@rider) or is_nil(@city)} class="shell">
      <div class="card">
        <h2 class="h2">No demo data seeded</h2>
        <p class="muted">
          Run <code class="mono">mix ecto.setup</code> inside <code class="mono">examples/hopin</code>.
        </p>
      </div>
    </div>

    <div :if={@rider && @city} class="shell">
      <%!-- Left: Clean Ride Booking Flow --%>
      <div class="stack">
        <section :if={@active_trip} class="trip-card" data-testid="active-trip">
          <div class="heading-row" style="margin-bottom:4px;">
            <div>
              <h2 class="h2">
                <%= trip_status_label(@active_trip.status, @active_trip.tier.autonomous?) %>
              </h2>
              <div class="muted">
                <%= @active_trip.tier.driver.name %> · <%= @active_trip.tier.driver.vehicle %> (<span class="mono"><%= @active_trip.tier.driver.plate %></span>)
              </div>
            </div>
            <button type="button" phx-click="cancel_trip" class="btn-ghost">Cancel</button>
          </div>

          <div class="progress-track">
            <div class="progress-fill" style={"width: #{trip_progress_pct(@active_trip)}%"}></div>
          </div>

          <div class="eta-line">
            <span><%= @active_trip.route.pickup %> → <%= @active_trip.route.dropoff %></span>
            <strong style="color:#0f172a;">
              <%= if @active_trip.status == :arrived do %>
                Arrived
              <% else %>
                <%= max(1, div(@active_trip.eta_seconds + 14, 15)) %> min away
              <% end %>
            </strong>
          </div>
        </section>

        <section class="card">
          <div class="heading-row">
            <h2 class="h2">Book a ride in <%= @city.name %></h2>
            <span
              :if={@flags[:surge_pricing].enabled}
              class="tag tag-amber"
              data-testid="surge-badge"
            >
              <%= (@flags[:surge_pricing].payload || %{})["label"] || "Surge active" %>
            </span>
          </div>

          <div class="route-tabs">
            <button
              :for={r <- @routes}
              type="button"
              phx-click="select_route"
              phx-value-route_id={r.id}
              class={["route-pill", r.id == @route.id && "active"]}
            >
              <%= r.dropoff %>
            </button>
          </div>

          <div class="map-frame" data-testid="eta-map">
            <% {px, py} = @route.pickup_xy %>
            <% {dx, dy} = @route.dropoff_xy %>
            <svg viewBox="0 0 560 220" class="city-map-svg" role="img" aria-label={"Map of #{@city.name}"}>
              <defs>
                <pattern id="hopin-blocks" width="24" height="24" patternUnits="userSpaceOnUse">
                  <path d="M 24 0 L 0 0 0 24" fill="none" stroke="#e2e8f0" stroke-width="0.6" />
                </pattern>
                <linearGradient id="hopin-route-v2" x1="0%" y1="0%" x2="100%" y2="0%">
                  <stop offset="0%" stop-color="#10b981" />
                  <stop offset="100%" stop-color="#0284c7" />
                </linearGradient>
                <radialGradient id="hopin-surge-glow">
                  <stop offset="0%" stop-color="#f59e0b" stop-opacity="0.34" />
                  <stop offset="70%" stop-color="#f59e0b" stop-opacity="0.10" />
                  <stop offset="100%" stop-color="#f59e0b" stop-opacity="0" />
                </radialGradient>
              </defs>

              <%!-- Land & city block grid --%>
              <rect width="560" height="220" fill="#f3f5f8" />
              <rect width="560" height="220" fill="url(#hopin-blocks)" opacity="0.65" />

              <%!-- Parks --%>
              <rect
                :for={park <- @city_map.parks}
                x={park.x}
                y={park.y}
                width={park.w}
                height={park.h}
                rx={park.rx}
                fill="#dcfce7"
                stroke="#bbf7d0"
                stroke-width="1"
              />

              <%!-- Water bodies --%>
              <path
                :for={wp <- @city_map.water_paths}
                d={wp}
                fill="#dbeafe"
                stroke="#bfdbfe"
                stroke-width="1.2"
              />

              <%!-- Arterial roads --%>
              <path
                :for={road <- @city_map.roads}
                d={road}
                fill="none"
                stroke="#ffffff"
                stroke-width="4.5"
                stroke-linecap="round"
              />
              <path
                :for={road <- @city_map.roads}
                d={road}
                fill="none"
                stroke="#e2e8f0"
                stroke-width="1"
                stroke-linecap="round"
              />

              <%!-- Neighborhood & water labels --%>
              <text
                :for={lbl <- @city_map.labels}
                x={lbl.x}
                y={lbl.y}
                text-anchor="middle"
                class={["map-area-label", Map.get(lbl, :water?, false) && "water"]}
              >
                <%= lbl.text %>
              </text>

              <%!-- Surge demand heat zone around pickup when :surge_pricing is ON --%>
              <circle
                :if={@flags[:surge_pricing].enabled}
                cx={px}
                cy={py}
                r="52"
                fill="url(#hopin-surge-glow)"
              />

              <%!-- Nearby vehicles (Autonomous pod appears live when :autonomous_rides is ON) --%>
              <g :for={car <- @city_map.cars}>
                <g :if={not car.av?}>
                  <circle cx={car.x} cy={car.y} r="4.5" fill="#ffffff" stroke="#64748b" stroke-width="1.5" />
                  <circle cx={car.x} cy={car.y} r="1.8" fill="#475569" />
                </g>
                <g :if={car.av? and @flags[:autonomous_rides].enabled}>
                  <circle cx={car.x} cy={car.y} r="11" fill="#10b981" opacity="0.18" class="av-pulse" />
                  <circle cx={car.x} cy={car.y} r="6" fill="#10b981" stroke="#ffffff" stroke-width="2" />
                </g>
              </g>

              <%!-- Route path --%>
              <path
                d={@route.path_d}
                fill="none"
                stroke="#ffffff"
                stroke-width="7.5"
                stroke-linecap="round"
                opacity="0.85"
              />
              <path
                d={@route.path_d}
                fill="none"
                stroke={if @flags[:live_eta_v2].enabled, do: "url(#hopin-route-v2)", else: "#0f172a"}
                stroke-width="3.75"
                stroke-linecap="round"
                class={if @flags[:live_eta_v2].enabled, do: "route-path-v2", else: nil}
              />

              <%!-- Pickup pin --%>
              <circle cx={px} cy={py} r="7" fill="#ffffff" stroke="#0f172a" stroke-width="2.5" />
              <circle cx={px} cy={py} r="2.6" fill="#0f172a" />
              <text
                x={pin_label_x(px)}
                y={pin_label_y(py)}
                text-anchor={pin_label_anchor(px)}
                class="map-pin-label"
              >
                <%= @route.pickup_short %>
              </text>

              <%!-- Dropoff pin --%>
              <rect
                x={dx - 5.5}
                y={dy - 5.5}
                width="11"
                height="11"
                rx="2.5"
                fill="#0f172a"
                stroke="#ffffff"
                stroke-width="2"
              />
              <text
                x={pin_label_x(dx)}
                y={pin_label_y(dy)}
                text-anchor={pin_label_anchor(dx)}
                class="map-pin-label"
              >
                <%= @route.dropoff_short %>
              </text>
            </svg>

            <div class="map-footer">
              <div class="map-route-names">
                <strong><%= @route.pickup %></strong>
                <span class="muted">→</span>
                <strong><%= @route.dropoff %></strong>
              </div>

              <div class="eta-line">
                <%= if @flags[:live_eta_v2].enabled do %>
                  <span class="eta-v2-text" data-testid="live-eta-v2">
                    Live ETA v2 · <%= @route.base_minutes %> min · <%= @route.traffic_note %>
                  </span>
                  <span><%= @route.on_time_pct %>% on-time</span>
                <% else %>
                  <span data-testid="live-eta-v1">
                    ~<%= @route.base_minutes %> min · <%= @route.distance_km %> km
                  </span>
                <% end %>
              </div>
            </div>
          </div>

          <div class="tier-list" style="margin-top:16px;">
            <button
              :for={q <- @quotes}
              type="button"
              phx-click="select_tier"
              phx-value-tier_id={q.id}
              data-testid={"tier-#{q.id}"}
              class={["tier-row", q.id == @selected_tier_id && "selected"]}
            >
              <div>
                <div class="tier-name">
                  <span><%= q.name %></span>
                  <span :if={q.autonomous?} class="tag tag-green">Autonomous</span>
                </div>
                <div class="tier-sub"><%= q.tagline %></div>
              </div>

              <div class="tier-right">
                <div class="price">
                  <span :if={q.discount_cents > 0} class="strike">
                    <%= Rides.format_money(q.surged_cents + q.priority_fee_cents, @city.currency_symbol) %>
                  </span>
                  <%= Rides.format_money(q.total_cents, @city.currency_symbol) %>
                </div>
                <div class="tier-sub">
                  <%= q.eta_min %> min
                  <%= if q.split_count > 1 do %>
                    · <%= Rides.format_money(q.per_person_cents, @city.currency_symbol) %>/ea
                  <% end %>
                </div>
              </div>
            </button>
          </div>

          <%!-- Feature-flagged Options (shown cleanly only when enabled) --%>
          <div
            :if={@flags[:priority_pickup].enabled or @flags[:split_fare].enabled}
            class="options-strip"
          >
            <div :if={@flags[:priority_pickup].enabled} class="opt-control" data-testid="priority-option">
              <button
                type="button"
                phx-click="toggle_priority"
                class={["chip-btn", @priority_pickup? && "active"]}
              >
                Priority Pickup (+<%= Rides.format_money(350, @city.currency_symbol) %>)
              </button>
            </div>

            <div :if={@flags[:split_fare].enabled} class="opt-control" data-testid="split-fare-option">
              <span class="muted">Split fare</span>
              <button
                type="button"
                phx-click="change_split"
                phx-value-delta="-1"
                class="step-btn"
                disabled={@split_count <= 1}
              >
                −
              </button>
              <span class="mono"><%= @split_count %></span>
              <button
                type="button"
                phx-click="change_split"
                phx-value-delta="1"
                class="step-btn"
                disabled={@split_count >= 4}
              >
                +
              </button>
            </div>
          </div>

          <% chosen = selected_quote(assigns) %>
          <button
            :if={chosen}
            type="button"
            phx-click="book_ride"
            class="cta-btn"
            data-testid="book-btn"
          >
            Request <%= chosen.name %> · <%= Rides.format_money(chosen.total_cents, @city.currency_symbol) %>
          </button>
        </section>
      </div>

      <%!-- Right: Dev-Only Greenlight Debug Panel --%>
      <aside class="inspector" data-testid="flag-inspector">
        <div class="inspector-head">
          <h3 class="inspector-label">
            <span class="debug-pill mono">DEBUG</span>
            <span>Flag Evaluations</span>
          </h3>
          <button type="button" phx-click="toggle_debug" class="inspector-toggle">
            <%= if @show_debug?, do: "Hide", else: "Show" %>
          </button>
        </div>

        <div :if={@show_debug?}>
          <div class="context-meta" data-testid="rider-context">
            <span class="mono"><%= @rider.email %></span>
            <span class="tag tag-neutral"><%= String.capitalize(@rider.tier) %></span>
            <span :if={@company} class="tag tag-neutral"><%= @company.name %></span>
            <span class="tag tag-neutral"><%= @city.name %></span>
          </div>

          <div class="flag-list">
            <div :for={key <- @flag_order} class="flag-item" data-testid={"inspector-#{key}"}>
              <% eval = Map.fetch!(@flags, key) %>
              <div class="flag-line">
                <span class="flag-name mono">
                  <span class={["dot", if(eval.enabled, do: "dot-on", else: "dot-off")]}></span>
                  :<%= key %>
                </span>
                <span class="flag-reason"><%= eval.reason_label %></span>
              </div>
              <div :if={not is_nil(eval.payload)} class="flag-payload mono">
                <%= summarize_payload(eval.payload) %>
              </div>
            </div>
          </div>
        </div>
      </aside>
    </div>
    """
  end
end
