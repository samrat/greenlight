defmodule Greenlight.Audit do
  @moduledoc """
  Static AST scanner for discovering `Greenlight.enabled?/1-2` and
  `Greenlight.evaluate/1-2` call sites across your codebase and cross-checking
  them against registered config flags and database records.

  Resolves both literal flag keys (`Greenlight.enabled?(:my_flag, ...)`) and
  local module attributes (`@feature_flag :new_editor` →
  `Greenlight.enabled?(@feature_flag, ...)`).
  """

  alias Greenlight.Config

  @flag_functions [:enabled?, :evaluate, :payload, :evaluate_payload]
  @max_scan_files 500
  @max_file_bytes 524_288

  @doc """
  Validates caller-supplied paths (e.g. from MCP `audit_flags`) so only
  relative paths inside `lib/` can be scanned, preventing path traversal.
  """
  def validate_mcp_paths(paths) when is_list(paths) do
    normalized = Enum.map(paths, &(&1 |> to_string() |> String.trim()))

    invalid =
      Enum.find(normalized, fn p ->
        parts = Path.split(p)

        p == "" or
          Path.type(p) != :relative or
          ".." in parts or
          List.first(parts) != "lib" or
          String.contains?(p, "\0")
      end)

    case invalid do
      nil ->
        {:ok, normalized}

      bad ->
        {:error,
         "Invalid audit path #{inspect(bad)}: only relative paths inside lib/ are allowed"}
    end
  end

  def validate_mcp_paths(_), do: {:ok, ["lib"]}

  @doc """
  Scans `.ex` / `.heex` (Elixir `.ex`) files under `paths` (defaults to `["lib"]`)
  and returns an audit report:

      %{
        references: %{"new_editor" => [%{file: "lib/...", line: 25}, ...]},
        active: [...],
        unregistered: [...],
        stale: [...]
      }
  """
  def run(opts \\ []) do
    paths = Keyword.get(opts, :paths, ["lib"])
    include_db? = Keyword.get(opts, :include_db, true)

    references = scan_paths(paths)
    code_keys = MapSet.new(Map.keys(references))

    registered_keys =
      Config.known_flags()
      |> Enum.map(& &1.key)
      |> MapSet.new()

    db_keys =
      if include_db? do
        try do
          Greenlight.list_flags()
          |> Enum.filter(& &1.persisted?)
          |> Enum.map(& &1.key)
          |> MapSet.new()
        rescue
          _ -> MapSet.new()
        end
      else
        MapSet.new()
      end

    known_all = MapSet.union(registered_keys, db_keys)

    active =
      code_keys
      |> MapSet.intersection(known_all)
      |> Enum.sort()
      |> Enum.map(fn key ->
        %{
          key: key,
          registered?: MapSet.member?(registered_keys, key),
          in_db?: MapSet.member?(db_keys, key),
          locations: Map.get(references, key, [])
        }
      end)

    unregistered =
      code_keys
      |> MapSet.difference(registered_keys)
      |> Enum.sort()
      |> Enum.map(fn key ->
        %{
          key: key,
          in_db?: MapSet.member?(db_keys, key),
          locations: Map.get(references, key, [])
        }
      end)

    stale =
      known_all
      |> MapSet.difference(code_keys)
      |> Enum.sort()
      |> Enum.map(fn key ->
        %{
          key: key,
          registered?: MapSet.member?(registered_keys, key),
          in_db?: MapSet.member?(db_keys, key)
        }
      end)

    %{
      references: references,
      active: active,
      unregistered: unregistered,
      stale: stale
    }
  end

  @doc """
  Scans all `.ex` files under `paths` and returns `%{flag_key => [%{file, line}]}`.
  """
  def scan_paths(paths) when is_list(paths) do
    paths
    |> Enum.flat_map(fn path ->
      cond do
        File.regular?(path) -> [path]
        File.dir?(path) -> Path.wildcard(Path.join(path, "**/*.ex"))
        true -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.take(@max_scan_files)
    |> Enum.reduce(%{}, fn file, acc ->
      case scan_file(file) do
        {:ok, found} ->
          Enum.reduce(found, acc, fn {flag_key, loc}, inner ->
            Map.update(inner, flag_key, [loc], &(&1 ++ [loc]))
          end)

        :error ->
          acc
      end
    end)
  end

  def scan_file(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         true <- size <= @max_file_bytes,
         {:ok, source} <- File.read(path),
         {:ok, ast} <- Code.string_to_quoted(source, file: path) do
      {:ok, extract_from_ast(ast, path)}
    else
      _ -> :error
    end
  end

  def extract_from_ast(ast, file \\ "source.ex") do
    # First pass: collect literal module attributes like `@feature_flag :new_editor`
    {_, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _meta, [{attr_name, _, [val]}]} = node, acc
        when is_atom(attr_name) and (is_atom(val) or is_binary(val)) and not is_nil(val) ->
          {node, Map.put(acc, attr_name, normalize_key(val))}

        node, acc ->
          {node, acc}
      end)

    # Second pass: find `Greenlight.enabled?/1-2` and `Greenlight.evaluate/1-2` calls
    {_, hits} =
      Macro.prewalk(ast, [], fn
        {{:., _dot_meta, [{:__aliases__, _, aliases}, fun]}, call_meta, [flag_arg | _rest]} = node,
        acc
        when fun in @flag_functions ->
          if List.last(aliases) == :Greenlight do
            case resolve_flag_arg(flag_arg, attrs) do
              {:ok, flag_key} ->
                line = Keyword.get(call_meta, :line, 0)
                {node, [{flag_key, %{file: file, line: line}} | acc]}

              :skip ->
                {node, acc}
            end
          else
            {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(hits)
  end

  defp resolve_flag_arg(val, _attrs) when is_atom(val) and not is_nil(val),
    do: {:ok, normalize_key(val)}

  defp resolve_flag_arg(val, _attrs) when is_binary(val) and val != "",
    do: {:ok, normalize_key(val)}

  defp resolve_flag_arg({:@, _, [{attr_name, _, nil}]}, attrs) when is_atom(attr_name) do
    case Map.fetch(attrs, attr_name) do
      {:ok, key} -> {:ok, key}
      :error -> :skip
    end
  end

  defp resolve_flag_arg(_, _), do: :skip

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key) when is_binary(key), do: key |> String.trim() |> String.downcase()
end
