defmodule Greenlight.Web.DashboardLive do
  @moduledoc """
  Standalone, self-contained Phoenix LiveView dashboard for `Greenlight`.

  Includes:
    * **Flags view** — Global switch, Live Eval Telemetry + stale-flag health,
      searchable entity ON/OFF overrides, reusable Segments attach/detach,
      runtime targeting rules, percentage rollout, and a live evaluation simulator.
    * **Segments view** — Create and manage reusable cohorts combining hand-picked
      entity members and attribute rules.
    * **By Entity view** — Inspect and toggle every flag for a single user/team/org.
  """

  use Phoenix.LiveView

  @rule_op_options [
    {"equals", "equals"},
    {"not equals", "not_equals"},
    {"ends with", "ends_with"},
    {"starts with", "starts_with"},
    {"contains", "contains"},
    {"in (comma-separated)", "in"}
  ]

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket) do
      if pubsub = Greenlight.pubsub() do
        Phoenix.PubSub.subscribe(pubsub, Greenlight.topic())
      end
    end

    entities = Greenlight.entities()

    default_entity_type =
      case entities do
        [first | _] -> first.type
        [] -> nil
      end

    rule_field_options = Greenlight.rule_field_options()

    default_rule_field =
      case rule_field_options do
        [{_label, val} | _] -> val
        [] -> ""
      end

    flags = Greenlight.list_flags()
    segments = Greenlight.list_segments()

    selected_key =
      case flags do
        [first | _] -> first.key
        [] -> nil
      end

    selected_segment_key =
      case segments do
        [first | _] -> first.key
        [] -> nil
      end

    initial_lookup_results =
      if default_entity_type,
        do: Greenlight.search_entities(default_entity_type, "", 10),
        else: []

    title = Map.get(session, "greenlight_title", "Greenlight")
    back_link = Map.get(session, "greenlight_back_link")
    actor_resolver = Map.get(session, "greenlight_actor")
    mcp_enabled = Map.get(session, "greenlight_mcp_enabled", true)
    mcp_tokens = if mcp_enabled, do: Greenlight.list_mcp_tokens(), else: []

    socket =
      socket
      |> assign(:page_title, "#{title} · Feature Flags")
      |> assign(:title, title)
      |> assign(:back_link, back_link)
      |> assign(:actor_resolver, actor_resolver)
      |> assign(:mcp_enabled, mcp_enabled)
      |> assign(:base_path, nil)
      |> assign(:entities, entities)
      |> assign(:view_mode, "flags")
      |> assign(:flag_subtab, "targeting")
      |> assign(:editing_description, false)
      |> assign(:flags, flags)
      |> assign(:segments, segments)
      |> assign(:flag_filter, "")
      |> assign(:collapsed_groups, MapSet.new())
      |> assign(:selected_key, selected_key)
      |> assign(:selected_segment_key, selected_segment_key)
      |> assign(:notice, nil)
      # New flag form
      |> assign(:show_new_form, false)
      |> assign(:new_flag_key, "")
      |> assign(:new_flag_description, "")
      |> assign(:new_flag_error, nil)
      # New segment form
      |> assign(:show_new_segment_form, false)
      |> assign(:new_segment_key, "")
      |> assign(:new_segment_name, "")
      |> assign(:new_segment_description, "")
      |> assign(:new_segment_error, nil)
      # Override entity search (results shown only when typing)
      |> assign(:override_entity_type, default_entity_type)
      |> assign(:override_search, "")
      |> assign(:override_note, "")
      |> assign(:override_results, [])
      |> assign(:blocked_overrides, %{})
      |> assign(:blocked_search_entities, %{})
      # Segment member search (results shown only when typing)
      |> assign(:seg_entity_type, default_entity_type)
      |> assign(:seg_search, "")
      |> assign(:seg_results, [])
      # Rule builder (flags)
      |> assign(:rule_field_options, rule_field_options)
      |> assign(:rule_op_options, @rule_op_options)
      |> assign(:rule_field, default_rule_field)
      |> assign(:rule_op, "equals")
      |> assign(:rule_value, "")
      |> assign(:rule_error, nil)
      # Rule builder (segments)
      |> assign(:seg_rule_field, default_rule_field)
      |> assign(:seg_rule_op, "ends_with")
      |> assign(:seg_rule_value, "")
      |> assign(:seg_rule_error, nil)
      # Live simulator
      |> assign(:sim_searches, %{})
      |> assign(:sim_results, %{})
      |> assign(:sim_picks, %{})
      |> assign(:sim_result, nil)
      # By Entity matrix view
      |> assign(:lookup_entity_type, default_entity_type)
      |> assign(:lookup_search, "")
      |> assign(:lookup_results, initial_lookup_results)
      |> assign(:selected_entity, nil)
      |> assign(:related_entities, [])
      |> assign(:entity_flags, [])
      # Quick-jump fuzzy search palette (`/` shortcut)
      |> assign(:palette_open, false)
      |> assign(:palette_query, "")
      |> assign(:palette_results, [])
      |> assign(:palette_index, 0)
      # MCP Agent Leases modal
      |> assign(:mcp_modal_open, false)
      |> assign(:mcp_tokens, mcp_tokens)
      |> assign(:mcp_highlight_id, nil)
      |> assign(:mcp_minted_token, nil)
      |> assign(:mcp_form_label, "")
      |> assign(:mcp_form_scope, "all")
      |> assign(:mcp_form_access, "write")
      |> assign(:mcp_form_tools, "all")
      |> assign(:mcp_form_allow_entity_search, true)
      |> assign(:mcp_form_ttl, "60")
      |> assign(:mcp_form_error, nil)
      # Flag payloads & audit history
      |> assign(:payload_draft, "")
      |> assign(:payload_error, nil)
      |> assign(:audit_logs, [])
      # Shared confirmation modal
      |> assign(:pending_confirm, nil)
      |> sync_selected_assigns()
      |> recompute_simulation()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    base_path = URI.parse(uri).path
    socket = assign(socket, :base_path, base_path)

    view_mode =
      case Map.get(params, "tab") do
        mode when mode in ~w(flags segments entity) -> mode
        _ -> "flags"
      end

    socket =
      socket
      |> assign(:view_mode, view_mode)
      |> assign(:show_new_form, false)
      |> assign(:show_new_segment_form, false)
      |> assign(:palette_open, false)
      |> assign(:pending_confirm, nil)
      |> apply_url_params(view_mode, params)
      |> maybe_open_approval_modal(params)

    {:noreply, socket}
  end

  defp maybe_open_approval_modal(%{assigns: %{mcp_enabled: true}} = socket, %{"approve" => req_id})
       when is_binary(req_id) and req_id != "" do
    socket
    |> assign(:mcp_modal_open, true)
    |> assign(:mcp_highlight_id, req_id)
    |> assign(:mcp_tokens, Greenlight.list_mcp_tokens())
  end

  defp maybe_open_approval_modal(socket, _params), do: socket

  defp apply_url_params(socket, "flags", params) do
    flag_key =
      case Map.get(params, "flag") do
        key when is_binary(key) and key != "" ->
          if Enum.any?(socket.assigns.flags, &(&1.key == key)),
            do: key,
            else: socket.assigns.selected_key

        _ ->
          socket.assigns.selected_key
      end

    subtab =
      case Map.get(params, "section") do
        sec when sec in ~w(targeting rules payload history test) -> sec
        _ -> "targeting"
      end

    socket
    |> assign(:selected_key, flag_key)
    |> assign(:flag_subtab, subtab)
    |> assign(:editing_description, false)
    |> assign(:rule_error, nil)
    |> assign(:payload_error, nil)
    |> sync_selected_assigns()
    |> recompute_simulation()
  end

  defp apply_url_params(socket, "segments", params) do
    seg_key =
      case Map.get(params, "segment") do
        key when is_binary(key) and key != "" ->
          if Enum.any?(socket.assigns.segments, &(&1.key == key)),
            do: key,
            else: socket.assigns.selected_segment_key

        _ ->
          socket.assigns.selected_segment_key
      end

    seg_results =
      if is_binary(socket.assigns.seg_entity_type) and String.trim(socket.assigns.seg_search) != "",
        do: Greenlight.search_entities(socket.assigns.seg_entity_type, socket.assigns.seg_search, 8),
        else: []

    socket
    |> assign(:selected_segment_key, seg_key)
    |> assign(:seg_rule_error, nil)
    |> assign(:seg_results, seg_results)
    |> sync_selected_assigns()
  end

  defp apply_url_params(socket, "entity", params) do
    requested_type = Map.get(params, "entity_type")
    requested_id = Map.get(params, "entity_id")

    entity_type =
      if is_binary(requested_type) and valid_entity_type?(socket.assigns.entities, requested_type) do
        requested_type
      else
        socket.assigns.lookup_entity_type
      end

    lookup_results =
      if is_binary(entity_type),
        do: Greenlight.search_entities(entity_type, socket.assigns.lookup_search, 10),
        else: []

    socket =
      socket
      |> assign(:lookup_entity_type, entity_type)
      |> assign(:lookup_results, lookup_results)

    if is_binary(entity_type) and is_binary(requested_id) and requested_id != "" do
      case Greenlight.flags_for_entity(entity_type, requested_id) do
        {:ok, %{entity: entity, related_entities: related, flags: entity_flags}} ->
          socket
          |> assign(:selected_entity, entity)
          |> assign(:related_entities, related)
          |> assign(:entity_flags, entity_flags)

        {:error, :not_found} ->
          socket
          |> assign(:selected_entity, nil)
          |> assign(:related_entities, [])
          |> assign(:entity_flags, [])
      end
    else
      socket
      |> assign(:selected_entity, nil)
      |> assign(:related_entities, [])
      |> assign(:entity_flags, [])
    end
  end

  @impl true
  def handle_info({:greenlight_updated, _key}, socket) do
    {:noreply, reload_all(socket)}
  end

  def handle_info({:clear_notice, ref}, socket) do
    case socket.assigns[:notice] do
      %{ref: ^ref} -> {:noreply, assign(socket, :notice, nil)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # ---------------------------------------------------------------------------
  # Navigation & Filtering Events
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("dismiss-notice", _params, socket) do
    {:noreply, assign(socket, :notice, nil)}
  end

  # ---------------------------------------------------------------------------
  # Quick-Jump Fuzzy Search Palette (`/` shortcut)
  # ---------------------------------------------------------------------------

  def handle_event("open-palette", _params, socket) do
    results = build_palette_results(socket, "")

    {:noreply,
     socket
     |> assign(:pending_confirm, nil)
     |> assign(:palette_open, true)
     |> assign(:palette_query, "")
     |> assign(:palette_results, results)
     |> assign(:palette_index, 0)}
  end

  def handle_event("close-palette", _params, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  # ---------------------------------------------------------------------------
  # MCP Agent Leases Modal
  # ---------------------------------------------------------------------------

  def handle_event(event, _params, %{assigns: %{mcp_enabled: false}} = socket)
      when event in ["open-mcp-modal", "mint-mcp-token", "approve-mcp-token", "revoke-mcp-token"] do
    {:noreply, socket}
  end

  def handle_event("open-mcp-modal", _params, socket) do
    default_scope = socket.assigns.selected_key || "all"

    {:noreply,
     socket
     |> assign(:pending_confirm, nil)
     |> assign(:mcp_modal_open, true)
     |> assign(:mcp_tokens, Greenlight.list_mcp_tokens())
     |> assign(:mcp_minted_token, nil)
     |> assign(:mcp_form_scope, default_scope)
     |> assign(:mcp_form_error, nil)}
  end

  def handle_event("close-mcp-modal", _params, %{assigns: %{pending_confirm: %{}}} = socket) do
    {:noreply, socket}
  end

  def handle_event("close-mcp-modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:mcp_modal_open, false)
     |> assign(:mcp_highlight_id, nil)
     |> assign(:mcp_minted_token, nil)}
  end

  def handle_event("mint-mcp-token", params, socket) do
    label = String.trim(Map.get(params, "label", ""))
    scope = Map.get(params, "scope", "all")
    access = Map.get(params, "access", "write")
    tools_preset = Map.get(params, "tools_preset", "all")
    allow_entity_search = Map.get(params, "allow_entity_search") == "true"
    ttl = Map.get(params, "ttl_minutes", "60")

    perms =
      case access do
        "read" -> ["read"]
        "admin" -> ["read", "write", "admin"]
        _ -> ["read", "write"]
      end

    allowed_flags = if scope in ["", "all"], do: [], else: [scope]

    allowed_tools =
      case tools_preset do
        "rollout_only" -> ["set_rollout", "rollback_flag"]
        "overrides_only" -> ["set_override", "delete_override"]
        _ -> []
      end

    attrs = %{
      label: if(label == "", do: "Agent Lease", else: label),
      permissions: perms,
      allowed_flags: allowed_flags,
      allowed_tools: allowed_tools,
      allow_entity_search: allow_entity_search,
      ttl_minutes: ttl,
      created_by: current_actor_label(socket)
    }

    case Greenlight.create_mcp_token(attrs) do
      {:ok, record, raw_token} ->
        {:noreply,
         socket
         |> assign(:mcp_tokens, Greenlight.list_mcp_tokens())
         |> assign(:mcp_minted_token, %{raw: raw_token, record: record})
         |> assign(:mcp_form_label, "")
         |> assign(:mcp_form_error, nil)}

      {:error, cs} ->
        {:noreply, assign(socket, :mcp_form_error, format_changeset_error(cs))}
    end
  end

  def handle_event("approve-mcp-token", %{"id" => id}, socket) do
    case Greenlight.approve_mcp_token(id, actor: current_actor_label(socket)) do
      {:ok, approved} ->
        {:noreply,
         socket
         |> assign(:mcp_tokens, Greenlight.list_mcp_tokens())
         |> assign(:mcp_highlight_id, nil)
         |> set_notice(:success, "Approved MCP session elevation: #{approved.label}")}

      {:error, reason} ->
        {:noreply, set_notice(socket, :danger, "Could not approve request (#{reason}).")}
    end
  end

  def handle_event("revoke-mcp-token", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.mcp_tokens, &(to_string(&1.id) == to_string(id))) do
      nil ->
        {:noreply, socket}

      tok ->
        {:noreply,
         assign(socket, :pending_confirm, %{
           action: :revoke_mcp_token,
           id: tok.id,
           status: tok.status
         })}
    end
  end

  def handle_event("palette-search", %{"q" => q}, socket) do
    query = q || ""
    results = build_palette_results(socket, query)

    {:noreply,
     socket
     |> assign(:palette_query, query)
     |> assign(:palette_results, results)
     |> assign(:palette_index, 0)}
  end

  def handle_event("palette-keydown", %{"key" => "Escape"}, socket) do
    {:noreply, assign(socket, :palette_open, false)}
  end

  def handle_event("palette-keydown", %{"key" => "ArrowDown"}, socket) do
    count = length(socket.assigns.palette_results)
    next = if count == 0, do: 0, else: rem(socket.assigns.palette_index + 1, count)
    {:noreply, assign(socket, :palette_index, next)}
  end

  def handle_event("palette-keydown", %{"key" => "ArrowUp"}, socket) do
    count = length(socket.assigns.palette_results)
    next = if count == 0, do: 0, else: rem(socket.assigns.palette_index - 1 + count, count)
    {:noreply, assign(socket, :palette_index, next)}
  end

  def handle_event("palette-keydown", _params, socket), do: {:noreply, socket}

  def handle_event("palette-submit", _params, socket) do
    case Enum.at(socket.assigns.palette_results, socket.assigns.palette_index) do
      nil -> {:noreply, socket}
      item -> navigate_palette_item(socket, item)
    end
  end

  def handle_event("palette-select", %{"kind" => "flag", "key" => key}, socket) do
    navigate_palette_item(socket, %{kind: :flag, key: key})
  end

  def handle_event("palette-select", %{"kind" => "segment", "key" => key}, socket) do
    navigate_palette_item(socket, %{kind: :segment, key: key})
  end

  def handle_event("palette-select", %{"type" => type, "id" => id}, socket) do
    navigate_palette_item(socket, %{kind: :entity, entity_type: type, id: id})
  end

  def handle_event("switch-view", %{"mode" => mode}, socket)
      when mode in ~w(flags segments entity) do
    params =
      case mode do
        "flags" ->
          maybe_put(%{"tab" => "flags"}, "flag", socket.assigns.selected_key)

        "segments" ->
          maybe_put(%{"tab" => "segments"}, "segment", socket.assigns.selected_segment_key)

        "entity" ->
          base = maybe_put(%{"tab" => "entity"}, "entity_type", socket.assigns.lookup_entity_type)

          case socket.assigns.selected_entity do
            %{entity_type: t, id: id} -> Map.merge(base, %{"entity_type" => t, "entity_id" => id})
            _ -> base
          end
      end

    {:noreply, push_dashboard_patch(socket, params)}
  end

  def handle_event("filter-flags", %{"q" => q}, socket) do
    {:noreply, assign(socket, :flag_filter, q || "")}
  end

  def handle_event("toggle-group", %{"group" => group_id}, socket) do
    collapsed = socket.assigns.collapsed_groups

    next =
      if MapSet.member?(collapsed, group_id),
        do: MapSet.delete(collapsed, group_id),
        else: MapSet.put(collapsed, group_id)

    {:noreply, assign(socket, :collapsed_groups, next)}
  end

  def handle_event("select-flag", %{"key" => key}, socket) do
    {:noreply, push_dashboard_patch(socket, %{"tab" => "flags", "flag" => key})}
  end

  def handle_event("switch-flag-subtab", %{"section" => section}, socket)
      when section in ~w(targeting rules payload history test) do
    params =
      %{"tab" => "flags", "section" => section}
      |> maybe_put("flag", socket.assigns.selected_key)

    {:noreply, push_dashboard_patch(socket, params)}
  end

  def handle_event("save-payload", %{"payload_json" => raw}, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        trimmed = String.trim(raw || "")

        case parse_optional_json(trimmed) do
          {:ok, value} ->
            case Greenlight.set_payload(key, value, actor: current_actor_label(socket)) do
              {:ok, _} ->
                msg =
                  if is_nil(value),
                    do: "Cleared default payload for :#{key}",
                    else: "Saved default payload for :#{key}"

                {:noreply,
                 socket
                 |> assign(:payload_error, nil)
                 |> reload_all()
                 |> set_notice(:success, msg)}

              {:error, cs} ->
                {:noreply, assign(socket, :payload_error, format_changeset_error(cs))}
            end

          {:error, msg} ->
            {:noreply,
             socket
             |> assign(:payload_draft, raw || "")
             |> assign(:payload_error, msg)}
        end
    end
  end

  def handle_event("clear-payload", _params, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        {:noreply, assign(socket, :pending_confirm, %{action: :clear_payload, key: key})}
    end
  end

  def handle_event(
        "save-override-payload",
        %{
          "entity_type" => type,
          "entity_id" => id,
          "enabled" => enabled_str,
          "payload_json" => raw
        },
        socket
      ) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        trimmed = String.trim(raw || "")
        enabled = enabled_str == "true"

        case parse_optional_json(trimmed) do
          {:ok, value} ->
            actor = current_actor_label(socket)

            case Greenlight.set_override(key, type, id, enabled,
                   payload: value,
                   actor: actor,
                   updated_by: actor
                 ) do
              {:ok, _} ->
                {:noreply,
                 socket
                 |> reload_all()
                 |> set_notice(:success, "Updated payload override for #{type}")}

              {:error, cs} ->
                {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
            end

          {:error, msg} ->
            {:noreply, set_notice(socket, :danger, msg)}
        end
    end
  end

  def handle_event("rollback-audit", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.audit_logs, &(to_string(&1.id) == to_string(id))) do
      nil ->
        {:noreply, socket}

      entry ->
        rollback_diff = Greenlight.preview_rollback_diff(entry.id)

        {:noreply,
         assign(socket, :pending_confirm, %{
           action: :rollback_audit,
           id: entry.id,
           diff: rollback_diff
         })}
    end
  end

  def handle_event("toggle-edit-description", _params, socket) do
    {:noreply, assign(socket, :editing_description, not socket.assigns.editing_description)}
  end

  def handle_event("reset-flag-stats", %{"key" => key}, socket) do
    case Enum.find(socket.assigns.flags, &(&1.key == key)) do
      nil ->
        {:noreply, socket}

      flag ->
        {:noreply, assign(socket, :pending_confirm, %{action: :reset_flag_stats, key: flag.key})}
    end
  end

  # ---------------------------------------------------------------------------
  # Flag CRUD & Global Toggle
  # ---------------------------------------------------------------------------

  def handle_event("toggle-new-form", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_new_form, not socket.assigns.show_new_form)
     |> assign(:new_flag_error, nil)}
  end

  def handle_event("create-flag", %{"key" => key, "description" => desc}, socket) do
    case Greenlight.create_flag(
           %{key: key, description: desc, enabled: false},
           actor: current_actor_label(socket)
         ) do
      {:ok, flag} ->
        {:noreply,
         socket
         |> assign(:show_new_form, false)
         |> assign(:new_flag_key, "")
         |> assign(:new_flag_description, "")
         |> assign(:new_flag_error, nil)
         |> assign(:selected_key, flag.key)
         |> reload_all()
         |> set_notice(:success, "Created flag :#{flag.key}")}

      {:error, cs} ->
        {:noreply,
         socket
         |> assign(:new_flag_key, key)
         |> assign(:new_flag_description, desc)
         |> assign(:new_flag_error, format_changeset_error(cs))}
    end
  end

  def handle_event("toggle-global", %{"key" => key}, socket) do
    case Enum.find(socket.assigns.flags, &(&1.key == key)) do
      nil ->
        {:noreply, socket}

      flag ->
        {:noreply,
         assign(socket, :pending_confirm, %{
           action: :toggle_global,
           key: flag.key,
           next_enabled: not flag.enabled
         })}
    end
  end

  def handle_event("cancel-confirm", _params, socket) do
    {:noreply, assign(socket, :pending_confirm, nil)}
  end

  def handle_event("confirm-action", _params, socket) do
    case socket.assigns.pending_confirm do
      nil ->
        {:noreply, socket}

      pending ->
        execute_confirmed_action(pending, assign(socket, :pending_confirm, nil))
    end
  end

  def handle_event("save-description", %{"description" => desc}, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        case Greenlight.update_flag(key, %{description: desc}, actor: current_actor_label(socket)) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:editing_description, false)
             |> reload_all()
             |> set_notice(:success, "Updated description for :#{key}")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("delete-flag", %{"key" => key}, socket) do
    cond do
      Greenlight.known_flag?(key) ->
        {:noreply, set_notice(socket, :danger, "Registered code flags cannot be deleted.")}

      Enum.any?(socket.assigns.flags, &(&1.key == key)) ->
        {:noreply, assign(socket, :pending_confirm, %{action: :delete_flag, key: key})}

      true ->
        {:noreply, socket}
    end
  end

  # ---------------------------------------------------------------------------
  # Flag <-> Segment Attachment
  # ---------------------------------------------------------------------------

  def handle_event("attach-segment", %{"segment_key" => seg_key}, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        case Greenlight.attach_segment(key, seg_key, actor: current_actor_label(socket)) do
          {:ok, _} ->
            {:noreply,
             socket
             |> reload_all()
             |> set_notice(:success, "Attached @#{seg_key} to :#{key}")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("detach-segment", %{"segment_key" => seg_key}, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        case Greenlight.detach_segment(key, seg_key, actor: current_actor_label(socket)) do
          {:ok, _} ->
            {:noreply,
             socket
             |> reload_all()
             |> set_notice(:success, "Detached @#{seg_key} from :#{key}")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Segments CRUD, Members & Rules
  # ---------------------------------------------------------------------------

  def handle_event("toggle-new-segment-form", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_new_segment_form, not socket.assigns.show_new_segment_form)
     |> assign(:new_segment_error, nil)}
  end

  def handle_event(
        "create-segment",
        %{"key" => key, "name" => name, "description" => desc},
        socket
      ) do
    case Greenlight.create_segment(%{key: key, name: name, description: desc}) do
      {:ok, seg} ->
        {:noreply,
         socket
         |> assign(:show_new_segment_form, false)
         |> assign(:new_segment_key, "")
         |> assign(:new_segment_name, "")
         |> assign(:new_segment_description, "")
         |> assign(:new_segment_error, nil)
         |> assign(:selected_segment_key, seg.key)
         |> reload_all()
         |> set_notice(:success, "Created segment @#{seg.key}")}

      {:error, cs} ->
        {:noreply,
         socket
         |> assign(:new_segment_key, key)
         |> assign(:new_segment_name, name)
         |> assign(:new_segment_description, desc)
         |> assign(:new_segment_error, format_changeset_error(cs))}
    end
  end

  def handle_event("select-segment", %{"key" => key}, socket) do
    {:noreply, push_dashboard_patch(socket, %{"tab" => "segments", "segment" => key})}
  end

  def handle_event("delete-segment", %{"key" => key}, socket) do
    if Enum.any?(socket.assigns.segments, &(&1.key == key)) do
      {:noreply, assign(socket, :pending_confirm, %{action: :delete_segment, key: key})}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set-seg-entity-type", %{"type" => type}, socket) do
    if valid_entity_type?(socket.assigns.entities, type) do
      results =
        if String.trim(socket.assigns.seg_search) != "",
          do: Greenlight.search_entities(type, socket.assigns.seg_search, 8),
          else: []

      {:noreply, socket |> assign(:seg_entity_type, type) |> assign(:seg_results, results)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("search-seg-entities", %{"q" => q}, socket) do
    query = q || ""

    results =
      if is_binary(socket.assigns.seg_entity_type) and String.trim(query) != "",
        do: Greenlight.search_entities(socket.assigns.seg_entity_type, query, 8),
        else: []

    {:noreply, socket |> assign(:seg_search, query) |> assign(:seg_results, results)}
  end

  def handle_event("add-segment-member", %{"entity_type" => type, "entity_id" => id}, socket) do
    case socket.assigns.selected_segment_key do
      nil ->
        {:noreply, socket}

      seg_key ->
        case Greenlight.add_segment_member(seg_key, type, id) do
          {:ok, _} ->
            {:noreply,
             socket
             |> reload_all()
             |> set_notice(:success, "Added #{type} to @#{seg_key}")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("remove-segment-member", %{"entity_type" => type, "entity_id" => id}, socket) do
    case socket.assigns.selected_segment_key do
      nil ->
        {:noreply, socket}

      seg_key ->
        case Greenlight.remove_segment_member(seg_key, type, id) do
          {:ok, _} ->
            {:noreply,
             socket
             |> reload_all()
             |> set_notice(:success, "Removed #{type} from @#{seg_key}")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("update-seg-rule-draft", params, socket) do
    {:noreply,
     socket
     |> assign(:seg_rule_field, Map.get(params, "field", socket.assigns.seg_rule_field))
     |> assign(:seg_rule_op, Map.get(params, "op", socket.assigns.seg_rule_op))
     |> assign(:seg_rule_value, Map.get(params, "value", socket.assigns.seg_rule_value))
     |> assign(:seg_rule_error, nil)}
  end

  def handle_event("add-segment-rule", %{"field" => field, "op" => op, "value" => value}, socket) do
    case socket.assigns.selected_segment_key do
      nil ->
        {:noreply, socket}

      seg_key ->
        case Greenlight.add_segment_rule(seg_key, %{field: field, op: op, value: value}) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:seg_rule_value, "")
             |> assign(:seg_rule_error, nil)
             |> reload_all()
             |> set_notice(:success, "Added rule to @#{seg_key}")}

          {:error, cs} ->
            {:noreply, assign(socket, :seg_rule_error, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("remove-segment-rule", %{"rule_id" => rule_id}, socket) do
    case socket.assigns.selected_segment_key do
      nil ->
        {:noreply, socket}

      seg_key ->
        case Greenlight.remove_segment_rule(seg_key, rule_id) do
          {:ok, _} ->
            {:noreply, socket |> reload_all() |> set_notice(:success, "Removed segment rule")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Overrides, Rules, Rollout, Simulator & Entity Matrix Events
  # ---------------------------------------------------------------------------

  def handle_event("set-override-entity-type", %{"type" => type}, socket) do
    if valid_entity_type?(socket.assigns.entities, type) do
      results =
        if String.trim(socket.assigns.override_search) != "",
          do: Greenlight.search_entities(type, socket.assigns.override_search, 8),
          else: []

      blocked_search = compute_blocked_search_entities(socket.assigns.selected_flag, results)

      {:noreply,
       socket
       |> assign(:override_entity_type, type)
       |> assign(:override_results, results)
       |> assign(:blocked_search_entities, blocked_search)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("search-override-entities", params, socket) do
    q = Map.get(params, "q", "")
    note = Map.get(params, "note", socket.assigns.override_note)

    results =
      if is_binary(socket.assigns.override_entity_type) and String.trim(q) != "",
        do: Greenlight.search_entities(socket.assigns.override_entity_type, q, 8),
        else: []

    blocked_search = compute_blocked_search_entities(socket.assigns.selected_flag, results)

    {:noreply,
     socket
     |> assign(:override_search, q)
     |> assign(:override_note, note)
     |> assign(:override_results, results)
     |> assign(:blocked_search_entities, blocked_search)}
  end

  def handle_event(
        "set-override",
        %{"entity_type" => type, "entity_id" => id, "enabled" => enabled_str} = params,
        socket
      ) do
    key = Map.get(params, "flag_key") || socket.assigns.selected_key
    enabled = enabled_str == "true"
    note = Map.get(params, "note") || socket.assigns.override_note
    actor = current_actor_label(socket)

    case Greenlight.set_override(key, type, id, enabled,
           note: note,
           updated_by: actor,
           actor: actor
         ) do
      {:ok, _} ->
        {notice_kind, notice_msg} =
          if enabled do
            case Greenlight.blocked_prerequisites_for_entities(key, [{type, id}]) do
              %{{^type, ^id} => req_key} ->
                {:warn,
                 "Saved ON override on :#{key}, but it's blocked while :#{req_key} is OFF for this #{type}"}

              _ ->
                {:success, "Enabled :#{key} for #{type}"}
            end
          else
            {:success, "Disabled :#{key} for #{type}"}
          end

        {:noreply,
         socket
         |> assign(:override_search, "")
         |> assign(:override_results, [])
         |> assign(:blocked_search_entities, %{})
         |> assign(:override_note, "")
         |> reload_all()
         |> set_notice(notice_kind, notice_msg)}

      {:error, cs} ->
        {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
    end
  end

  def handle_event(
        "delete-override",
        %{"entity_type" => type, "entity_id" => id} = params,
        socket
      ) do
    key = Map.get(params, "flag_key") || socket.assigns.selected_key
    {:ok, _} = Greenlight.delete_override(key, type, id, actor: current_actor_label(socket))

    {:noreply,
     socket
     |> reload_all()
     |> set_notice(:success, "Removed #{type} override on :#{key}")}
  end

  def handle_event("update-rule-draft", params, socket) do
    {:noreply,
     socket
     |> assign(:rule_field, Map.get(params, "field", socket.assigns.rule_field))
     |> assign(:rule_op, Map.get(params, "op", socket.assigns.rule_op))
     |> assign(:rule_value, Map.get(params, "value", socket.assigns.rule_value))
     |> assign(:rule_error, nil)}
  end

  def handle_event("add-rule", %{"field" => field, "op" => op, "value" => value}, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        case Greenlight.add_rule(key, %{field: field, op: op, value: value},
               actor: current_actor_label(socket)
             ) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:rule_value, "")
             |> assign(:rule_error, nil)
             |> reload_all()
             |> set_notice(:success, "Added targeting rule to :#{key}")}

          {:error, cs} ->
            {:noreply, assign(socket, :rule_error, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("remove-rule", %{"rule_id" => rule_id}, socket) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        case Greenlight.remove_rule(key, rule_id, actor: current_actor_label(socket)) do
          {:ok, _} ->
            {:noreply, socket |> reload_all() |> set_notice(:success, "Removed targeting rule")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  def handle_event(
        "save-rollout",
        %{"rollout_percentage" => pct_str, "rollout_by" => by},
        socket
      ) do
    case socket.assigns.selected_key do
      nil ->
        {:noreply, socket}

      key ->
        pct =
          case Integer.parse(to_string(pct_str)) do
            {n, _} -> max(0, min(100, n))
            :error -> 0
          end

        case Greenlight.update_flag(
               key,
               %{rollout_percentage: pct, rollout_by: by},
               actor: current_actor_label(socket)
             ) do
          {:ok, _} ->
            {:noreply,
             socket
             |> reload_all()
             |> set_notice(:success, "Updated rollout to #{pct}% by #{by}")}

          {:error, cs} ->
            {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
        end
    end
  end

  def handle_event("sim-search", %{"entity_type" => type, "q" => q}, socket) do
    results =
      if String.trim(q) == "", do: [], else: Greenlight.search_entities(type, q, 6)

    {:noreply,
     socket
     |> assign(:sim_searches, Map.put(socket.assigns.sim_searches, type, q))
     |> assign(:sim_results, Map.put(socket.assigns.sim_results, type, results))}
  end

  def handle_event("sim-pick", %{"entity_type" => type, "id" => id, "label" => label}, socket) do
    {:noreply,
     socket
     |> assign(:sim_picks, Map.put(socket.assigns.sim_picks, type, %{id: id, label: label}))
     |> assign(:sim_searches, Map.delete(socket.assigns.sim_searches, type))
     |> assign(:sim_results, Map.delete(socket.assigns.sim_results, type))
     |> recompute_simulation()}
  end

  def handle_event("sim-clear", %{"entity_type" => type}, socket) do
    {:noreply,
     socket
     |> assign(:sim_picks, Map.delete(socket.assigns.sim_picks, type))
     |> recompute_simulation()}
  end

  def handle_event("set-lookup-entity-type", %{"type" => type}, socket) do
    if valid_entity_type?(socket.assigns.entities, type) do
      results = Greenlight.search_entities(type, socket.assigns.lookup_search, 10)

      {:noreply,
       socket
       |> assign(:lookup_entity_type, type)
       |> assign(:lookup_results, results)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("search-lookup-entities", %{"q" => q}, socket) do
    results =
      if is_binary(socket.assigns.lookup_entity_type),
        do: Greenlight.search_entities(socket.assigns.lookup_entity_type, q, 10),
        else: []

    {:noreply,
     socket
     |> assign(:lookup_search, q || "")
     |> assign(:lookup_results, results)}
  end

  def handle_event("select-lookup-entity", %{"type" => type, "id" => id}, socket) do
    {:noreply,
     push_dashboard_patch(socket, %{
       "tab" => "entity",
       "entity_type" => type,
       "entity_id" => id
     })}
  end

  # ---------------------------------------------------------------------------
  # Render
  # ---------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <div id="gl-root">
      <style>
        #gl-root {
          --gl-bg: #f8fafc;
          --gl-card: #ffffff;
          --gl-subtle: #f1f5f9;
          --gl-border: #e2e8f0;
          --gl-border-strong: #cbd5e1;
          --gl-text: #0f172a;
          --gl-muted: #64748b;
          --gl-accent: #10b981;
          --gl-accent-hover: #059669;
          --gl-accent-soft: rgba(16, 185, 129, 0.12);
          --gl-accent-text: #047857;
          --gl-warn-soft: rgba(245, 158, 11, 0.14);
          --gl-warn-text: #b45309;
          --gl-danger: #ef4444;
          --gl-danger-soft: rgba(239, 68, 68, 0.12);
          --gl-danger-text: #b91c1c;
          --gl-info-soft: rgba(14, 165, 233, 0.12);
          --gl-info-text: #0369a1;
          --gl-purple-soft: rgba(139, 92, 246, 0.12);
          --gl-purple-text: #6d28d9;
          --gl-shadow: 0 1px 2px rgba(15, 23, 42, 0.05);
          min-height: 100vh;
          background: var(--gl-bg);
          color: var(--gl-text);
          font-family: -apple-system, BlinkMacSystemFont, "Inter", "Segoe UI", Roboto, sans-serif;
          font-size: 13px;
          line-height: 1.45;
          -webkit-font-smoothing: antialiased;
        }
        html.dark #gl-root {
          --gl-bg: #090d16;
          --gl-card: #111827;
          --gl-subtle: #1e293b;
          --gl-border: #1f2937;
          --gl-border-strong: #334155;
          --gl-text: #f8fafc;
          --gl-muted: #94a3b8;
          --gl-accent: #10b981;
          --gl-accent-hover: #34d399;
          --gl-accent-soft: rgba(16, 185, 129, 0.16);
          --gl-accent-text: #34d399;
          --gl-warn-soft: rgba(245, 158, 11, 0.16);
          --gl-warn-text: #fbbf24;
          --gl-danger-soft: rgba(239, 68, 68, 0.16);
          --gl-danger-text: #f87171;
          --gl-info-soft: rgba(56, 189, 248, 0.15);
          --gl-info-text: #38bdf8;
          --gl-purple-soft: rgba(167, 139, 250, 0.16);
          --gl-purple-text: #c4b5fd;
          --gl-shadow: 0 1px 3px rgba(0, 0, 0, 0.35);
        }
        #gl-root *, #gl-root *::before, #gl-root *::after { box-sizing: border-box; }
        #gl-root .gl-mono { font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; }
        #gl-root .gl-header {
          position: sticky; top: 0; z-index: 30;
          background: var(--gl-card);
          border-bottom: 1px solid var(--gl-border);
        }
        #gl-root .gl-header-inner {
          max-width: 1200px; margin: 0 auto; padding: 12px 20px;
          display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px;
        }
        #gl-root .gl-brand { display: flex; align-items: center; gap: 10px; }
        #gl-root .gl-dot {
          width: 10px; height: 10px; border-radius: 9999px;
          background: var(--gl-accent);
          box-shadow: 0 0 0 3px var(--gl-accent-soft);
          display: inline-block;
        }
        #gl-root .gl-title { font-size: 15px; font-weight: 700; margin: 0; letter-spacing: -0.01em; }
        #gl-root .gl-back { color: var(--gl-muted); text-decoration: none; font-size: 12px; font-weight: 500; }
        #gl-root .gl-back:hover { color: var(--gl-text); }
        #gl-root .gl-sep { color: var(--gl-border-strong); }
        #gl-root .gl-main { max-width: 1200px; margin: 0 auto; padding: 20px; }
        #gl-root .gl-grid { display: grid; grid-template-columns: 320px minmax(0, 1fr); gap: 20px; align-items: start; }
        #gl-root .gl-two-col { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 16px; }
        #gl-root .gl-stats-strip {
          display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)) auto; gap: 12px;
          margin-top: 14px; padding-top: 14px; border-top: 1px solid var(--gl-border); align-items: center;
        }
        @media (max-width: 900px) {
          #gl-root .gl-grid, #gl-root .gl-two-col, #gl-root .gl-stats-strip { grid-template-columns: 1fr; }
        }
        #gl-root .gl-card {
          background: var(--gl-card);
          border: 1px solid var(--gl-border);
          border-radius: 12px;
          padding: 18px;
          box-shadow: var(--gl-shadow);
          margin-bottom: 16px;
        }
        #gl-root .gl-card-title { font-size: 14px; font-weight: 600; margin: 0 0 2px 0; }
        #gl-root .gl-muted { color: var(--gl-muted); font-size: 12px; }
        #gl-root .gl-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap; }
        #gl-root .gl-row-start { display: flex; align-items: flex-start; justify-content: space-between; gap: 10px; }
        #gl-root .gl-flex { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
        #gl-root .gl-stack { display: flex; flex-direction: column; gap: 8px; }
        #gl-root .gl-input, #gl-root .gl-select {
          width: 100%; padding: 7px 10px; border-radius: 8px;
          border: 1px solid var(--gl-border);
          background: var(--gl-bg); color: var(--gl-text);
          font-size: 12.5px; outline: none;
        }
        #gl-root .gl-input:focus, #gl-root .gl-select:focus {
          border-color: var(--gl-accent);
          box-shadow: 0 0 0 2px var(--gl-accent-soft);
        }
        #gl-root .gl-btn {
          display: inline-flex; align-items: center; justify-content: center; gap: 6px;
          padding: 6px 12px; border-radius: 8px; font-size: 12px; font-weight: 600;
          border: 1px solid var(--gl-border); background: var(--gl-card); color: var(--gl-text);
          cursor: pointer; transition: all 0.12s ease; white-space: nowrap;
        }
        #gl-root .gl-btn:hover { background: var(--gl-subtle); }
        #gl-root .gl-btn-primary {
          background: var(--gl-accent); border-color: var(--gl-accent); color: #ffffff;
        }
        #gl-root .gl-btn-primary:hover { background: var(--gl-accent-hover); border-color: var(--gl-accent-hover); }
        #gl-root .gl-btn-allow {
          border-color: rgba(16, 185, 129, 0.4); background: var(--gl-accent-soft); color: var(--gl-accent-text);
        }
        #gl-root .gl-btn-allow:hover { background: rgba(16, 185, 129, 0.22); }
        #gl-root .gl-btn-deny {
          border-color: rgba(239, 68, 68, 0.4); background: var(--gl-danger-soft); color: var(--gl-danger-text);
        }
        #gl-root .gl-btn-deny:hover { background: rgba(239, 68, 68, 0.22); }
        #gl-root .gl-btn-ghost {
          background: transparent; border-color: transparent; color: var(--gl-muted);
        }
        #gl-root .gl-btn-ghost:hover {
          background: var(--gl-subtle); border-color: var(--gl-border); color: var(--gl-text);
        }
        #gl-root .gl-btn-sm { padding: 4px 9px; font-size: 11.5px; border-radius: 6px; }
        #gl-root .gl-seg {
          display: inline-flex; flex-wrap: wrap; max-width: 100%; background: var(--gl-subtle);
          border: 1px solid var(--gl-border); border-radius: 8px; padding: 2px; gap: 2px;
        }
        #gl-root .gl-seg button {
          border: none; background: transparent; color: var(--gl-muted);
          padding: 4px 10px; border-radius: 6px; font-size: 12px; font-weight: 600;
          cursor: pointer; white-space: nowrap;
        }
        #gl-root .gl-seg button.is-active {
          background: var(--gl-card); color: var(--gl-text); box-shadow: var(--gl-shadow);
        }
        #gl-root .gl-seg button.is-allow { background: var(--gl-accent); color: #fff; }
        #gl-root .gl-seg button.is-deny { background: var(--gl-danger); color: #fff; }
        #gl-root .gl-badge {
          display: inline-flex; align-items: center; gap: 4px; padding: 2px 7px; border-radius: 9999px;
          font-size: 10.5px; font-weight: 600; background: var(--gl-subtle); color: var(--gl-muted);
        }
        #gl-root .gl-badge-on { background: var(--gl-accent-soft); color: var(--gl-accent-text); }
        #gl-root .gl-badge-warn { background: var(--gl-warn-soft); color: var(--gl-warn-text); }
        #gl-root .gl-badge-deny { background: var(--gl-danger-soft); color: var(--gl-danger-text); }
        #gl-root .gl-badge-info { background: var(--gl-info-soft); color: var(--gl-info-text); }
        #gl-root .gl-badge-purple { background: var(--gl-purple-soft); color: var(--gl-purple-text); }
        #gl-root .gl-diff-badge {
          display: inline-flex; align-items: center; flex-wrap: wrap; gap: 4px;
          padding: 2px 7px; border-radius: 6px;
          font-size: 11px; font-weight: 500; line-height: 1.4;
          background: var(--gl-subtle); border: 1px solid var(--gl-border); color: var(--gl-text);
          max-width: 100%; word-break: break-word;
        }
        #gl-root .gl-diff-add {
          background: var(--gl-accent-soft); border-color: rgba(16, 185, 129, 0.35); color: var(--gl-accent-text);
        }
        #gl-root .gl-diff-del {
          background: var(--gl-danger-soft); border-color: rgba(239, 68, 68, 0.35); color: var(--gl-danger-text);
        }
        #gl-root .gl-diff-label {
          color: var(--gl-muted); font-weight: 600;
        }
        #gl-root .gl-diff-old {
          padding: 0 5px; border-radius: 4px;
          background: var(--gl-danger-soft); color: var(--gl-danger-text);
          text-decoration: line-through; text-decoration-color: rgba(239, 68, 68, 0.45);
        }
        #gl-root .gl-diff-new {
          padding: 0 5px; border-radius: 4px;
          background: var(--gl-accent-soft); color: var(--gl-accent-text);
        }
        #gl-root .gl-diff-arrow {
          color: var(--gl-muted); font-size: 10.5px;
        }
        #gl-root .gl-flag-item {
          background: var(--gl-card); border: 1px solid var(--gl-border); border-radius: 10px;
          padding: 12px 14px; cursor: pointer; transition: border-color 0.12s ease;
        }
        #gl-root .gl-flag-item:hover { border-color: var(--gl-border-strong); }
        #gl-root .gl-flag-item.is-selected {
          border-color: var(--gl-accent); box-shadow: 0 0 0 1px var(--gl-accent);
        }
        #gl-root .gl-group-block {
          display: flex; flex-direction: column; gap: 6px;
        }
        #gl-root .gl-group-header {
          display: flex; align-items: center; justify-content: space-between; width: 100%;
          border: none; background: transparent; padding: 6px 4px 2px;
          color: var(--gl-muted); font-size: 11px; font-weight: 700;
          text-transform: uppercase; letter-spacing: 0.05em; cursor: pointer;
        }
        #gl-root .gl-group-header:hover { color: var(--gl-text); }
        #gl-root .gl-req-badge {
          display: inline-flex; align-items: center; gap: 4px;
          padding: 2px 7px; border-radius: 6px;
          font-size: 11px; font-weight: 500; line-height: 1.35;
          background: var(--gl-subtle); border: 1px solid var(--gl-border); color: var(--gl-muted);
        }
        #gl-root .gl-req-badge.is-on {
          background: var(--gl-accent-soft); border-color: rgba(16, 185, 129, 0.35); color: var(--gl-accent-text);
        }
        #gl-root .gl-req-badge.is-off {
          background: var(--gl-warn-soft); border-color: rgba(245, 158, 11, 0.35); color: var(--gl-warn-text);
        }
        #gl-root .gl-req-btn {
          cursor: pointer; transition: border-color 0.12s ease, background 0.12s ease;
        }
        #gl-root .gl-req-btn:hover { border-color: var(--gl-border-strong); color: var(--gl-text); }
        #gl-root .gl-switch {
          position: relative; width: 38px; height: 21px; border-radius: 9999px; border: none;
          background: var(--gl-border-strong); cursor: pointer; transition: background 0.15s ease; flex-shrink: 0;
        }
        #gl-root .gl-switch.is-on { background: var(--gl-accent); }
        #gl-root .gl-switch::after {
          content: ""; position: absolute; top: 3px; left: 3px; width: 15px; height: 15px;
          border-radius: 9999px; background: #fff; transition: transform 0.15s ease;
        }
        #gl-root .gl-switch.is-on::after { transform: translateX(17px); }
        #gl-root .gl-list {
          border: 1px solid var(--gl-border); border-radius: 9px; overflow: hidden;
          background: var(--gl-bg);
        }
        #gl-root .gl-list-row {
          padding: 9px 12px; display: flex; align-items: center; justify-content: space-between;
          gap: 10px; flex-wrap: wrap; border-bottom: 1px solid var(--gl-border);
        }
        #gl-root .gl-list-row:last-child { border-bottom: none; }
        #gl-root .gl-list-btn {
          width: 100%; text-align: left; border: none; background: transparent; color: var(--gl-text);
          padding: 9px 12px; display: flex; align-items: center; justify-content: space-between;
          gap: 8px; cursor: pointer; border-bottom: 1px solid var(--gl-border); font-size: 12.5px;
        }
        #gl-root .gl-list-btn:last-child { border-bottom: none; }
        #gl-root .gl-list-btn:hover { background: var(--gl-subtle); }
        #gl-root .gl-list-btn.is-active { background: var(--gl-accent-soft); font-weight: 600; }
        #gl-root .gl-notice {
          position: fixed; right: 20px; bottom: 20px; z-index: 50;
          max-width: min(420px, calc(100vw - 40px));
          border-radius: 10px; padding: 9px 13px;
          background: var(--gl-card);
          box-shadow: 0 10px 28px rgba(15, 23, 42, 0.16);
          display: flex; align-items: center; justify-content: space-between; gap: 12px;
          font-size: 12.5px; font-weight: 500;
        }
        #gl-root .gl-notice-success {
          color: var(--gl-accent-text); border: 1px solid rgba(16, 185, 129, 0.45);
        }
        #gl-root .gl-notice-warn {
          color: var(--gl-warn-text); border: 1px solid rgba(245, 158, 11, 0.5);
        }
        #gl-root .gl-notice-danger {
          color: var(--gl-danger-text); border: 1px solid rgba(239, 68, 68, 0.45);
        }
        #gl-root .gl-empty {
          border: 1px dashed var(--gl-border-strong); border-radius: 9px;
          padding: 18px; text-align: center; color: var(--gl-muted); font-size: 12px;
        }
        #gl-root .gl-form-grid { display: grid; gap: 8px; }
        #gl-root .gl-section-label {
          font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.04em;
          color: var(--gl-muted); margin: 14px 0 8px 0;
        }
        #gl-root .gl-sim-result {
          margin-top: 12px; padding: 10px 12px; border-radius: 8px;
          display: flex; align-items: center; justify-content: space-between; font-size: 12px;
        }
        #gl-root .gl-sim-on { background: var(--gl-accent-soft); color: var(--gl-accent-text); }
        #gl-root .gl-sim-off { background: var(--gl-subtle); color: var(--gl-muted); }
        #gl-root .gl-textarea {
          width: 100%; border: 1px solid var(--gl-border-strong); background: var(--gl-bg);
          color: var(--gl-text); border-radius: 8px; padding: 10px 12px; font-size: 12px;
          font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
          line-height: 1.5; resize: vertical; outline: none;
        }
        #gl-root .gl-textarea:focus { border-color: var(--gl-accent); }
        #gl-root .gl-pre {
          margin: 8px 0 0 0; padding: 9px 11px; border-radius: 7px;
          background: var(--gl-card); border: 1px solid var(--gl-border);
          font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
          font-size: 11.5px; white-space: pre-wrap; word-break: break-word; color: var(--gl-text);
        }
        #gl-root .gl-subtabs {
          display: flex; align-items: center; gap: 4px; margin-bottom: 14px;
          border-bottom: 1px solid var(--gl-border); padding-bottom: 8px;
        }
        #gl-root .gl-subtab {
          border: none; background: transparent; color: var(--gl-muted);
          padding: 6px 12px; border-radius: 8px; font-size: 12.5px; font-weight: 600;
          cursor: pointer; display: inline-flex; align-items: center; gap: 6px;
        }
        #gl-root .gl-subtab:hover { background: var(--gl-subtle); color: var(--gl-text); }
        #gl-root .gl-subtab.is-active { background: var(--gl-card); color: var(--gl-text); box-shadow: var(--gl-shadow); border: 1px solid var(--gl-border); }
        #gl-root .gl-link-btn {
          border: none; background: transparent; color: var(--gl-muted);
          font-size: 11.5px; cursor: pointer; padding: 0; text-decoration: underline;
        }
        #gl-root .gl-link-btn:hover { color: var(--gl-text); }
        #gl-root .gl-stats-inline {
          margin-top: 12px; padding-top: 10px; border-top: 1px solid var(--gl-border);
          display: flex; align-items: center; justify-content: space-between; gap: 10px; flex-wrap: wrap;
          font-size: 12px; color: var(--gl-muted);
        }
        #gl-root .gl-eval-meter {
          display: inline-flex; align-items: center; gap: 7px;
          font-variant-numeric: tabular-nums;
        }
        #gl-root .gl-eval-count {
          color: var(--gl-text); font-weight: 600;
        }
        #gl-root .gl-eval-track {
          position: relative; display: inline-flex; width: 72px; height: 6px;
          border-radius: 9999px; background: var(--gl-border); overflow: hidden;
          flex-shrink: 0;
        }
        #gl-root .gl-eval-track-sm {
          width: 28px; height: 4px; vertical-align: middle; margin: 0 3px 1px 2px;
        }
        #gl-root .gl-eval-fill {
          height: 100%; border-radius: 9999px; background: var(--gl-accent);
          transition: width 0.25s ease;
        }
        #gl-root .gl-eval-pct {
          font-weight: 600; color: var(--gl-accent-text);
        }
        #gl-root .gl-eval-pct.is-zero {
          color: var(--gl-muted); font-weight: 500;
        }
        #gl-root .gl-bar {
          height: 5px; border-radius: 9999px; background: var(--gl-subtle); overflow: hidden; margin-top: 4px;
        }
        #gl-root .gl-bar-fill { height: 100%; background: var(--gl-accent); }
        #gl-root .gl-kbd {
          display: inline-flex; align-items: center; justify-content: center;
          min-width: 18px; height: 18px; padding: 0 5px; border-radius: 4px;
          font-size: 10.5px; font-weight: 700;
          background: var(--gl-subtle); border: 1px solid var(--gl-border-strong); color: var(--gl-muted);
        }
        #gl-root .gl-palette-backdrop {
          position: fixed; inset: 0; z-index: 60;
          background: rgba(15, 23, 42, 0.55); backdrop-filter: blur(2px);
          display: flex; align-items: flex-start; justify-content: center; padding: 10vh 16px 24px;
        }
        #gl-root .gl-palette-box {
          width: 100%; max-width: 580px; background: var(--gl-card);
          border: 1px solid var(--gl-border-strong); border-radius: 14px;
          box-shadow: 0 20px 50px rgba(0, 0, 0, 0.35); overflow: hidden;
        }
        #gl-root .gl-palette-head {
          display: flex; align-items: center; gap: 10px;
          padding: 12px 16px; border-bottom: 1px solid var(--gl-border);
        }
        #gl-root .gl-palette-input {
          flex: 1; border: none; background: transparent; color: var(--gl-text);
          font-size: 14px; outline: none;
        }
        #gl-root .gl-palette-list { max-height: 360px; overflow-y: auto; }
        #gl-root .gl-palette-row {
          padding: 10px 16px; display: flex; align-items: center; justify-content: space-between;
          gap: 10px; border-bottom: 1px solid var(--gl-border); cursor: pointer;
        }
        #gl-root .gl-palette-row:last-child { border-bottom: none; }
        #gl-root .gl-palette-row.is-highlighted { background: var(--gl-accent-soft); }
        #gl-root .gl-palette-row:hover { background: var(--gl-subtle); }
        #gl-root .gl-palette-row.is-highlighted:hover { background: var(--gl-accent-soft); }
        #gl-root .gl-palette-section {
          padding: 6px 16px; font-size: 10.5px; font-weight: 700; text-transform: uppercase;
          letter-spacing: 0.05em; color: var(--gl-muted); background: var(--gl-bg);
          border-bottom: 1px solid var(--gl-border);
        }
        #gl-root .gl-palette-foot {
          padding: 8px 16px; background: var(--gl-bg); border-top: 1px solid var(--gl-border);
          display: flex; align-items: center; justify-content: space-between;
          font-size: 11px; color: var(--gl-muted);
        }
      </style>

      <script id="gl-palette-kbd" phx-update="ignore">
        (function () {
          if (window.__glPaletteBound) return;
          window.__glPaletteBound = true;

          function focusPaletteInput() {
            requestAnimationFrame(function () {
              var input = document.getElementById("gl-palette-input");
              if (input && document.activeElement !== input) {
                input.focus();
                input.select();
              }
            });
          }

          var observer = new MutationObserver(function () {
            var input = document.getElementById("gl-palette-input");
            if (input && !input.dataset.glFocused) {
              input.dataset.glFocused = "1";
              focusPaletteInput();
            }
          });

          function attachObserver() {
            var root = document.getElementById("gl-root");
            if (root) observer.observe(root, { childList: true, subtree: true });
          }

          attachObserver();
          window.addEventListener("phx:page-loading-stop", attachObserver);

          window.addEventListener("keydown", function (e) {
            if (!document.getElementById("gl-root")) return;

            var tag = (e.target && e.target.tagName) ? e.target.tagName.toUpperCase() : "";
            var inInput = tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || (e.target && e.target.isContentEditable);
            var modal = document.getElementById("gl-palette-modal");
            var otherModal =
              document.getElementById("gl-mcp-modal") ||
              document.getElementById("gl-confirm-modal");

            if (e.key === "Escape" && modal) {
              var closeBtn = document.getElementById("close-palette-btn");
              if (closeBtn) closeBtn.click();
              return;
            }

            var isSlash = e.key === "/" && !inInput && !e.metaKey && !e.ctrlKey && !e.altKey;
            var isCmdK = e.metaKey && !e.ctrlKey && !e.altKey && e.key.toLowerCase() === "k";

            if ((isSlash || isCmdK) && !modal && !otherModal) {
              var openBtn = document.getElementById("open-palette-btn");
              if (openBtn) {
                e.preventDefault();
                openBtn.click();
              }
            }
          });
        })();
      </script>

      <%!-- Top Bar --%>
      <header class="gl-header">
        <div class="gl-header-inner">
          <div class="gl-brand">
            <%= if @back_link do %>
              <a href={@back_link["href"]} class="gl-back">← <%= @back_link["label"] %></a>
              <span class="gl-sep">/</span>
            <% end %>
            <span class="gl-dot"></span>
            <h1 class="gl-title"><%= @title %></h1>
            <span class="gl-badge"><%= length(@flags) %> flags</span>
          </div>

          <div class="gl-flex">
            <button
              type="button"
              id="open-palette-btn"
              phx-click="open-palette"
              class="gl-btn"
              title="Fuzzy search flags, segments, users & teams (press / or ⌘K)"
            >
              <span class="gl-muted">Search</span>
              <kbd class="gl-kbd">/</kbd>
            </button>

            <%= if @mcp_enabled do %>
              <% pending_mcp_count = Enum.count(@mcp_tokens, &(&1.status == :pending)) %>
              <button
                type="button"
                id="open-mcp-btn"
                phx-click="open-mcp-modal"
                class="gl-btn"
                title="Mint time-bounded, flag-scoped MCP agent leases or approve pending elevation requests"
              >
                <span>MCP Leases</span>
                <%= if pending_mcp_count > 0 do %>
                  <span id="mcp-pending-badge" class="gl-badge gl-badge-warn"><%= pending_mcp_count %></span>
                <% end %>
              </button>
            <% end %>

            <div id="flags-view-switcher" class="gl-seg">
              <button
                type="button"
                id="view-tab-flags"
                phx-click="switch-view"
                phx-value-mode="flags"
                class={if @view_mode == "flags", do: "is-active", else: ""}
              >
                Flags
              </button>
              <button
                type="button"
                id="view-tab-segments"
                phx-click="switch-view"
                phx-value-mode="segments"
                class={if @view_mode == "segments", do: "is-active", else: ""}
              >
                Segments (<%= length(@segments) %>)
              </button>
              <%= if @entities != [] do %>
                <button
                  type="button"
                  id="view-tab-entity"
                  phx-click="switch-view"
                  phx-value-mode="entity"
                  class={if @view_mode == "entity", do: "is-active", else: ""}
                >
                  <%= entity_tab_label(@entities) %>
                </button>
              <% end %>
            </div>

            <%= if @view_mode == "segments" do %>
              <button
                type="button"
                id="new-segment-btn"
                phx-click="toggle-new-segment-form"
                class="gl-btn gl-btn-primary"
              >
                + New Segment
              </button>
            <% else %>
              <button
                type="button"
                id="new-flag-btn"
                phx-click="toggle-new-form"
                class="gl-btn gl-btn-primary"
              >
                + New Flag
              </button>
            <% end %>
          </div>
        </div>
      </header>

      <main class="gl-main">
        <%!-- Notice Banner --%>
        <%= if @notice do %>
          <div id="flags-notice" class={"gl-notice gl-notice-#{@notice.kind}"}>
            <span><%= @notice.message %></span>
            <button
              type="button"
              phx-click="dismiss-notice"
              style="border:none;background:transparent;color:inherit;cursor:pointer;font-size:15px;line-height:1;"
            >
              &times;
            </button>
          </div>
        <% end %>

        <%!-- Create Flag Card --%>
        <%= if @show_new_form do %>
          <section id="new-flag-card" class="gl-card" style="border-color: var(--gl-accent);">
            <div class="gl-row" style="margin-bottom: 12px;">
              <h2 class="gl-card-title">Create Feature Flag</h2>
              <button type="button" phx-click="toggle-new-form" class="gl-btn gl-btn-sm">&times;</button>
            </div>

            <form
              id="create-flag-form"
              phx-submit="create-flag"
              class="gl-form-grid"
              style="grid-template-columns: minmax(180px, 1fr) minmax(220px, 2fr) auto;"
            >
              <input
                type="text"
                name="key"
                value={@new_flag_key}
                placeholder="flag_key (e.g. new_editor)"
                required
                class="gl-input gl-mono"
              />
              <input
                type="text"
                name="description"
                value={@new_flag_description}
                placeholder="What does this flag control?"
                class="gl-input"
              />
              <button type="submit" class="gl-btn gl-btn-primary">Create</button>
            </form>

            <%= if @new_flag_error do %>
              <p id="new-flag-error" style="color: var(--gl-danger-text); margin: 8px 0 0 0; font-size: 12px;">
                <%= @new_flag_error %>
              </p>
            <% end %>
          </section>
        <% end %>

        <%!-- Create Segment Card --%>
        <%= if @show_new_segment_form do %>
          <section id="new-segment-card" class="gl-card" style="border-color: var(--gl-accent);">
            <div class="gl-row" style="margin-bottom: 12px;">
              <h2 class="gl-card-title">Create Reusable Segment</h2>
              <button type="button" phx-click="toggle-new-segment-form" class="gl-btn gl-btn-sm">&times;</button>
            </div>

            <form
              id="create-segment-form"
              phx-submit="create-segment"
              class="gl-form-grid"
              style="grid-template-columns: 1fr 1fr 1.5fr auto;"
            >
              <input
                type="text"
                name="key"
                value={@new_segment_key}
                placeholder="key (e.g. beta_partners)"
                required
                class="gl-input gl-mono"
              />
              <input
                type="text"
                name="name"
                value={@new_segment_name}
                placeholder="Display name (e.g. Beta Partners)"
                required
                class="gl-input"
              />
              <input
                type="text"
                name="description"
                value={@new_segment_description}
                placeholder="Who belongs in this segment?"
                class="gl-input"
              />
              <button type="submit" class="gl-btn gl-btn-primary">Create</button>
            </form>

            <%= if @new_segment_error do %>
              <p id="new-segment-error" style="color: var(--gl-danger-text); margin: 8px 0 0 0; font-size: 12px;">
                <%= @new_segment_error %>
              </p>
            <% end %>
          </section>
        <% end %>

        <%!-- ===================== VIEW 1: FLAGS MASTER-DETAIL ===================== --%>
        <%= if @view_mode == "flags" do %>
          <% flags_by_key = Map.new(@flags, &{&1.key, &1}) %>
          <% visible_flags = filtered_flags(@flags, @flag_filter) %>
          <% flag_sections = Greenlight.group_flags(visible_flags) %>
          <div class="gl-grid">
            <%!-- Left Sidebar --%>
            <aside class="gl-stack">
              <form id="filter-flags-form" phx-change="filter-flags">
                <input
                  type="text"
                  name="q"
                  value={@flag_filter}
                  placeholder="Filter flags or groups..."
                  phx-debounce="150"
                  class="gl-input"
                />
              </form>

              <div id="flags-list" class="gl-stack">
                <%= for section <- flag_sections do %>
                  <% collapsed? =
                    not is_nil(section.id) and String.trim(@flag_filter) == "" and
                      MapSet.member?(@collapsed_groups, section.id) %>
                  <div
                    id={if section.id, do: "flag-group-#{section_dom_id(section.id)}", else: nil}
                    class="gl-group-block"
                  >
                    <%= if section.label do %>
                      <button
                        type="button"
                        id={"flag-group-toggle-#{section_dom_id(section.id)}"}
                        phx-click="toggle-group"
                        phx-value-group={section.id}
                        class="gl-group-header"
                      >
                        <span class="gl-flex" style="gap: 5px;">
                          <span aria-hidden="true"><%= if collapsed?, do: "▸", else: "▾" %></span>
                          <span><%= section.label %></span>
                        </span>
                        <span class="gl-badge" style="font-size: 10px;"><%= length(section.flags) %></span>
                      </button>
                    <% end %>

                    <%= unless collapsed? do %>
                      <%= for flag <- section.flags do %>
                        <% {badge_label, badge_class} = flag_status_badge(flag) %>
                        <div
                          id={"flag-row-#{flag.key}"}
                          phx-click="select-flag"
                          phx-value-key={flag.key}
                          class={"gl-flag-item #{if @selected_key == flag.key, do: "is-selected", else: ""}"}
                        >
                          <div class="gl-row-start">
                            <div style="min-width: 0;">
                              <div class="gl-flex">
                                <strong class="gl-mono" style="font-size: 12.5px;">:<%= flag.key %></strong>
                                <span class={"gl-badge #{badge_class}"}><%= badge_label %></span>
                                <%= if flag.health == :ready_to_cleanup do %>
                                  <span class="gl-badge gl-badge-warn" title="Globally ON with no overrides">
                                    Cleanup?
                                  </span>
                                <% end %>
                              </div>
                              <%= if flag.requires != [] do %>
                                <div class="gl-flex" style="margin-top: 5px; gap: 4px;">
                                  <%= for req_key <- flag.requires do %>
                                    <span
                                      id={"flag-req-badge-#{flag.key}-#{req_key}"}
                                      class={"gl-req-badge gl-mono #{prerequisite_badge_class(flags_by_key, req_key)}"}
                                      title={prerequisite_tooltip(flags_by_key, req_key)}
                                    >
                                      ↳ requires :<%= req_key %>
                                    </span>
                                  <% end %>
                                </div>
                              <% end %>
                              <%= if flag.description != "" do %>
                                <div class="gl-muted" style="margin-top: 4px;"><%= flag.description %></div>
                              <% end %>
                            </div>

                            <button
                              type="button"
                              id={"quick-toggle-#{flag.key}"}
                              phx-click="toggle-global"
                              phx-value-key={flag.key}
                              title={if flag.enabled, do: "Disable globally", else: "Enable globally"}
                              class={"gl-switch #{if flag.enabled, do: "is-on", else: ""}"}
                            />
                          </div>

                          <div class="gl-muted" style="margin-top: 8px; font-size: 11px;">
                            <%= length(flag.overrides) %> override<%= if length(flag.overrides) == 1, do: "", else: "s" %>
                            <%= if flag.segment_keys != [] do %>
                              · <%= length(flag.segment_keys) %> segment<%= if length(flag.segment_keys) == 1, do: "", else: "s" %>
                            <% end %>
                            · <%= length(flag.rules) %> rule<%= if length(flag.rules) == 1, do: "", else: "s" %>
                            <%= if flag.rollout_percentage > 0 do %>
                              · <%= flag.rollout_percentage %>%
                            <% end %>
                            ·
                            <%= if flag.stats.total > 0 do %>
                              <span
                                class="gl-eval-meter"
                                style="gap: 4px;"
                                title={"#{flag.stats.true_count} true · #{flag.stats.false_count} false"}
                              >
                                <span><%= flag.stats.total %> evals</span>
                                <span class="gl-eval-track gl-eval-track-sm">
                                  <span class="gl-eval-fill" style={"width: #{flag.stats.true_pct}%"}></span>
                                </span>
                                <span><%= flag.stats.true_pct %>%</span>
                              </span>
                            <% else %>
                              0 evals
                            <% end %>
                          </div>
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                <% end %>

                <%= if visible_flags == [] do %>
                  <div class="gl-empty">No matching flags.</div>
                <% end %>
              </div>
            </aside>

            <%!-- Right Detail Panel --%>
            <section>
              <%= if is_nil(@selected_flag) do %>
                <div class="gl-card">
                  <div class="gl-empty">Select a feature flag or create a new one to configure targeting.</div>
                </div>
              <% else %>
                <div id="flag-detail-panel">
                  <%!-- 1. Compact Header + Inline Click-to-Edit Description + Quiet Telemetry Line --%>
                  <div class="gl-card" style="margin-bottom: 12px;">
                    <div class="gl-row-start">
                      <div style="min-width: 0; flex: 1;">
                        <div class="gl-flex">
                          <h2 class="gl-mono" style="margin: 0; font-size: 16px;">:<%= @selected_flag.key %></h2>
                          <span class={"gl-badge #{if @selected_flag.registered?, do: "gl-badge-info", else: ""}"}>
                            <%= if @selected_flag.registered?, do: "Registered", else: "Custom" %>
                          </span>
                          <%= if @selected_flag.resolved_group do %>
                            <span id="flag-group-badge" class="gl-badge gl-badge-purple">
                              <%= Greenlight.format_group_label(@selected_flag.resolved_group) %>
                            </span>
                          <% end %>
                        </div>

                        <%= if @editing_description do %>
                          <form
                            phx-submit="save-description"
                            class="gl-form-grid"
                            style="grid-template-columns: 1fr auto auto; margin-top: 8px;"
                          >
                            <input
                              type="text"
                              name="description"
                              value={@selected_flag.description}
                              placeholder="What does this flag control?"
                              class="gl-input"
                            />
                            <button type="submit" class="gl-btn gl-btn-primary gl-btn-sm">Save</button>
                            <button type="button" phx-click="toggle-edit-description" class="gl-btn gl-btn-sm">
                              Cancel
                            </button>
                          </form>
                        <% else %>
                          <div class="gl-flex" style="margin-top: 4px;">
                            <%= if @selected_flag.description != "" do %>
                              <span class="gl-muted"><%= @selected_flag.description %></span>
                            <% end %>
                            <button
                              type="button"
                              phx-click="toggle-edit-description"
                              class="gl-link-btn"
                            >
                              <%= if @selected_flag.description != "", do: "Edit", else: "+ Add description" %>
                            </button>
                          </div>
                        <% end %>

                        <%= if @selected_flag.requires != [] or @selected_flag.required_by != [] do %>
                          <div id="flag-dependencies-strip" class="gl-flex" style="margin-top: 8px; gap: 6px;">
                            <%= for req_key <- @selected_flag.requires do %>
                              <button
                                type="button"
                                id={"detail-req-#{req_key}"}
                                phx-click="select-flag"
                                phx-value-key={req_key}
                                class={"gl-req-badge gl-req-btn gl-mono #{prerequisite_badge_class(flags_by_key, req_key)}"}
                                title={prerequisite_tooltip(flags_by_key, req_key)}
                              >
                                <span>↳ requires :<%= req_key %></span>
                                <span style="opacity: 0.78; font-size: 10px;">
                                  · <%= prerequisite_status_text(flags_by_key, req_key) %>
                                </span>
                              </button>
                            <% end %>

                            <%= for child_key <- @selected_flag.required_by do %>
                              <button
                                type="button"
                                id={"detail-dep-#{child_key}"}
                                phx-click="select-flag"
                                phx-value-key={child_key}
                                class="gl-req-badge gl-req-btn gl-mono"
                                title={"Dependent flag :#{child_key} requires :#{@selected_flag.key}"}
                              >
                                <span>required by :<%= child_key %> →</span>
                              </button>
                            <% end %>
                          </div>
                        <% end %>
                      </div>

                      <div class="gl-flex">
                        <button
                          type="button"
                          id="detail-global-toggle"
                          phx-click="toggle-global"
                          phx-value-key={@selected_flag.key}
                          class={"gl-btn #{if @selected_flag.enabled, do: "gl-btn-allow", else: ""}"}
                        >
                          <%= if @selected_flag.enabled, do: "Global: ON", else: "Global: OFF" %>
                        </button>

                        <%= unless @selected_flag.registered? do %>
                          <button
                            type="button"
                            id="delete-flag-btn"
                            phx-click="delete-flag"
                            phx-value-key={@selected_flag.key}
                            class="gl-btn gl-btn-deny"
                          >
                            Delete
                          </button>
                        <% end %>
                      </div>
                    </div>

                    <%!-- Quiet Single-Line Telemetry Strip --%>
                    <div id="flag-stats-strip" class="gl-stats-inline">
                      <div class="gl-flex" style="gap: 10px;">
                        <% {health_label, health_class} = health_badge(@selected_flag.health) %>
                        <span id="flag-health-badge" class={"gl-badge #{health_class}"}>
                          <%= health_label %>
                        </span>
                        <%= if @selected_flag.stats.total > 0 do %>
                          <span
                            class="gl-eval-meter"
                            title={"#{@selected_flag.stats.true_count} true · #{@selected_flag.stats.false_count} false"}
                          >
                            <span class="gl-mono gl-eval-count"><%= @selected_flag.stats.total %></span>
                            <span>evals</span>
                            <span class="gl-eval-track" aria-hidden="true">
                              <span
                                class="gl-eval-fill"
                                style={"width: #{@selected_flag.stats.true_pct}%"}
                              >
                              </span>
                            </span>
                            <span class={"gl-mono gl-eval-pct #{if @selected_flag.stats.true_pct == 0, do: "is-zero", else: ""}"}>
                              <%= @selected_flag.stats.true_pct %>% true
                            </span>
                          </span>
                          <span>·</span>
                          <span>last <%= format_relative_time(@selected_flag.stats.last_evaluated_at) %></span>
                        <% else %>
                          <span class="gl-mono">0 evals</span>
                        <% end %>
                      </div>

                      <button
                        type="button"
                        id="reset-stats-btn"
                        phx-click="reset-flag-stats"
                        phx-value-key={@selected_flag.key}
                        class="gl-link-btn"
                      >
                        Reset stats
                      </button>
                    </div>
                  </div>

                  <%!-- Sub-Tabs: Targeting | Rules & Rollout | Test --%>
                  <nav id="flag-detail-subtabs" class="gl-subtabs">
                    <button
                      type="button"
                      id="flag-subtab-targeting"
                      phx-click="switch-flag-subtab"
                      phx-value-section="targeting"
                      class={"gl-subtab #{if @flag_subtab == "targeting", do: "is-active", else: ""}"}
                    >
                      <span>Targeting</span>
                      <% targeting_count = length(@selected_flag.overrides) + length(@selected_flag.segment_keys) %>
                      <%= if targeting_count > 0 do %>
                        <span class="gl-badge"><%= targeting_count %></span>
                      <% end %>
                    </button>

                    <button
                      type="button"
                      id="flag-subtab-rules"
                      phx-click="switch-flag-subtab"
                      phx-value-section="rules"
                      class={"gl-subtab #{if @flag_subtab == "rules", do: "is-active", else: ""}"}
                    >
                      <span>Rules &amp; Rollout</span>
                      <%= if @selected_flag.rules != [] do %>
                        <span class="gl-badge"><%= length(@selected_flag.rules) %></span>
                      <% end %>
                      <%= if @selected_flag.rollout_percentage > 0 do %>
                        <span class="gl-badge gl-badge-warn"><%= @selected_flag.rollout_percentage %>%</span>
                      <% end %>
                    </button>

                    <button
                      type="button"
                      id="flag-subtab-payload"
                      phx-click="switch-flag-subtab"
                      phx-value-section="payload"
                      class={"gl-subtab #{if @flag_subtab == "payload", do: "is-active", else: ""}"}
                    >
                      <span>Payload</span>
                      <%= if not is_nil(@selected_flag.payload) or Enum.any?(@selected_flag.overrides, &(not is_nil(&1.payload))) do %>
                        <span class="gl-badge gl-badge-info">JSON</span>
                      <% end %>
                    </button>

                    <button
                      type="button"
                      id="flag-subtab-history"
                      phx-click="switch-flag-subtab"
                      phx-value-section="history"
                      class={"gl-subtab #{if @flag_subtab == "history", do: "is-active", else: ""}"}
                    >
                      <span>History</span>
                      <%= if @audit_logs != [] do %>
                        <span class="gl-badge"><%= length(@audit_logs) %></span>
                      <% end %>
                    </button>

                    <button
                      type="button"
                      id="flag-subtab-test"
                      phx-click="switch-flag-subtab"
                      phx-value-section="test"
                      class={"gl-subtab #{if @flag_subtab == "test", do: "is-active", else: ""}"}
                    >
                      <span>Test</span>
                    </button>
                  </nav>

                  <%!-- ==================== SUB-TAB 1: TARGETING ==================== --%>
                  <%= if @flag_subtab == "targeting" do %>
                    <%!-- Entity Overrides --%>
                    <div id="overrides-card" class="gl-card">
                      <div class="gl-row" style="margin-bottom: 12px;">
                        <h3 class="gl-card-title"><%= overrides_heading(@entities) %></h3>

                        <%= if @entities != [] do %>
                          <.entity_type_picker
                            entities={@entities}
                            selected={@override_entity_type}
                            event="set-override-entity-type"
                            id_prefix="override-type"
                          />
                        <% end %>
                      </div>

                      <%= if @entities != [] do %>
                        <form
                          id="override-search-form"
                          phx-change="search-override-entities"
                          phx-submit="search-override-entities"
                          class="gl-form-grid"
                          style="grid-template-columns: 3fr 2fr; margin-bottom: 10px;"
                        >
                          <input
                            type="text"
                            id="override-search-input"
                            name="q"
                            value={@override_search}
                            phx-debounce="150"
                            placeholder={search_placeholder(@entities, @override_entity_type)}
                            class="gl-input"
                          />
                          <input
                            type="text"
                            name="note"
                            value={@override_note}
                            phx-debounce="150"
                            placeholder="Optional note (e.g. Beta partner)"
                            class="gl-input"
                          />
                        </form>

                        <%= if String.trim(@override_search) != "" do %>
                          <div id="override-search-results" class="gl-list" style="margin-bottom: 12px;">
                            <%= for entity <- @override_results do %>
                              <% existing = override_for_entity(@selected_flag, entity.entity_type, entity.id) %>
                              <% blocked_req = Map.get(@blocked_search_entities, {entity.entity_type, entity.id}) %>
                              <div id={"override-pick-#{entity.entity_type}-#{entity.id}"} class="gl-list-row">
                                <div class="gl-flex">
                                  <strong><%= entity.label %></strong>
                                  <%= for badge <- entity.badges do %>
                                    <span class="gl-badge"><%= badge %></span>
                                  <% end %>
                                  <%= if existing do %>
                                    <span class={"gl-badge #{if existing.enabled, do: "gl-badge-on", else: "gl-badge-deny"}"}>
                                      <%= if existing.enabled, do: "ON", else: "OFF" %>
                                    </span>
                                  <% end %>
                                  <%= if blocked_req do %>
                                    <span
                                      id={"search-blocked-#{entity.entity_type}-#{entity.id}"}
                                      class="gl-req-badge is-off gl-mono"
                                      title={"Prerequisite :#{blocked_req} currently evaluates to OFF for this #{entity.entity_type}"}
                                    >
                                      ↳ :<%= blocked_req %> OFF
                                    </span>
                                  <% end %>
                                </div>

                                <div class="gl-flex">
                                  <button
                                    type="button"
                                    id={"allow-#{entity.entity_type}-#{entity.id}"}
                                    phx-click="set-override"
                                    phx-value-entity_type={entity.entity_type}
                                    phx-value-entity_id={entity.id}
                                    phx-value-enabled="true"
                                    class="gl-btn gl-btn-sm gl-btn-allow"
                                  >
                                    Enable
                                  </button>
                                  <button
                                    type="button"
                                    id={"deny-#{entity.entity_type}-#{entity.id}"}
                                    phx-click="set-override"
                                    phx-value-entity_type={entity.entity_type}
                                    phx-value-entity_id={entity.id}
                                    phx-value-enabled="false"
                                    class="gl-btn gl-btn-sm gl-btn-deny"
                                  >
                                    Disable
                                  </button>
                                </div>
                              </div>
                            <% end %>

                            <%= if @override_results == [] do %>
                              <div style="padding: 12px; text-align: center;" class="gl-muted">
                                No matching records for "<%= @override_search %>".
                              </div>
                            <% end %>
                          </div>
                        <% end %>
                      <% else %>
                        <form
                          id="raw-override-form"
                          phx-submit="set-override"
                          class="gl-form-grid"
                          style="grid-template-columns: 1fr 2fr auto auto; margin-bottom: 12px;"
                        >
                          <input type="text" name="entity_type" placeholder="type (e.g. user)" required class="gl-input gl-mono" />
                          <input type="text" name="entity_id" placeholder="entity ID" required class="gl-input gl-mono" />
                          <select name="enabled" class="gl-select">
                            <option value="true">ON</option>
                            <option value="false">OFF</option>
                          </select>
                          <button type="submit" class="gl-btn gl-btn-primary">Set</button>
                        </form>
                      <% end %>

                      <%= if @selected_flag.overrides == [] do %>
                        <div class="gl-muted" style="font-size: 12px;">
                          No overrides yet — search above to force this flag ON or OFF for specific targets.
                        </div>
                      <% else %>
                        <div id="active-overrides-list" class="gl-list">
                          <%= for o <- @selected_flag.overrides do %>
                            <% blocked_req =
                              if o.enabled,
                                do: Map.get(@blocked_overrides, {o.entity_type, o.entity_id}),
                                else: nil %>
                            <div id={"active-override-#{o.entity_type}-#{o.entity_id}"} class="gl-list-row">
                              <div>
                                <div class="gl-flex">
                                  <span class={"gl-badge #{if o.enabled, do: "gl-badge-on", else: "gl-badge-deny"}"}>
                                    <%= if o.enabled, do: "ON", else: "OFF" %>
                                  </span>
                                  <strong><%= o.entity.label %></strong>
                                  <span class="gl-badge"><%= o.entity_type %></span>
                                  <%= if blocked_req do %>
                                    <button
                                      type="button"
                                      id={"override-blocked-#{o.entity_type}-#{o.entity_id}"}
                                      phx-click="select-flag"
                                      phx-value-key={blocked_req}
                                      class="gl-req-badge gl-req-btn is-off gl-mono"
                                      title={"Override is ON, but evaluates to OFF for this #{o.entity_type} because prerequisite :#{blocked_req} is OFF. Click to inspect :#{blocked_req}."}
                                    >
                                      Blocked · :<%= blocked_req %> OFF →
                                    </button>
                                  <% end %>
                                  <%= if not is_nil(o.payload) do %>
                                    <span class="gl-badge gl-badge-info gl-mono" title={Jason.encode!(o.payload)}>
                                      payload
                                    </span>
                                  <% end %>
                                </div>
                                <%= if o.note || o.updated_by do %>
                                  <div class="gl-muted" style="font-size: 11px; margin-top: 3px;">
                                    <%= if o.note, do: o.note %>
                                    <%= if o.note && o.updated_by, do: " · " %>
                                    <%= if o.updated_by, do: "by #{o.updated_by}" %>
                                  </div>
                                <% end %>
                              </div>

                              <div class="gl-flex">
                                <button
                                  type="button"
                                  phx-click="set-override"
                                  phx-value-entity_type={o.entity_type}
                                  phx-value-entity_id={o.entity_id}
                                  phx-value-enabled={if o.enabled, do: "false", else: "true"}
                                  class="gl-btn gl-btn-sm"
                                >
                                  Switch to <%= if o.enabled, do: "OFF", else: "ON" %>
                                </button>
                                <button
                                  type="button"
                                  id={"remove-override-#{o.entity_type}-#{o.entity_id}"}
                                  phx-click="delete-override"
                                  phx-value-entity_type={o.entity_type}
                                  phx-value-entity_id={o.entity_id}
                                  class="gl-btn gl-btn-sm gl-btn-deny"
                                  title="Remove override"
                                >
                                  &times;
                                </button>
                              </div>
                            </div>
                          <% end %>
                        </div>
                      <% end %>
                    </div>

                    <%!-- Compact Segments Row --%>
                    <div id="flag-segments-card" class="gl-card" style="padding: 14px 18px;">
                      <div class="gl-row">
                        <div class="gl-flex">
                          <h3 class="gl-card-title" style="margin: 0;">Segments</h3>

                          <%= if @selected_flag.segment_keys != [] do %>
                            <div id="attached-segments-list" class="gl-flex">
                              <%= for seg_key <- @selected_flag.segment_keys do %>
                                <span
                                  id={"attached-segment-#{seg_key}"}
                                  class="gl-badge gl-badge-purple gl-mono"
                                  style="padding: 4px 10px; font-size: 11.5px;"
                                >
                                  @<%= seg_key %>
                                  <button
                                    type="button"
                                    id={"detach-segment-#{seg_key}"}
                                    phx-click="detach-segment"
                                    phx-value-segment_key={seg_key}
                                    style="border:none;background:transparent;color:inherit;cursor:pointer;font-weight:700;margin-left:4px;padding:0;"
                                    title="Detach segment"
                                  >
                                    &times;
                                  </button>
                                </span>
                              <% end %>
                            </div>
                          <% end %>

                          <% available_segments = Enum.reject(@segments, &(&1.key in @selected_flag.segment_keys)) %>
                          <%= for seg <- available_segments do %>
                            <button
                              type="button"
                              id={"attach-segment-#{seg.key}"}
                              phx-click="attach-segment"
                              phx-value-segment_key={seg.key}
                              class="gl-btn gl-btn-sm"
                            >
                              + @<%= seg.key %>
                            </button>
                          <% end %>

                          <%= if @segments == [] do %>
                            <span class="gl-muted">None yet</span>
                          <% end %>
                        </div>

                        <button
                          type="button"
                          phx-click="switch-view"
                          phx-value-mode="segments"
                          class="gl-link-btn"
                        >
                          Manage →
                        </button>
                      </div>
                    </div>
                  <% end %>

                  <%!-- ==================== SUB-TAB 2: RULES & ROLLOUT ==================== --%>
                  <%= if @flag_subtab == "rules" do %>
                    <div id="rules-card" class="gl-card">
                      <h3 class="gl-card-title">Targeting Rules</h3>
                      <div class="gl-muted" style="margin-bottom: 12px;">
                        Enable automatically when any rule matches. No deploy needed.
                      </div>

                      <%= if @selected_flag.rules != [] do %>
                        <div id="active-rules-list" class="gl-list" style="margin-bottom: 12px;">
                          <%= for rule <- @selected_flag.rules do %>
                            <div id={"rule-row-#{rule["id"]}"} class="gl-list-row">
                              <div class="gl-flex gl-mono" style="font-size: 12px;">
                                <span class="gl-badge"><%= rule["field"] %></span>
                                <span class="gl-muted"><%= rule["op"] %></span>
                                <span class="gl-badge gl-badge-info">"<%= rule["value"] %>"</span>
                              </div>
                              <button
                                type="button"
                                phx-click="remove-rule"
                                phx-value-rule_id={rule["id"]}
                                class="gl-btn gl-btn-sm gl-btn-deny"
                                title="Remove rule"
                              >
                                &times;
                              </button>
                            </div>
                          <% end %>
                        </div>
                      <% end %>

                      <form
                        id="add-rule-form"
                        phx-change="update-rule-draft"
                        phx-submit="add-rule"
                        class="gl-form-grid"
                        style="grid-template-columns: 2fr 1.3fr 1.5fr auto;"
                      >
                        <%= if @rule_field_options != [] do %>
                          <select name="field" class="gl-select">
                            <%= for {label, val} <- @rule_field_options do %>
                              <option value={val} selected={@rule_field == val}><%= label %></option>
                            <% end %>
                          </select>
                        <% else %>
                          <input
                            type="text"
                            name="field"
                            value={@rule_field}
                            placeholder="entity.attribute"
                            class="gl-input gl-mono"
                          />
                        <% end %>

                        <select name="op" class="gl-select">
                          <%= for {label, val} <- @rule_op_options do %>
                            <option value={val} selected={@rule_op == val}><%= label %></option>
                          <% end %>
                        </select>

                        <input
                          type="text"
                          name="value"
                          value={@rule_value}
                          placeholder="Value..."
                          class="gl-input"
                        />

                        <button type="submit" class="gl-btn">Add Rule</button>
                      </form>

                      <%= if @rule_error do %>
                        <p style="color: var(--gl-danger-text); margin: 8px 0 0 0; font-size: 12px;">
                          <%= @rule_error %>
                        </p>
                      <% end %>
                    </div>

                    <div id="rollout-card" class="gl-card">
                      <h3 class="gl-card-title">Percentage Rollout</h3>
                      <div class="gl-muted" style="margin-bottom: 12px;">
                        Deterministic sticky rollout by entity.
                      </div>

                      <form id="rollout-form" phx-submit="save-rollout" class="gl-form-grid" style="grid-template-columns: 90px 1fr auto;">
                        <input
                          type="number"
                          name="rollout_percentage"
                          min="0"
                          max="100"
                          value={@selected_flag.rollout_percentage}
                          class="gl-input gl-mono"
                        />
                        <select name="rollout_by" class="gl-select">
                          <%= if @entities != [] do %>
                            <%= for entity <- @entities do %>
                              <option
                                value={entity.type}
                                selected={@selected_flag.rollout_by == entity.type}
                              >
                                Sticky by <%= entity.singular %>
                              </option>
                            <% end %>
                          <% else %>
                            <option value="entity" selected>Sticky by Entity</option>
                          <% end %>
                        </select>
                        <button type="submit" class="gl-btn">Save Rollout</button>
                      </form>
                    </div>
                  <% end %>

                  <%!-- ==================== SUB-TAB 3: PAYLOAD ==================== --%>
                  <%= if @flag_subtab == "payload" do %>
                    <div id="payload-card" class="gl-card">
                      <div class="gl-row" style="margin-bottom: 6px;">
                        <h3 class="gl-card-title" style="margin: 0;">Default Flag Payload (JSON)</h3>
                        <%= if not is_nil(@selected_flag.payload) do %>
                          <button
                            type="button"
                            id="clear-payload-btn"
                            phx-click="clear-payload"
                            class="gl-btn gl-btn-sm gl-btn-deny"
                          >
                            Clear
                          </button>
                        <% end %>
                      </div>
                      <div class="gl-muted" style="margin-bottom: 12px;">
                        Returned by <code class="gl-mono">Greenlight.payload(:<%= @selected_flag.key %>, ...)</code> whenever this flag evaluates to <code class="gl-mono">true</code>. Leave empty for pure boolean flags.
                      </div>

                      <form id="payload-form" phx-submit="save-payload" class="gl-stack">
                        <textarea
                          id="payload-json-input"
                          name="payload_json"
                          rows="5"
                          placeholder={~s({"variant": "v2", "max_items": 20})}
                          class="gl-textarea"
                        ><%= @payload_draft %></textarea>

                        <%= if @payload_error do %>
                          <p id="payload-error" style="color: var(--gl-danger-text); margin: 0; font-size: 12px;">
                            <%= @payload_error %>
                          </p>
                        <% end %>

                        <div class="gl-flex">
                          <button type="submit" class="gl-btn gl-btn-primary">Save Payload</button>
                        </div>
                      </form>
                    </div>

                    <%= if @selected_flag.overrides != [] do %>
                      <div id="override-payloads-card" class="gl-card">
                        <h3 class="gl-card-title">Per-Entity Payload Overrides</h3>
                        <div class="gl-muted" style="margin-bottom: 12px;">
                          Optional JSON payload for targets forced ON (takes precedence over the default payload).
                        </div>

                        <div class="gl-stack">
                          <%= for o <- Enum.filter(@selected_flag.overrides, & &1.enabled) do %>
                            <form
                              id={"override-payload-form-#{o.entity_type}-#{o.entity_id}"}
                              phx-submit="save-override-payload"
                              class="gl-form-grid"
                              style="grid-template-columns: 1.2fr 2.5fr auto; align-items: center;"
                            >
                              <input type="hidden" name="entity_type" value={o.entity_type} />
                              <input type="hidden" name="entity_id" value={o.entity_id} />
                              <input type="hidden" name="enabled" value="true" />
                              <div class="gl-flex" style="min-width: 0;">
                                <span class="gl-badge"><%= o.entity_type %></span>
                                <strong style="overflow: hidden; text-overflow: ellipsis; white-space: nowrap;">
                                  <%= o.entity.label %>
                                </strong>
                              </div>
                              <input
                                type="text"
                                name="payload_json"
                                value={if is_nil(o.payload), do: "", else: Jason.encode!(o.payload)}
                                placeholder="Inherits default payload (enter JSON to override)"
                                class="gl-input gl-mono"
                              />
                              <button type="submit" class="gl-btn gl-btn-sm">Save</button>
                            </form>
                          <% end %>
                        </div>
                      </div>
                    <% end %>
                  <% end %>

                  <%!-- ==================== SUB-TAB 4: AUDIT HISTORY & ROLLBACK ==================== --%>
                  <%= if @flag_subtab == "history" do %>
                    <div id="history-card" class="gl-card">
                      <h3 class="gl-card-title">Audit Log &amp; Point-in-Time Rollback</h3>
                      <div class="gl-muted" style="margin-bottom: 12px;">
                        Every UI, Elixir API, and MCP change captures a full snapshot (rollout, payload, rules, segments, and overrides). Undo the latest change or restore the entire flag to any earlier point.
                      </div>

                      <%= if @audit_logs == [] do %>
                        <div class="gl-empty">No changes recorded yet for :<%= @selected_flag.key %>.</div>
                      <% else %>
                        <div id="audit-logs-list" class="gl-list">
                          <%= for {entry, idx} <- Enum.with_index(@audit_logs) do %>
                            <div id={"audit-log-#{entry.id}"} class="gl-list-row" style="align-items: flex-start;">
                              <div style="min-width: 0; flex: 1;">
                                <div class="gl-flex">
                                  <span class={"gl-badge #{audit_action_class(entry.action)}"}>
                                    <%= entry.action %>
                                  </span>
                                  <strong><%= entry.summary %></strong>
                                </div>

                                <%= if entry.diff != [] do %>
                                  <div class="gl-flex" style="margin-top: 6px;">
                                    <%= for line <- entry.diff do %>
                                      <.diff_badge line={line} />
                                    <% end %>
                                  </div>
                                <% end %>

                                <div class="gl-muted" style="font-size: 11px; margin-top: 4px;">
                                  by <strong style="color: var(--gl-text);"><%= entry.actor %></strong>
                                  · <%= format_relative_time(entry.inserted_at) %>
                                </div>
                              </div>

                              <%= if entry.can_rollback? do %>
                                <button
                                  type="button"
                                  id={"rollback-audit-#{entry.id}"}
                                  phx-click="rollback-audit"
                                  phx-value-id={entry.id}
                                  class={["gl-btn gl-btn-sm", idx > 0 && "gl-btn-ghost"]}
                                  title={
                                    if idx == 0 do
                                      "Undo this change and restore prior snapshot"
                                    else
                                      "Undo this change and the #{idx} newer #{if idx == 1, do: "change", else: "changes"} above it"
                                    end
                                  }
                                >
                                  <%= if idx == 0, do: "Undo", else: "Undo to here" %>
                                </button>
                              <% end %>
                            </div>
                          <% end %>
                        </div>
                      <% end %>
                    </div>
                  <% end %>

                  <%!-- ==================== SUB-TAB 5: TEST SIMULATOR ==================== --%>
                  <%= if @flag_subtab == "test" do %>
                    <div id="simulator-card" class="gl-card">
                      <h3 class="gl-card-title">Test Evaluation</h3>
                      <div class="gl-muted" style="margin-bottom: 12px;">
                        <%= precedence_label(@entities, @selected_flag.requires != []) %> · dry run (doesn't affect eval stats)
                      </div>

                      <div class="gl-stack">
                        <%= for entity <- @entities do %>
                          <% picked = Map.get(@sim_picks, entity.type) %>
                          <% search_q = Map.get(@sim_searches, entity.type, "") %>
                          <% search_res = Map.get(@sim_results, entity.type, []) %>

                          <div>
                            <%= if picked do %>
                              <div class="gl-list-row" style="border: 1px solid var(--gl-border); border-radius: 8px; background: var(--gl-bg);">
                                <span>
                                  <span class="gl-muted"><%= entity.singular %>:</span>
                                  <strong><%= picked.label %></strong>
                                </span>
                                <button
                                  type="button"
                                  phx-click="sim-clear"
                                  phx-value-entity_type={entity.type}
                                  class="gl-btn gl-btn-sm gl-btn-deny"
                                >
                                  &times;
                                </button>
                              </div>
                            <% else %>
                              <form phx-change="sim-search">
                                <input type="hidden" name="entity_type" value={entity.type} />
                                <input
                                  type="text"
                                  name="q"
                                  value={search_q}
                                  phx-debounce="150"
                                  placeholder={"Pick #{String.downcase(entity.singular)} (optional)..."}
                                  class="gl-input"
                                />
                              </form>
                              <%= if search_res != [] do %>
                                <div class="gl-list" style="margin-top: 4px;">
                                  <%= for item <- search_res do %>
                                    <button
                                      type="button"
                                      phx-click="sim-pick"
                                      phx-value-entity_type={entity.type}
                                      phx-value-id={item.id}
                                      phx-value-label={item.label}
                                      class="gl-list-btn"
                                    >
                                      <span><%= item.label %></span>
                                    </button>
                                  <% end %>
                                </div>
                              <% end %>
                            <% end %>
                          </div>
                        <% end %>
                      </div>

                      <%= if @sim_result do %>
                        <div
                          id="sim-result-box"
                          class={"gl-sim-result #{if @sim_result.enabled?, do: "gl-sim-on", else: "gl-sim-off"}"}
                        >
                          <strong><%= if @sim_result.enabled?, do: "ENABLED", else: "DISABLED" %></strong>
                          <span class="gl-mono" style="font-size: 11px;"><%= @sim_result.reason %></span>
                        </div>
                        <%= if @sim_result.enabled? and not is_nil(@sim_result.payload) do %>
                          <pre id="sim-payload-preview" class="gl-pre"><%= format_pretty_json(@sim_result.payload) %></pre>
                        <% end %>
                      <% end %>
                    </div>
                  <% end %>
                </div>
              <% end %>
            </section>
          </div>
        <% end %>

        <%!-- ===================== VIEW 2: SEGMENTS ===================== --%>
        <%= if @view_mode == "segments" do %>
          <div id="segments-view" class="gl-grid">
            <aside class="gl-stack">
              <div id="segments-list" class="gl-stack">
                <%= for seg <- @segments do %>
                  <div
                    id={"segment-row-#{seg.key}"}
                    phx-click="select-segment"
                    phx-value-key={seg.key}
                    class={"gl-flag-item #{if @selected_segment_key == seg.key, do: "is-selected", else: ""}"}
                  >
                    <div class="gl-flex">
                      <strong class="gl-mono" style="font-size: 12.5px;">@<%= seg.key %></strong>
                      <span class="gl-badge gl-badge-purple"><%= seg.name %></span>
                    </div>
                    <%= if seg.description != "" do %>
                      <div class="gl-muted" style="margin-top: 4px;"><%= seg.description %></div>
                    <% end %>
                    <div class="gl-muted" style="margin-top: 8px; font-size: 11px;">
                      <%= length(seg.members) %> member<%= if length(seg.members) == 1, do: "", else: "s" %>
                      · <%= length(seg.rules) %> rule<%= if length(seg.rules) == 1, do: "", else: "s" %>
                      · <%= length(seg.flag_keys) %> flag<%= if length(seg.flag_keys) == 1, do: "", else: "s" %>
                    </div>
                  </div>
                <% end %>

                <%= if @segments == [] do %>
                  <div class="gl-empty">
                    No segments yet. Click "+ New Segment" to create a reusable cohort like @internal_staff or @beta_partners.
                  </div>
                <% end %>
              </div>
            </aside>

            <section>
              <%= if is_nil(@selected_segment) do %>
                <div class="gl-card">
                  <div class="gl-empty">
                    Select or create a segment to add hand-picked members and targeting rules.
                  </div>
                </div>
              <% else %>
                <div id="segment-detail-panel">
                  <div class="gl-card">
                    <div class="gl-row-start">
                      <div>
                        <div class="gl-flex">
                          <h2 class="gl-mono" style="margin: 0; font-size: 16px;">@<%= @selected_segment.key %></h2>
                          <span class="gl-badge gl-badge-purple"><%= @selected_segment.name %></span>
                        </div>
                        <%= if @selected_segment.description != "" do %>
                          <div class="gl-muted" style="margin-top: 4px;"><%= @selected_segment.description %></div>
                        <% end %>
                        <%= if @selected_segment.flag_keys != [] do %>
                          <div class="gl-flex" style="margin-top: 8px;">
                            <span class="gl-muted" style="font-size: 11px;">Used by flags:</span>
                            <%= for fk <- @selected_segment.flag_keys do %>
                              <span class="gl-badge gl-mono">:<%= fk %></span>
                            <% end %>
                          </div>
                        <% end %>
                      </div>

                      <button
                        type="button"
                        id="delete-segment-btn"
                        phx-click="delete-segment"
                        phx-value-key={@selected_segment.key}
                        class="gl-btn gl-btn-deny"
                      >
                        Delete
                      </button>
                    </div>
                  </div>

                  <%!-- Segment Members --%>
                  <div id="segment-members-card" class="gl-card">
                    <div class="gl-row" style="margin-bottom: 12px;">
                      <div>
                        <h3 class="gl-card-title">Hand-Picked Members</h3>
                        <div class="gl-muted">
                          Add specific records to @<%= @selected_segment.key %>.
                        </div>
                      </div>

                      <%= if @entities != [] do %>
                        <.entity_type_picker
                          entities={@entities}
                          selected={@seg_entity_type}
                          event="set-seg-entity-type"
                          id_prefix="seg-type"
                        />
                      <% end %>
                    </div>

                    <%= if @entities != [] do %>
                      <form phx-change="search-seg-entities" style="margin-bottom: 10px;">
                        <input
                          type="text"
                          id="seg-search-input"
                          name="q"
                          value={@seg_search}
                          phx-debounce="150"
                          placeholder={search_placeholder(@entities, @seg_entity_type)}
                          class="gl-input"
                        />
                      </form>

                      <%= if String.trim(@seg_search) != "" do %>
                        <div id="seg-search-results" class="gl-list" style="margin-bottom: 12px;">
                          <%= for entity <- @seg_results do %>
                            <% already? = segment_has_member?(@selected_segment, entity.entity_type, entity.id) %>
                            <div class="gl-list-row">
                              <div class="gl-flex">
                                <strong><%= entity.label %></strong>
                                <%= for badge <- entity.badges do %>
                                  <span class="gl-badge"><%= badge %></span>
                                <% end %>
                              </div>

                              <%= if already? do %>
                                <span class="gl-badge gl-badge-on">Member</span>
                              <% else %>
                                <button
                                  type="button"
                                  id={"add-seg-member-#{entity.entity_type}-#{entity.id}"}
                                  phx-click="add-segment-member"
                                  phx-value-entity_type={entity.entity_type}
                                  phx-value-entity_id={entity.id}
                                  class="gl-btn gl-btn-sm gl-btn-allow"
                                >
                                  + Add
                                </button>
                              <% end %>
                            </div>
                          <% end %>

                          <%= if @seg_results == [] do %>
                            <div style="padding: 12px; text-align: center;" class="gl-muted">
                              No matching records for "<%= @seg_search %>".
                            </div>
                          <% end %>
                        </div>
                      <% end %>
                    <% end %>

                    <div class="gl-section-label">
                      Members (<%= length(@selected_segment.members) %>)
                    </div>

                    <%= if @selected_segment.members == [] do %>
                      <div class="gl-empty">No hand-picked members in @<%= @selected_segment.key %>.</div>
                    <% else %>
                      <div id="segment-active-members" class="gl-list">
                        <%= for m <- @selected_segment.members do %>
                          <div id={"seg-member-#{m.entity_type}-#{m.entity_id}"} class="gl-list-row">
                            <div class="gl-flex">
                              <strong><%= m.entity.label %></strong>
                              <span class="gl-badge"><%= m.entity_type %></span>
                            </div>
                            <button
                              type="button"
                              id={"remove-seg-member-#{m.entity_type}-#{m.entity_id}"}
                              phx-click="remove-segment-member"
                              phx-value-entity_type={m.entity_type}
                              phx-value-entity_id={m.entity_id}
                              class="gl-btn gl-btn-sm gl-btn-deny"
                            >
                              &times;
                            </button>
                          </div>
                        <% end %>
                      </div>
                    <% end %>
                  </div>

                  <%!-- Segment Rules --%>
                  <div id="segment-rules-card" class="gl-card">
                    <h3 class="gl-card-title">Segment Rules</h3>
                    <div class="gl-muted" style="margin-bottom: 12px;">
                      Anyone matching any rule below automatically belongs to @<%= @selected_segment.key %>.
                    </div>

                    <%= if @selected_segment.rules != [] do %>
                      <div id="segment-active-rules" class="gl-list" style="margin-bottom: 12px;">
                        <%= for rule <- @selected_segment.rules do %>
                          <div class="gl-list-row">
                            <div class="gl-flex gl-mono" style="font-size: 12px;">
                              <span class="gl-badge"><%= rule["field"] %></span>
                              <span class="gl-muted"><%= rule["op"] %></span>
                              <span class="gl-badge gl-badge-info">"<%= rule["value"] %>"</span>
                            </div>
                            <button
                              type="button"
                              phx-click="remove-segment-rule"
                              phx-value-rule_id={rule["id"]}
                              class="gl-btn gl-btn-sm gl-btn-deny"
                            >
                              &times;
                            </button>
                          </div>
                        <% end %>
                      </div>
                    <% end %>

                    <form
                      id="add-segment-rule-form"
                      phx-change="update-seg-rule-draft"
                      phx-submit="add-segment-rule"
                      class="gl-form-grid"
                      style="grid-template-columns: 2fr 1.3fr 1.5fr auto;"
                    >
                      <%= if @rule_field_options != [] do %>
                        <select name="field" class="gl-select">
                          <%= for {label, val} <- @rule_field_options do %>
                            <option value={val} selected={@seg_rule_field == val}><%= label %></option>
                          <% end %>
                        </select>
                      <% else %>
                        <input
                          type="text"
                          name="field"
                          value={@seg_rule_field}
                          placeholder="entity.attribute"
                          class="gl-input gl-mono"
                        />
                      <% end %>

                      <select name="op" class="gl-select">
                        <%= for {label, val} <- @rule_op_options do %>
                          <option value={val} selected={@seg_rule_op == val}><%= label %></option>
                        <% end %>
                      </select>

                      <input
                        type="text"
                        name="value"
                        value={@seg_rule_value}
                        placeholder="Value..."
                        class="gl-input"
                      />

                      <button type="submit" class="gl-btn">Add Rule</button>
                    </form>

                    <%= if @seg_rule_error do %>
                      <p style="color: var(--gl-danger-text); margin: 8px 0 0 0; font-size: 12px;">
                        <%= @seg_rule_error %>
                      </p>
                    <% end %>
                  </div>
                </div>
              <% end %>
            </section>
          </div>
        <% end %>

        <%!-- ===================== VIEW 3: BY ENTITY MATRIX ===================== --%>
        <%= if @view_mode == "entity" and @entities != [] do %>
          <div id="entity-lookup-view" class="gl-grid">
            <aside class="gl-stack">
              <.entity_type_picker
                entities={@entities}
                selected={@lookup_entity_type}
                event="set-lookup-entity-type"
                id_prefix="lookup-type"
                full_width={true}
              />

              <form phx-change="search-lookup-entities">
                <input
                  type="text"
                  id="lookup-search-input"
                  name="q"
                  value={@lookup_search}
                  phx-debounce="150"
                  placeholder={search_placeholder(@entities, @lookup_entity_type)}
                  class="gl-input"
                />
              </form>

              <div id="lookup-results-list" class="gl-list">
                <%= for entity <- @lookup_results do %>
                  <button
                    type="button"
                    id={"lookup-entity-#{entity.entity_type}-#{entity.id}"}
                    phx-click="select-lookup-entity"
                    phx-value-type={entity.entity_type}
                    phx-value-id={entity.id}
                    class={"gl-list-btn #{if @selected_entity && @selected_entity.id == entity.id && @selected_entity.entity_type == entity.entity_type, do: "is-active", else: ""}"}
                  >
                    <span style="overflow: hidden; text-overflow: ellipsis; white-space: nowrap;">
                      <%= entity.label %>
                    </span>
                    <%= if entity.subtitle != "" do %>
                      <span class="gl-badge"><%= entity.subtitle %></span>
                    <% end %>
                  </button>
                <% end %>

                <%= if @lookup_results == [] do %>
                  <div style="padding: 14px; text-align: center;" class="gl-muted">
                    No matching records.
                  </div>
                <% end %>
              </div>
            </aside>

            <section>
              <%= if is_nil(@selected_entity) do %>
                <div class="gl-card">
                  <div class="gl-empty">
                    Pick a record on the left to inspect and toggle every feature flag for it in one place.
                  </div>
                </div>
              <% else %>
                <div id="entity-flags-matrix" class="gl-card" style="padding: 0; overflow: hidden;">
                  <div style="padding: 16px 18px; border-bottom: 1px solid var(--gl-border);">
                    <div class="gl-flex">
                      <strong style="font-size: 14px;"><%= @selected_entity.label %></strong>
                      <span class="gl-badge" style="text-transform: uppercase;">
                        <%= @selected_entity.entity_type %>
                      </span>
                    </div>
                    <div class="gl-mono gl-muted" style="font-size: 11px; margin-top: 2px;">
                      <%= @selected_entity.id %>
                    </div>
                    <%= if @related_entities != [] do %>
                      <div class="gl-flex" style="margin-top: 8px;">
                        <span class="gl-muted" style="font-size: 11px;">Related:</span>
                        <%= for rel <- @related_entities do %>
                          <button
                            type="button"
                            id={"related-entity-#{rel.entity_type}-#{rel.id}"}
                            phx-click="select-lookup-entity"
                            phx-value-type={rel.entity_type}
                            phx-value-id={rel.id}
                            class="gl-btn gl-btn-sm"
                          >
                            <%= rel.entity_type %>: <%= rel.label %> →
                          </button>
                        <% end %>
                      </div>
                    <% end %>
                  </div>

                  <div>
                    <%= for row <- @entity_flags do %>
                      <div
                        id={"entity-flag-row-#{row.flag.key}"}
                        class="gl-list-row"
                        style="padding: 13px 18px; background: var(--gl-card);"
                      >
                        <div>
                          <div class="gl-flex">
                            <strong class="gl-mono">:<%= row.flag.key %></strong>
                            <span class={"gl-badge #{if row.effective_enabled, do: "gl-badge-on", else: ""}"}>
                              <%= if row.effective_enabled, do: "ON", else: "OFF" %>
                            </span>
                            <span class="gl-muted">
                              via <%= Greenlight.format_reason(row.reason) %>
                            </span>
                          </div>
                          <%= if row.flag.requires != [] do %>
                            <div class="gl-flex" style="margin-top: 4px; gap: 4px;">
                              <%= for req_key <- row.flag.requires do %>
                                <span class="gl-req-badge gl-mono">↳ requires :<%= req_key %></span>
                              <% end %>
                            </div>
                          <% end %>
                          <%= if row.flag.description != "" do %>
                            <div class="gl-muted" style="margin-top: 3px;"><%= row.flag.description %></div>
                          <% end %>
                        </div>

                        <div class="gl-seg">
                          <button
                            type="button"
                            id={"matrix-allow-#{row.flag.key}"}
                            phx-click="set-override"
                            phx-value-flag_key={row.flag.key}
                            phx-value-entity_type={@selected_entity.entity_type}
                            phx-value-entity_id={@selected_entity.id}
                            phx-value-enabled="true"
                            class={if row.override && row.override.enabled, do: "is-allow", else: ""}
                          >
                            ON
                          </button>
                          <button
                            type="button"
                            id={"matrix-inherit-#{row.flag.key}"}
                            phx-click="delete-override"
                            phx-value-flag_key={row.flag.key}
                            phx-value-entity_type={@selected_entity.entity_type}
                            phx-value-entity_id={@selected_entity.id}
                            class={if is_nil(row.override), do: "is-active", else: ""}
                          >
                            Inherit
                          </button>
                          <button
                            type="button"
                            id={"matrix-deny-#{row.flag.key}"}
                            phx-click="set-override"
                            phx-value-flag_key={row.flag.key}
                            phx-value-entity_type={@selected_entity.entity_type}
                            phx-value-entity_id={@selected_entity.id}
                            phx-value-enabled="false"
                            class={if row.override && not row.override.enabled, do: "is-deny", else: ""}
                          >
                            OFF
                          </button>
                        </div>
                      </div>
                    <% end %>
                  </div>
                </div>
              <% end %>
            </section>
          </div>
        <% end %>
      </main>

      <%!-- Quick-Jump Fuzzy Search Palette (`/` or `⌘K`) --%>
      <%= if @palette_open do %>
        <div
          id="gl-palette-modal"
          class="gl-palette-backdrop"
          phx-window-keydown="close-palette"
          phx-key="Escape"
        >
          <div
            class="gl-palette-box"
            phx-click-away="close-palette"
          >
            <form
              id="gl-palette-form"
              phx-change="palette-search"
              phx-submit="palette-submit"
              class="gl-palette-head"
            >
              <kbd class="gl-kbd">/</kbd>
              <input
                type="text"
                id="gl-palette-input"
                name="q"
                value={@palette_query}
                autofocus
                autocomplete="off"
                phx-debounce="100"
                phx-keydown="palette-keydown"
                placeholder={palette_placeholder(@entities)}
                class="gl-palette-input"
              />
              <button
                type="button"
                id="close-palette-btn"
                phx-click="close-palette"
                class="gl-btn gl-btn-sm"
              >
                Esc
              </button>
            </form>

            <div id="gl-palette-results" class="gl-palette-list">
              <%= for {section_id, section_title, section_items} <- group_palette_sections(@palette_results, @entities) do %>
                <div id={"palette-section-#{section_id}"} class="gl-palette-section">
                  <%= section_title %>
                </div>

                <%= for {item, idx} <- section_items do %>
                  <%= case item.kind do %>
                    <% :flag -> %>
                      <div
                        id={"palette-flag-#{item.key}"}
                        phx-click="palette-select"
                        phx-value-kind="flag"
                        phx-value-key={item.key}
                        class={"gl-palette-row #{if idx == @palette_index, do: "is-highlighted", else: ""}"}
                      >
                        <div class="gl-flex" style="min-width: 0;">
                          <span class="gl-badge gl-badge-on">Flag</span>
                          <strong class="gl-mono">:<%= item.key %></strong>
                          <span class={"gl-badge #{item.badge_class}"}><%= item.badge_label %></span>
                          <%= if item.group_label do %>
                            <span class="gl-badge gl-badge-purple"><%= item.group_label %></span>
                          <% end %>
                        </div>
                        <%= if item.description != "" do %>
                          <span class="gl-muted" style="max-width: 220px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;">
                            <%= item.description %>
                          </span>
                        <% end %>
                      </div>

                    <% :segment -> %>
                      <div
                        id={"palette-segment-#{item.key}"}
                        phx-click="palette-select"
                        phx-value-kind="segment"
                        phx-value-key={item.key}
                        class={"gl-palette-row #{if idx == @palette_index, do: "is-highlighted", else: ""}"}
                      >
                        <div class="gl-flex" style="min-width: 0;">
                          <span class="gl-badge gl-badge-purple">Segment</span>
                          <strong class="gl-mono">@<%= item.key %></strong>
                          <span class="gl-muted"><%= item.name %></span>
                        </div>
                        <span class="gl-muted" style="font-size: 11px;">
                          <%= item.member_count %> members · <%= item.rule_count %> rules
                        </span>
                      </div>

                    <% :entity -> %>
                      <div
                        id={"palette-item-#{item.entity_type}-#{item.id}"}
                        phx-click="palette-select"
                        phx-value-type={item.entity_type}
                        phx-value-id={item.id}
                        class={"gl-palette-row #{if idx == @palette_index, do: "is-highlighted", else: ""}"}
                      >
                        <div class="gl-flex" style="min-width: 0;">
                          <span class={"gl-badge #{if item.entity_type == "user", do: "gl-badge-info", else: "gl-badge-purple"}"}>
                            <%= item.entity_singular %>
                          </span>
                          <strong style="overflow: hidden; text-overflow: ellipsis; white-space: nowrap;">
                            <%= item.label %>
                          </strong>
                          <%= for badge <- item.badges do %>
                            <span class="gl-badge"><%= badge %></span>
                          <% end %>
                        </div>

                        <span class="gl-muted" style="font-size: 11px;">Open →</span>
                      </div>
                  <% end %>
                <% end %>
              <% end %>

              <%= if @palette_results == [] do %>
                <div style="padding: 24px; text-align: center;" class="gl-muted">
                  No matching results for "<%= @palette_query %>".
                </div>
              <% end %>
            </div>

            <div class="gl-palette-foot">
              <span>↑↓ navigate · ↵ open</span>
              <span>Esc to close</span>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- MCP Agent Leases Modal --%>
      <%= if @mcp_modal_open do %>
        <div
          id="gl-mcp-modal"
          class="gl-palette-backdrop"
          phx-window-keydown={if is_nil(@pending_confirm), do: "close-mcp-modal"}
          phx-key="Escape"
        >
          <div
            class="gl-palette-box"
            style="max-width: 640px;"
            phx-click-away={if is_nil(@pending_confirm), do: "close-mcp-modal"}
          >
            <div class="gl-palette-head" style="justify-content: space-between;">
              <div>
                <strong style="font-size: 14px;">MCP Agent Leases</strong>
                <div class="gl-muted">
                  Grant time-bounded, flag-scoped MCP access (auto-expires &amp; revocable anytime).
                </div>
              </div>
              <button
                type="button"
                id="close-mcp-modal-btn"
                phx-click="close-mcp-modal"
                class="gl-btn gl-btn-sm"
              >
                &times;
              </button>
            </div>

            <div style="padding: 16px; max-height: 70vh; overflow-y: auto;">
              <%= if @mcp_minted_token do %>
                <div
                  id="mcp-minted-token-box"
                  class="gl-card"
                  style="border-color: var(--gl-accent); background: var(--gl-accent-soft); padding: 12px 14px;"
                >
                  <div class="gl-row" style="margin-bottom: 6px;">
                    <strong style="color: var(--gl-accent-text);">
                      Lease created — copy now (shown once)
                    </strong>
                  </div>
                  <input
                    type="text"
                    id="mcp-minted-token-value"
                    readonly
                    value={@mcp_minted_token.raw}
                    onclick="this.select()"
                    class="gl-input gl-mono"
                    style="background: var(--gl-card);"
                  />
                  <div class="gl-muted" style="font-size: 11px; margin-top: 6px;">
                    Pass as <code class="gl-mono">Authorization: Bearer &lt;token&gt;</code> HTTP header (never paste into LLM prompts or tool arguments).
                  </div>
                </div>
              <% end %>

              <form id="mint-mcp-token-form" phx-submit="mint-mcp-token" class="gl-stack" style="margin-bottom: 16px;">
                <div class="gl-form-grid" style="grid-template-columns: 1.5fr 1fr;">
                  <input
                    type="text"
                    name="label"
                    value={@mcp_form_label}
                    placeholder="Label (e.g. Sentry Rollout Agent)"
                    required
                    class="gl-input"
                  />
                  <select name="ttl_minutes" class="gl-select">
                    <option value="10" selected={@mcp_form_ttl == "10"}>10 minutes</option>
                    <option value="60" selected={@mcp_form_ttl == "60"}>1 hour</option>
                    <option value="600" selected={@mcp_form_ttl == "600"}>10 hours</option>
                    <option value="1440" selected={@mcp_form_ttl == "1440"}>24 hours</option>
                  </select>
                </div>

                <div class="gl-form-grid" style="grid-template-columns: 1fr 1fr;">
                  <select name="scope" class="gl-select">
                    <option value="all" selected={@mcp_form_scope == "all"}>Scope: All flags</option>
                    <%= for flag <- @flags do %>
                      <option value={flag.key} selected={@mcp_form_scope == flag.key}>
                        Only :<%= flag.key %>
                      </option>
                    <% end %>
                  </select>

                  <select name="access" class="gl-select">
                    <option value="read" selected={@mcp_form_access == "read"}>Read only</option>
                    <option value="write" selected={@mcp_form_access == "write"}>Read + Write (overrides)</option>
                    <option value="admin" selected={@mcp_form_access == "admin"}>Read + Write + Rollout/Admin</option>
                  </select>
                </div>

                <div class="gl-form-grid" style="grid-template-columns: 1fr auto auto; align-items: center;">
                  <select name="tools_preset" class="gl-select">
                    <option value="all" selected={@mcp_form_tools == "all"}>Tools: All in tier</option>
                    <option value="rollout_only" selected={@mcp_form_tools == "rollout_only"}>Tools: Rollout + Rollback only</option>
                    <option value="overrides_only" selected={@mcp_form_tools == "overrides_only"}>Tools: Overrides only</option>
                  </select>

                  <label class="gl-flex gl-muted" style="font-size: 11.5px; cursor: pointer;">
                    <input type="hidden" name="allow_entity_search" value="false" />
                    <input
                      type="checkbox"
                      name="allow_entity_search"
                      value="true"
                      checked={@mcp_form_allow_entity_search}
                    />
                    <span>Entity/PII search</span>
                  </label>

                  <button type="submit" class="gl-btn gl-btn-primary">Mint Lease</button>
                </div>

                <%= if @mcp_form_error do %>
                  <p style="color: var(--gl-danger-text); margin: 0; font-size: 12px;">
                    <%= @mcp_form_error %>
                  </p>
                <% end %>
              </form>

              <div class="gl-section-label" style="margin-top: 4px;">
                Leases &amp; Approval Requests (<%= length(@mcp_tokens) %>)
              </div>

              <%= if @mcp_tokens == [] do %>
                <div class="gl-empty">No MCP agent leases minted yet.</div>
              <% else %>
                <div id="mcp-tokens-list" class="gl-list">
                  <%= for tok <- @mcp_tokens do %>
                    <div
                      id={"mcp-token-#{tok.id}"}
                      class="gl-list-row"
                      style={if tok.status == :pending or @mcp_highlight_id == tok.id, do: "background: var(--gl-warn-soft);", else: ""}
                    >
                      <div style="flex: 1; min-width: 0;">
                        <div class="gl-flex">
                          <strong><%= tok.label %></strong>
                          <span class="gl-mono gl-muted" style="font-size: 11px;">
                            <%= if tok.session_bound?, do: "session", else: "#{tok.token_prefix}…" %>
                          </span>
                          <span class={"gl-badge #{mcp_status_class(tok.status)}"}>
                            <%= tok.status %>
                          </span>
                          <%= for p <- tok.permissions do %>
                            <span class="gl-badge"><%= p %></span>
                          <% end %>
                          <%= if tok.allowed_flags != [] do %>
                            <span class="gl-badge gl-badge-purple gl-mono">
                              <%= Enum.map_join(tok.allowed_flags, ", ", &":#{&1}") %>
                            </span>
                          <% else %>
                            <span class="gl-badge">all flags</span>
                          <% end %>
                          <%= if tok.allowed_tools != [] do %>
                            <span class="gl-badge gl-badge-info gl-mono">
                              <%= Enum.join(tok.allowed_tools, ", ") %>
                            </span>
                          <% end %>
                          <%= if not tok.allow_entity_search do %>
                            <span class="gl-badge">no PII search</span>
                          <% end %>
                        </div>
                        <%= if tok.reason do %>
                          <div style="font-size: 12px; margin-top: 4px;"><%= tok.reason %></div>
                        <% end %>
                        <div class="gl-muted" style="font-size: 11px; margin-top: 3px;">
                          <%= format_lease_expiry(tok.expires_at, tok.status, tok.requested_ttl_minutes) %>
                          <%= if tok.last_used_at do %>
                            · last used <%= format_relative_time(tok.last_used_at) %>
                          <% end %>
                        </div>
                      </div>

                      <div class="gl-flex">
                        <%= if tok.status == :pending do %>
                          <button
                            type="button"
                            id={"approve-mcp-token-#{tok.id}"}
                            phx-click="approve-mcp-token"
                            phx-value-id={tok.id}
                            class="gl-btn gl-btn-sm gl-btn-allow"
                          >
                            Approve
                          </button>
                          <button
                            type="button"
                            id={"revoke-mcp-token-#{tok.id}"}
                            phx-click="revoke-mcp-token"
                            phx-value-id={tok.id}
                            class="gl-btn gl-btn-sm gl-btn-deny"
                          >
                            Deny
                          </button>
                        <% end %>

                        <%= if tok.status == :active do %>
                          <button
                            type="button"
                            id={"revoke-mcp-token-#{tok.id}"}
                            phx-click="revoke-mcp-token"
                            phx-value-id={tok.id}
                            class="gl-btn gl-btn-sm gl-btn-deny"
                          >
                            Revoke
                          </button>
                        <% end %>
                      </div>
                    </div>
                  <% end %>
                </div>
              <% end %>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- Shared Confirmation Modal --%>
      <% confirm_modal = resolve_confirm_modal(@pending_confirm, assigns) %>
      <%= if confirm_modal do %>
        <div
          id="gl-confirm-modal"
          class="gl-palette-backdrop"
          style="z-index: 70;"
          role="dialog"
          aria-modal="true"
          aria-labelledby="gl-confirm-modal-title"
          phx-window-keydown="cancel-confirm"
          phx-key="Escape"
        >
          <div
            class="gl-palette-box"
            style="max-width: 440px;"
            phx-click-away="cancel-confirm"
          >
            <div class="gl-palette-head" style="justify-content: space-between;">
              <strong id="gl-confirm-modal-title" style="font-size: 14px;">
                <%= confirm_modal.title_prefix %><span class={if confirm_modal.mono_subject?, do: "gl-mono", else: ""}><%= confirm_modal.subject %></span><%= confirm_modal.title_suffix %>
              </strong>
              <button
                type="button"
                id="close-confirm-modal-btn"
                phx-click="cancel-confirm"
                class="gl-btn gl-btn-sm"
                aria-label="Close"
              >
                &times;
              </button>
            </div>

            <div style="padding: 16px;">
              <%= if confirm_modal.subtitle && confirm_modal.subtitle != "" do %>
                <div class="gl-muted" style="margin-bottom: 10px;">
                  <%= confirm_modal.subtitle %>
                </div>
              <% end %>

              <p style="margin: 0; font-size: 13px; line-height: 1.5;">
                <%= confirm_modal.body %>
              </p>

              <%= if confirm_modal.badges != [] do %>
                <div class="gl-flex" style="margin-top: 10px;">
                  <%= for badge <- confirm_modal.badges do %>
                    <%= if Map.get(confirm_modal, :diff_badges?, false) do %>
                      <.diff_badge line={badge} />
                    <% else %>
                      <span class="gl-badge gl-mono" style="font-size: 10.5px;"><%= badge %></span>
                    <% end %>
                  <% end %>
                </div>
              <% end %>
            </div>

            <div
              class="gl-palette-foot"
              style="justify-content: flex-end; gap: 8px; padding: 12px 16px;"
            >
              <button
                type="button"
                id="cancel-confirm-btn"
                phx-click="cancel-confirm"
                class="gl-btn"
              >
                Cancel
              </button>
              <button
                type="button"
                id="confirm-action-btn"
                phx-click="confirm-action"
                class={"gl-btn #{confirm_modal.confirm_class}"}
              >
                <%= confirm_modal.confirm_label %>
              </button>
            </div>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp build_palette_results(socket, query) do
    trimmed = String.trim(query)
    q = String.downcase(trimmed)

    flag_items =
      socket.assigns.flags
      |> rank_local_items(
        q,
        fn f ->
          group_terms =
            case f.resolved_group do
              nil -> []
              g -> [g, Greenlight.format_group_label(g)]
            end

          {[f.key | group_terms], [f.description || ""]}
        end,
        6
      )
      |> Enum.map(fn f ->
        {badge_label, badge_class} = flag_status_badge(f)

        %{
          kind: :flag,
          key: f.key,
          description: f.description || "",
          group_label: Greenlight.format_group_label(f.resolved_group),
          badge_label: badge_label,
          badge_class: badge_class
        }
      end)

    segment_items =
      socket.assigns.segments
      |> rank_local_items(q, fn s -> {[s.key, s.name || ""], [s.description || ""]} end, 6)
      |> Enum.map(fn s ->
        %{
          kind: :segment,
          key: s.key,
          name: s.name || "",
          description: s.description || "",
          member_count: length(s.members),
          rule_count: length(s.rules)
        }
      end)

    entity_items =
      if socket.assigns.entities != [] do
        Greenlight.search_all_entities(trimmed, 8)
        |> Enum.map(&Map.put(&1, :kind, :entity))
      else
        []
      end

    flag_items ++ segment_items ++ entity_items
  end

  defp rank_local_items(items, "", _fields_fn, limit), do: Enum.take(items, limit)

  defp rank_local_items(items, q, fields_fn, limit) do
    items
    |> Enum.map(fn item ->
      {primary_fields, desc_fields} = fields_fn.(item)

      primary_score =
        primary_fields
        |> Enum.map(&Greenlight.Entity.fuzzy_score(q, String.downcase(&1)))
        |> Enum.max(fn -> 0 end)

      desc_score =
        desc_fields
        |> Enum.map(fn text ->
          if String.contains?(String.downcase(text), q), do: 200, else: 0
        end)
        |> Enum.max(fn -> 0 end)

      {max(primary_score, desc_score), item}
    end)
    |> Enum.filter(fn {score, _} -> score > 0 end)
    |> Enum.sort_by(fn {score, _} -> -score end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  defp group_palette_sections(results, entities) do
    indexed = Enum.with_index(results)
    flags = Enum.filter(indexed, fn {item, _} -> item.kind == :flag end)
    segments = Enum.filter(indexed, fn {item, _} -> item.kind == :segment end)
    entity_rows = Enum.filter(indexed, fn {item, _} -> item.kind == :entity end)

    entities_heading =
      case entities do
        [] -> "Entities"
        list -> Enum.map_join(list, " & ", & &1.title)
      end

    [
      {"flags", "Flags", flags},
      {"segments", "Segments", segments},
      {"entities", entities_heading, entity_rows}
    ]
    |> Enum.reject(fn {_id, _title, list} -> list == [] end)
  end

  defp palette_placeholder([]), do: "Fuzzy search flags & segments..."

  defp palette_placeholder(entities) do
    names = Enum.map_join(entities, ", ", &String.downcase(&1.title))
    "Fuzzy search flags, segments, #{names}..."
  end

  defp navigate_palette_item(socket, %{kind: :flag, key: key}) do
    {:noreply,
     socket
     |> assign(:palette_open, false)
     |> push_dashboard_patch(%{"tab" => "flags", "flag" => key})}
  end

  defp navigate_palette_item(socket, %{kind: :segment, key: key}) do
    {:noreply,
     socket
     |> assign(:palette_open, false)
     |> push_dashboard_patch(%{"tab" => "segments", "segment" => key})}
  end

  defp navigate_palette_item(socket, %{kind: :entity, entity_type: type, id: id}) do
    {:noreply,
     socket
     |> assign(:palette_open, false)
     |> assign(:lookup_search, "")
     |> push_dashboard_patch(%{
       "tab" => "entity",
       "entity_type" => type,
       "entity_id" => id
     })}
  end

  defp push_dashboard_patch(socket, params) do
    base = socket.assigns.base_path || "/"
    clean = Enum.reject(params, fn {_k, v} -> v in [nil, ""] end)

    url =
      case clean do
        [] -> base
        list -> base <> "?" <> URI.encode_query(list)
      end

    push_patch(socket, to: url)
  end

  defp maybe_put(map, _key, val) when val in [nil, ""], do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp reload_all(socket) do
    flags = Greenlight.list_flags()
    segments = Greenlight.list_segments()

    selected_key =
      cond do
        Enum.any?(flags, &(&1.key == socket.assigns.selected_key)) -> socket.assigns.selected_key
        flags != [] -> hd(flags).key
        true -> nil
      end

    selected_segment_key =
      cond do
        Enum.any?(segments, &(&1.key == socket.assigns.selected_segment_key)) ->
          socket.assigns.selected_segment_key

        segments != [] ->
          hd(segments).key

        true ->
          nil
      end

    socket =
      socket
      |> assign(:flags, flags)
      |> assign(:segments, segments)
      |> assign(:selected_key, selected_key)
      |> assign(:selected_segment_key, selected_segment_key)
      |> maybe_reload_mcp_tokens()
      |> sync_selected_assigns()
      |> prune_stale_confirm()
      |> recompute_simulation()

    case socket.assigns.selected_entity do
      %{entity_type: type, id: id} ->
        case Greenlight.flags_for_entity(type, id) do
          {:ok, %{entity: entity, related_entities: related, flags: entity_flags}} ->
            socket
            |> assign(:selected_entity, entity)
            |> assign(:related_entities, related)
            |> assign(:entity_flags, entity_flags)

          _ ->
            socket
        end

      nil ->
        socket
    end
  end

  defp maybe_reload_mcp_tokens(socket) do
    assign(socket, :mcp_tokens, Greenlight.list_mcp_tokens())
  end

  defp sync_selected_assigns(socket) do
    selected_flag = Enum.find(socket.assigns.flags, &(&1.key == socket.assigns.selected_key))

    selected_segment =
      Enum.find(socket.assigns.segments, &(&1.key == socket.assigns.selected_segment_key))

    audit_logs =
      if selected_flag,
        do: Greenlight.list_audit_logs(flag: selected_flag.key, limit: 25),
        else: []

    payload_draft =
      if selected_flag && not is_nil(selected_flag.payload),
        do: format_pretty_json(selected_flag.payload),
        else: ""

    blocked_overrides = compute_blocked_overrides(selected_flag)
    blocked_search = compute_blocked_search_entities(selected_flag, socket.assigns.override_results)

    socket
    |> assign(:selected_flag, selected_flag)
    |> assign(:selected_segment, selected_segment)
    |> assign(:audit_logs, audit_logs)
    |> assign(:payload_draft, payload_draft)
    |> assign(:blocked_overrides, blocked_overrides)
    |> assign(:blocked_search_entities, blocked_search)
  end

  defp compute_blocked_overrides(%{key: key, requires: reqs, overrides: overrides})
       when is_list(reqs) and reqs != [] do
    targets =
      overrides
      |> Enum.filter(& &1.enabled)
      |> Enum.map(&{&1.entity_type, &1.entity_id})

    Greenlight.blocked_prerequisites_for_entities(key, targets)
  end

  defp compute_blocked_overrides(_), do: %{}

  defp compute_blocked_search_entities(%{key: key, requires: reqs}, results)
       when is_list(reqs) and reqs != [] and is_list(results) and results != [] do
    targets = Enum.map(results, &{&1.entity_type, &1.id})
    Greenlight.blocked_prerequisites_for_entities(key, targets)
  end

  defp compute_blocked_search_entities(_, _), do: %{}

  defp recompute_simulation(socket) do
    case socket.assigns.selected_key do
      nil ->
        assign(socket, :sim_result, nil)

      key ->
        opts =
          socket.assigns.sim_picks
          |> Enum.map(fn {type, %{id: id}} -> {"#{type}_id", id} end)
          |> Keyword.put(:track, false)

        {enabled?, resolved_payload, reason} = Greenlight.evaluate_payload(key, opts)

        assign(socket, :sim_result, %{
          enabled?: enabled?,
          payload: resolved_payload,
          reason: Greenlight.format_reason(reason)
        })
    end
  end

  defp set_notice(socket, kind, message) do
    ref = make_ref()

    if kind in [:success, :warn] and connected?(socket) do
      delay = if kind == :warn, do: 6_000, else: 3_000
      Process.send_after(self(), {:clear_notice, ref}, delay)
    end

    assign(socket, :notice, %{kind: kind, message: message, ref: ref})
  end

  defp current_actor_label(socket) do
    case socket.assigns[:actor_resolver] do
      [mod_str, fun_str] when is_binary(mod_str) and is_binary(fun_str) ->
        try do
          mod = String.to_existing_atom(mod_str)
          fun = String.to_existing_atom(fun_str)
          apply(mod, fun, [socket.assigns])
        rescue
          _ -> default_actor_label(socket)
        end

      _ ->
        default_actor_label(socket)
    end
  end

  defp default_actor_label(socket) do
    case socket.assigns[:current_user] do
      %{email: email} when is_binary(email) and email != "" -> email
      %{id: id} -> to_string(id)
      _ -> nil
    end
  end

  defp valid_entity_type?(entities, type) do
    Enum.any?(entities, &(&1.type == type))
  end

  attr :line, :string, required: true

  defp diff_badge(assigns) do
    assigns = assign(assigns, :parsed, parse_diff_line(assigns.line))

    ~H"""
    <%= case @parsed do %>
      <% {:add, text} -> %>
        <span class="gl-diff-badge gl-diff-add gl-mono"><%= text %></span>
      <% {:del, text} -> %>
        <span class="gl-diff-badge gl-diff-del gl-mono"><%= text %></span>
      <% {:change, label, old_val, new_val} -> %>
        <span class="gl-diff-badge gl-mono">
          <%= if label do %>
            <span class="gl-diff-label"><%= label %>:</span>
          <% end %>
          <span class="gl-diff-old"><%= old_val %></span>
          <span class="gl-diff-arrow" aria-hidden="true">→</span>
          <span class="gl-diff-new"><%= new_val %></span>
        </span>
      <% {:neutral, text} -> %>
        <span class="gl-diff-badge gl-mono"><%= text %></span>
    <% end %>
    """
  end

  defp parse_diff_line("+" <> _ = line), do: {:add, line}
  defp parse_diff_line("-" <> _ = line), do: {:del, line}
  defp parse_diff_line("Flag deleted" = line), do: {:del, line}

  defp parse_diff_line(line) do
    case String.split(line, " → ", parts: 2) do
      [left, after_val] ->
        case String.split(left, ": ", parts: 2) do
          [label, "payload " <> before_val] ->
            {:change, "#{label} payload", before_val, after_val}

          [label, before_val] ->
            {:change, label, before_val, after_val}

          [before_val] ->
            {:change, nil, before_val, after_val}
        end

      _ ->
        {:neutral, line}
    end
  end

  attr :entities, :list, required: true
  attr :selected, :string, required: true
  attr :event, :string, required: true
  attr :id_prefix, :string, required: true
  attr :full_width, :boolean, default: false

  defp entity_type_picker(assigns) do
    ~H"""
    <%= if length(@entities) <= 3 do %>
      <div class="gl-seg" style={if @full_width, do: "width: 100%;", else: ""}>
        <%= for entity <- @entities do %>
          <button
            type="button"
            id={"#{@id_prefix}-#{entity.type}"}
            phx-click={@event}
            phx-value-type={entity.type}
            style={if @full_width, do: "flex: 1;", else: ""}
            class={if @selected == entity.type, do: "is-active", else: ""}
          >
            <%= entity.title %>
          </button>
        <% end %>
      </div>
    <% else %>
      <form
        id={"#{@id_prefix}-form"}
        phx-change={@event}
        style={if @full_width, do: "width: 100%;", else: ""}
      >
        <select
          id={"#{@id_prefix}-select"}
          name="type"
          aria-label="Entity type"
          class="gl-select"
          style={if @full_width, do: "width: 100%;", else: "min-width: 150px;"}
        >
          <%= for entity <- @entities do %>
            <option value={entity.type} selected={@selected == entity.type}>
              <%= entity.title %>
            </option>
          <% end %>
        </select>
      </form>
    <% end %>
    """
  end

  defp entity_tab_label([]), do: "By Entity"

  defp entity_tab_label(entities) when length(entities) <= 2 do
    "By " <> Enum.map_join(entities, " / ", & &1.singular)
  end

  defp entity_tab_label(_entities), do: "By Entity"

  defp overrides_heading([]), do: "Entity Overrides"

  defp overrides_heading(entities) when length(entities) <= 2 do
    Enum.map_join(entities, " & ", & &1.title) <> " Overrides"
  end

  defp overrides_heading(_entities), do: "Entity Overrides"

  defp precedence_label(entities, has_prerequisites?) do
    prefix =
      case entities do
        [] -> "Entity overrides"
        list -> Enum.map_join(list, " → ", &"#{&1.singular} override")
      end

    prereq_prefix = if has_prerequisites?, do: "Prerequisites → ", else: ""
    "Precedence: #{prereq_prefix}#{prefix} → Global ON → Segments → Rules → % Rollout → Default"
  end

  defp search_placeholder(entities, type) do
    case Enum.find(entities, &(&1.type == type)) do
      %{title: title} -> "Search #{String.downcase(title)} or ID..."
      nil -> "Search..."
    end
  end

  defp format_changeset_error(%Ecto.Changeset{} = cs) do
    cs
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field} #{Enum.join(errs, ", ")}" end)
  end

  defp format_changeset_error(other), do: inspect(other)

  defp filtered_flags(flags, ""), do: flags

  defp filtered_flags(flags, query) do
    q = String.downcase(String.trim(query))

    Enum.filter(flags, fn f ->
      group_str = String.downcase(f.resolved_group || "")
      group_label = String.downcase(Greenlight.format_group_label(f.resolved_group) || "")

      String.contains?(String.downcase(f.key), q) or
        String.contains?(String.downcase(f.description || ""), q) or
        String.contains?(group_str, q) or
        String.contains?(group_label, q) or
        Enum.any?(f.requires || [], &String.contains?(String.downcase(&1), q))
    end)
  end

  defp section_dom_id(id) when is_binary(id) do
    id
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_-]+/, "-")
    |> String.trim("-")
  end

  defp prerequisite_badge_class(flags_by_key, req_key) do
    case Map.get(flags_by_key, req_key) do
      %{enabled: true} ->
        "is-on"

      %{overrides: ovs, segment_keys: segs, rules: rules, rollout_percentage: pct}
      when ovs != [] or segs != [] or rules != [] or pct > 0 ->
        ""

      _ ->
        "is-off"
    end
  end

  defp prerequisite_status_text(flags_by_key, req_key) do
    case Map.get(flags_by_key, req_key) do
      nil ->
        "unregistered"

      flag ->
        {label, _cls} = flag_status_badge(flag)
        label
    end
  end

  defp prerequisite_tooltip(flags_by_key, req_key) do
    status = prerequisite_status_text(flags_by_key, req_key)
    "Prerequisite :#{req_key} (#{status}) must evaluate to true for the same context"
  end

  defp execute_confirmed_action(%{action: :toggle_global, key: key, next_enabled: next_val}, socket) do
    case Greenlight.set_global(key, next_val, actor: current_actor_label(socket)) do
      {:ok, _} ->
        label = if next_val, do: "enabled globally", else: "disabled globally"
        {:noreply, socket |> reload_all() |> set_notice(:success, ":#{key} #{label}")}

      {:error, cs} ->
        {:noreply, set_notice(socket, :danger, format_changeset_error(cs))}
    end
  end

  defp execute_confirmed_action(%{action: :rollback_audit, id: id}, socket) do
    case Greenlight.rollback_flag(id, actor: current_actor_label(socket)) do
      {:ok, restored} ->
        {:noreply,
         socket
         |> reload_all()
         |> set_notice(:success, "Rolled back :#{restored.key}")}

      {:error, :no_before_state} ->
        {:noreply, set_notice(socket, :danger, "Cannot roll back initial creation entry.")}

      {:error, _} ->
        {:noreply, set_notice(socket, :danger, "Could not roll back change.")}
    end
  end

  defp execute_confirmed_action(%{action: :clear_payload, key: key}, socket) do
    case Greenlight.set_payload(key, nil, actor: current_actor_label(socket)) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:payload_error, nil)
         |> reload_all()
         |> set_notice(:success, "Cleared default payload for :#{key}")}

      {:error, cs} ->
        {:noreply, assign(socket, :payload_error, format_changeset_error(cs))}
    end
  end

  defp execute_confirmed_action(%{action: :reset_flag_stats, key: key}, socket) do
    Greenlight.reset_stats(key)
    {:noreply, socket |> reload_all() |> set_notice(:success, "Reset evaluation stats for :#{key}")}
  end

  defp execute_confirmed_action(
         %{action: :revoke_mcp_token, id: id, status: status},
         %{assigns: %{mcp_enabled: true}} = socket
       ) do
    case Greenlight.revoke_mcp_token(id) do
      {:ok, _} ->
        msg =
          if status == :pending,
            do: "Denied MCP elevation request",
            else: "Revoked MCP agent lease"

        {:noreply,
         socket
         |> assign(:mcp_tokens, Greenlight.list_mcp_tokens())
         |> set_notice(:success, msg)}

      {:error, _} ->
        {:noreply, set_notice(socket, :danger, "Could not revoke lease.")}
    end
  end

  defp execute_confirmed_action(%{action: :delete_flag, key: key}, socket) do
    if Greenlight.known_flag?(key) do
      {:noreply, set_notice(socket, :danger, "Registered code flags cannot be deleted.")}
    else
      case Greenlight.delete_flag(key, actor: current_actor_label(socket)) do
        {:ok, _} ->
          flags = Greenlight.list_flags()

          next_key =
            case flags do
              [first | _] -> first.key
              [] -> nil
            end

          {:noreply,
           socket
           |> assign(:selected_key, next_key)
           |> reload_all()
           |> set_notice(:success, "Deleted flag :#{key}")}

        {:error, _} ->
          {:noreply, set_notice(socket, :danger, "Could not delete flag.")}
      end
    end
  end

  defp execute_confirmed_action(%{action: :delete_segment, key: key}, socket) do
    case Greenlight.delete_segment(key) do
      {:ok, _} ->
        segments = Greenlight.list_segments()

        next_seg =
          case segments do
            [first | _] -> first.key
            [] -> nil
          end

        {:noreply,
         socket
         |> assign(:selected_segment_key, next_seg)
         |> reload_all()
         |> set_notice(:success, "Deleted segment @#{key}")}

      {:error, _} ->
        {:noreply, set_notice(socket, :danger, "Could not delete segment.")}
    end
  end

  defp execute_confirmed_action(_pending, socket), do: {:noreply, socket}

  defp prune_stale_confirm(%{assigns: %{pending_confirm: nil}} = socket), do: socket

  defp prune_stale_confirm(socket) do
    if resolve_confirm_modal(socket.assigns.pending_confirm, socket.assigns) do
      socket
    else
      assign(socket, :pending_confirm, nil)
    end
  end

  defp resolve_confirm_modal(nil, _assigns), do: nil

  defp resolve_confirm_modal(%{action: :toggle_global, key: key, next_enabled: next_enabled}, assigns) do
    case Enum.find(assigns.flags, &(&1.key == key)) do
      nil ->
        nil

      flag ->
        targeting = flag_targeting_summary(flag)
        flags_by_key = Map.new(assigns.flags, &{&1.key, &1})

        off_reqs =
          (flag.requires || [])
          |> Enum.filter(fn req_key ->
            prerequisite_badge_class(flags_by_key, req_key) == "is-off"
          end)

        dependent_flags = flag.required_by || []

        {body, badges} =
          cond do
            next_enabled and off_reqs != [] ->
              {
                "Turning this flag ON globally will enable it whenever its prerequisites are also enabled. Note that the following prerequisite flag(s) are currently OFF:",
                Enum.map(off_reqs, &"↳ requires :#{&1}")
              }

            next_enabled ->
              {
                "Turning this flag ON globally will enable it for everyone immediately (except entities with an explicit OFF override).",
                []
              }

            targeting != "" and dependent_flags != [] ->
              {
                "Turning this flag OFF globally will fall back to its configured targeting (#{targeting}). Any context where this flag evaluates to OFF will also block dependent flags:",
                Enum.map(dependent_flags, &":#{&1}")
              }

            dependent_flags != [] ->
              {
                "Turning this flag OFF globally will disable it for everyone immediately and also block dependent flags that require it:",
                Enum.map(dependent_flags, &":#{&1}")
              }

            targeting != "" ->
              {
                "Turning this flag OFF globally will stop enabling it for everyone. It will fall back to its configured targeting (#{targeting}).",
                []
              }

            true ->
              {
                "Turning this flag OFF globally will disable it for everyone immediately.",
                []
              }
          end

        %{
          title_prefix: if(next_enabled, do: "Enable ", else: "Disable "),
          subject: ":#{flag.key}",
          mono_subject?: true,
          title_suffix: " globally?",
          subtitle: flag.description,
          body: body,
          badges: badges,
          confirm_label: if(next_enabled, do: "Enable globally", else: "Disable globally"),
          confirm_class: if(next_enabled, do: "gl-btn-primary", else: "gl-btn-deny")
        }
    end
  end

  defp resolve_confirm_modal(%{action: :rollback_audit, id: id} = pending, assigns) do
    match =
      assigns.audit_logs
      |> Enum.with_index()
      |> Enum.find(fn {e, _idx} -> to_string(e.id) == to_string(id) end)

    case match do
      nil ->
        nil

      {entry, newer_count} ->
        flag_key = assigns.selected_key || entry.flag_key
        diff = Map.get(pending, :diff) || []
        older? = newer_count > 0
        newer_noun = if newer_count == 1, do: "change", else: "changes"

        body =
          cond do
            diff == [] ->
              ":#{flag_key} already matches its snapshot immediately before this change."

            older? ->
              "This rewinds :#{flag_key} to its full snapshot before this change (also reverting #{newer_count} newer #{newer_noun}), applying the following updates:"

            true ->
              "This undoes the latest change and restores :#{flag_key} to its prior snapshot, applying the following updates:"
          end

        subtitle =
          if older? do
            "Restoring state before \"#{entry.summary}\" (by #{entry.actor}) · reverts #{newer_count} newer #{newer_noun}"
          else
            "Undoing \"#{entry.summary}\" (by #{entry.actor})"
          end

        %{
          title_prefix: if(older?, do: "Restore ", else: "Roll back "),
          subject: ":#{flag_key}",
          mono_subject?: true,
          title_suffix: "?",
          subtitle: subtitle,
          body: body,
          badges: diff,
          diff_badges?: true,
          confirm_label: if(older?, do: "Restore snapshot", else: "Roll back flag"),
          confirm_class: "gl-btn-deny"
        }
    end
  end

  defp resolve_confirm_modal(%{action: :clear_payload, key: key}, assigns) do
    case Enum.find(assigns.flags, &(&1.key == key)) do
      nil ->
        nil

      flag ->
        %{
          title_prefix: "Clear default payload for ",
          subject: ":#{flag.key}",
          mono_subject?: true,
          title_suffix: "?",
          subtitle: flag.description,
          body:
            "This removes the default JSON payload (setting it to null) for everyone receiving :#{flag.key}. Callers expecting payload keys may fall back to defaults.",
          badges: [],
          confirm_label: "Clear payload",
          confirm_class: "gl-btn-deny"
        }
    end
  end

  defp resolve_confirm_modal(%{action: :reset_flag_stats, key: key}, assigns) do
    case Enum.find(assigns.flags, &(&1.key == key)) do
      nil ->
        nil

      flag ->
        body =
          if flag.stats.total > 0 do
            "This permanently clears #{flag.stats.total} recorded evaluations and the last-evaluated timestamp for :#{flag.key}. Stats cannot be restored via audit rollback."
          else
            "This permanently clears recorded evaluation counters and the last-evaluated timestamp for :#{flag.key}. Stats cannot be restored via audit rollback."
          end

        %{
          title_prefix: "Reset eval stats for ",
          subject: ":#{flag.key}",
          mono_subject?: true,
          title_suffix: "?",
          subtitle: nil,
          body: body,
          badges: [],
          confirm_label: "Reset stats",
          confirm_class: "gl-btn-deny"
        }
    end
  end

  defp resolve_confirm_modal(%{action: :revoke_mcp_token, id: id}, assigns) do
    case Enum.find(assigns.mcp_tokens, &(to_string(&1.id) == to_string(id))) do
      nil ->
        nil

      tok ->
        scope =
          if tok.allowed_flags == [],
            do: "all flags",
            else: Enum.map_join(tok.allowed_flags, ", ", &":#{&1}")

        perms = Enum.join(tok.permissions || [], ", ")
        subtitle = "#{scope} · #{perms}"

        if tok.status == :pending do
          %{
            title_prefix: "Deny MCP request \"",
            subject: tok.label,
            mono_subject?: false,
            title_suffix: "\"?",
            subtitle: subtitle,
            body:
              "This permanently denies the pending MCP elevation request. The agent will need to submit a new request.",
            badges: [],
            confirm_label: "Deny request",
            confirm_class: "gl-btn-deny"
          }
        else
          %{
            title_prefix: "Revoke MCP lease \"",
            subject: tok.label,
            mono_subject?: false,
            title_suffix: "\"?",
            subtitle: subtitle,
            body:
              "This immediately invalidates the agent's bearer token. Any active MCP sessions using this lease will stop working right away.",
            badges: [],
            confirm_label: "Revoke lease",
            confirm_class: "gl-btn-deny"
          }
        end
    end
  end

  defp resolve_confirm_modal(%{action: :delete_flag, key: key}, assigns) do
    case Enum.find(assigns.flags, &(&1.key == key)) do
      nil ->
        nil

      flag ->
        targeting = flag_targeting_summary(flag)

        body =
          if targeting != "" do
            "This permanently deletes :#{flag.key} along with its configured targeting (#{targeting})."
          else
            "This permanently deletes :#{flag.key} and its configuration."
          end

        %{
          title_prefix: "Delete flag ",
          subject: ":#{flag.key}",
          mono_subject?: true,
          title_suffix: "?",
          subtitle: flag.description,
          body: body,
          badges: [],
          confirm_label: "Delete flag",
          confirm_class: "gl-btn-deny"
        }
    end
  end

  defp resolve_confirm_modal(%{action: :delete_segment, key: key}, assigns) do
    case Enum.find(assigns.segments, &(&1.key == key)) do
      nil ->
        nil

      seg ->
        contents =
          []
          |> maybe_append_count(length(seg.members), "member", "members")
          |> maybe_append_count(length(seg.rules), "rule", "rules")
          |> Enum.join(", ")

        flag_count = length(seg.flag_keys)

        detach_part =
          case flag_count do
            0 -> ""
            1 -> " and detach it from 1 flag"
            n -> " and detach it from #{n} flags"
          end

        contents_part = if contents != "", do: " (#{contents})", else: ""

        %{
          title_prefix: "Delete segment ",
          subject: "@#{seg.key}",
          mono_subject?: true,
          title_suffix: "?",
          subtitle: if(seg.description != "", do: seg.description, else: seg.name),
          body: "This permanently deletes @#{seg.key}#{contents_part}#{detach_part}.",
          badges: Enum.map(seg.flag_keys, &":#{&1}"),
          confirm_label: "Delete segment",
          confirm_class: "gl-btn-deny"
        }
    end
  end

  defp flag_targeting_summary(flag) do
    parts =
      []
      |> maybe_append_count(length(flag.overrides), "override", "overrides")
      |> maybe_append_count(length(flag.segment_keys), "segment", "segments")
      |> maybe_append_count(length(flag.rules), "rule", "rules")
      |> maybe_append_rollout(flag.rollout_percentage)

    Enum.join(parts, ", ")
  end

  defp maybe_append_count(parts, 0, _singular, _plural), do: parts
  defp maybe_append_count(parts, 1, singular, _plural), do: parts ++ ["1 #{singular}"]
  defp maybe_append_count(parts, n, _singular, plural), do: parts ++ ["#{n} #{plural}"]

  defp maybe_append_rollout(parts, pct) when is_integer(pct) and pct > 0,
    do: parts ++ ["#{pct}% rollout"]

  defp maybe_append_rollout(parts, _pct), do: parts

  defp flag_status_badge(flag) do
    cond do
      flag.enabled ->
        {"Global ON", "gl-badge-on"}

      flag.overrides != [] or flag.segment_keys != [] or flag.rules != [] or
          flag.rollout_percentage > 0 ->
        {"Targeted", "gl-badge-warn"}

      true ->
        {"OFF", ""}
    end
  end

  defp health_badge(:ready_to_cleanup), do: {"Ready to clean up", "gl-badge-warn"}
  defp health_badge(:active), do: {"Active", "gl-badge-on"}
  defp health_badge(:unused), do: {"Unused", ""}

  defp mcp_status_class(:active), do: "gl-badge-on"
  defp mcp_status_class(:pending), do: "gl-badge-warn"
  defp mcp_status_class(:revoked), do: "gl-badge-deny"
  defp mcp_status_class(:expired), do: ""

  defp format_lease_expiry(%DateTime{} = expires_at, :pending, requested_ttl) do
    mins = requested_ttl || 60
    diff = max(0, DateTime.diff(expires_at, DateTime.utc_now(), :second))
    "pending approval for #{mins}m lease · request expires in #{div(diff, 60)}m"
  end

  defp format_lease_expiry(%DateTime{} = expires_at, :active, _requested_ttl) do
    diff = max(0, DateTime.diff(expires_at, DateTime.utc_now(), :second))

    cond do
      diff < 60 -> "expires in #{diff}s"
      diff < 3600 -> "expires in #{div(diff, 60)}m"
      diff < 86_400 -> "expires in #{div(diff, 3600)}h #{rem(div(diff, 60), 60)}m"
      true -> "expires in #{div(diff, 86_400)}d"
    end
  end

  defp format_lease_expiry(_dt, :revoked, _), do: "revoked"
  defp format_lease_expiry(_dt, :expired, _), do: "expired"

  defp audit_action_class("rolled_back"), do: "gl-badge-warn"
  defp audit_action_class("global_toggled"), do: "gl-badge-on"
  defp audit_action_class("payload_updated"), do: "gl-badge-info"
  defp audit_action_class("flag_deleted"), do: "gl-badge-deny"
  defp audit_action_class(_), do: "gl-badge-purple"

  defp parse_optional_json(""), do: {:ok, nil}

  defp parse_optional_json(raw) do
    case Jason.decode(raw) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, "Invalid JSON — enter a valid JSON value (e.g. {\"model\": \"pro\"})"}
    end
  end

  defp format_pretty_json(nil), do: ""

  defp format_pretty_json(value) do
    Jason.encode!(value, pretty: true)
  end

  defp format_relative_time(nil), do: "Never"

  defp format_relative_time(%DateTime{} = dt) do
    diff = max(0, DateTime.diff(DateTime.utc_now(), dt, :second))

    cond do
      diff < 5 -> "just now"
      diff < 60 -> "#{diff}s ago"
      diff < 3600 -> "#{div(diff, 60)}m ago"
      diff < 86_400 -> "#{div(diff, 3600)}h ago"
      true -> "#{div(diff, 86_400)}d ago"
    end
  end

  defp override_for_entity(flag, entity_type, entity_id) do
    Enum.find(flag.overrides, fn o ->
      o.entity_type == entity_type and o.entity_id == entity_id
    end)
  end

  defp segment_has_member?(segment, entity_type, entity_id) do
    Enum.any?(segment.members, fn m ->
      m.entity_type == entity_type and m.entity_id == entity_id
    end)
  end
end
