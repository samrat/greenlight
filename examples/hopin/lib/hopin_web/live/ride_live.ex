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
    companies = Accounts.list_companies()
    cities = Markets.list_cities()

    rider = List.first(riders)
    company = rider && rider.company
    city = (rider && rider.home_city) || List.first(cities)

    socket =
      socket
      |> assign(:page_title, "HopIn · Ride-Hailing Demo")
      |> assign(:riders, riders)
      |> assign(:companies, companies)
      |> assign(:cities, cities)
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
    city = (rider && rider.home_city) || socket.assigns.city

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
  def handle_event("select_company", %{"company_id" => ""}, socket) do
    socket =
      socket
      |> assign(:company, nil)
      |> assign(:active_trip, nil)
      |> recompute_state()

    {:noreply, socket}
  end

  def handle_event("select_company", %{"company_id" => company_id}, socket) do
    company = Enum.find(socket.assigns.companies, &(&1.id == company_id))

    socket =
      socket
      |> assign(:company, company)
      |> assign(:active_trip, nil)
      |> recompute_state()

    {:noreply, socket}
  end

  @impl true
  def handle_event("select_city", %{"city_id" => city_id}, socket) do
    city = Enum.find(socket.assigns.cities, &(&1.id == city_id)) || socket.assigns.city

    socket =
      socket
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
                <%= r.name %> · <%= String.capitalize(r.tier) %>
              </option>
            </select>
          </form>

          <form id="company-switcher-form" phx-change="select_company" class="switcher">
            <label for="company-select" class="switcher-label">Company</label>
            <select id="company-select" name="company_id" class="switcher-select">
              <option value="" selected={is_nil(@company)}>Personal</option>
              <option
                :for={co <- @companies}
                value={co.id}
                selected={@company && co.id == @company.id}
              >
                <%= co.name %>
              </option>
            </select>
          </form>

          <form id="city-switcher-form" phx-change="select_city" class="switcher">
            <label for="city-select" class="switcher-label">City</label>
            <select id="city-select" name="city_id" class="switcher-select">
              <option :for={c <- @cities} value={c.id} selected={c.id == @city.id}>
                <%= c.name %>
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

          <div class="route-summary" data-testid="eta-map">
            <div class="route-endpoints">
              <strong><%= @route.pickup %></strong>
              <span class={["route-line", @flags[:live_eta_v2].enabled && "v2"]}></span>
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
