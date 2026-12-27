defmodule Mix.Tasks.Greenlight.Audit do
  @shortdoc "Scans lib/ for Greenlight flag references and reports stale or unregistered flags"
  @moduledoc """
  Scans your codebase for `Greenlight.enabled?/1-2` and `Greenlight.evaluate/1-2`
  references and compares them against registered config flags and database records.

      mix greenlight.audit
      mix greenlight.audit --no-db
      mix greenlight.audit --strict

  ## Options

    * `--strict` - Exits with status 1 if any stale or unregistered flags are found (useful in CI)
    * `--no-db` - Skip querying the database (only compare `lib/` against `config :greenlight, flags:`)
    * `--path` - Directory or file to scan (repeatable, defaults to `lib`)
  """

  use Mix.Task

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [strict: :boolean, db: :boolean, path: :keep]
      )

    include_db? = Keyword.get(opts, :db, true)
    strict? = Keyword.get(opts, :strict, false)
    paths = case Keyword.get_values(opts, :path) do
      [] -> ["lib"]
      list -> list
    end

    if include_db? do
      Mix.Task.run("app.start")
    else
      Mix.Task.run("compile")
    end

    report = Greenlight.Audit.run(paths: paths, include_db: include_db?)

    Mix.shell().info("\nGreenlight Flag Audit")
    Mix.shell().info(String.duplicate("─", 48))

    print_active(report.active)
    print_unregistered(report.unregistered)
    print_stale(report.stale)

    Mix.shell().info("")

    if strict? and (report.unregistered != [] or report.stale != []) do
      Mix.raise(
        "Greenlight audit failed: #{length(report.unregistered)} unregistered, #{length(report.stale)} stale"
      )
    end
  end

  defp print_active([]) do
    Mix.shell().info("Active flags: none")
  end

  defp print_active(active) do
    Mix.shell().info("Active flags (#{length(active)}):")

    Enum.each(active, fn item ->
      locs = Enum.map_join(item.locations, ", ", &"#{&1.file}:#{&1.line}")
      Mix.shell().info("  ✓ :#{item.key} (#{length(item.locations)} refs: #{locs})")
    end)
  end

  defp print_unregistered([]), do: :ok

  defp print_unregistered(unregistered) do
    Mix.shell().info("\nUnregistered flags (#{length(unregistered)}):")
    hint = flag_registry_hint()

    Enum.each(unregistered, fn item ->
      locs = Enum.map_join(item.locations, ", ", &"#{&1.file}:#{&1.line}")
      Mix.shell().info("  ! :#{item.key} — add to #{hint} (#{locs})")
    end)
  end

  defp flag_registry_hint do
    case Application.get_env(:greenlight, :flags) do
      mod when is_atom(mod) and not is_nil(mod) -> "`#{inspect(mod)}.flags/0`"
      {mod, fun, args} when is_atom(mod) and is_atom(fun) and is_list(args) -> "`#{inspect(mod)}.#{fun}/#{length(args)}`"
      _ -> "`config :greenlight, flags:`"
    end
  end

  defp print_stale([]), do: :ok

  defp print_stale(stale) do
    Mix.shell().info("\nStale / unreferenced in code (#{length(stale)}):")

    Enum.each(stale, fn item ->
      where =
        []
        |> then(fn acc -> if item.in_db?, do: ["DB" | acc], else: acc end)
        |> then(fn acc -> if item.registered?, do: ["config" | acc], else: acc end)
        |> Enum.join(" + ")

      Mix.shell().info("  ⚠ :#{item.key} (exists in #{where}, 0 references in code)")
    end)
  end
end
