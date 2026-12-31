defmodule Orchestrator.Export.Slug do
  @moduledoc """
  Filename slugging for exported derivatives, per §4 of the bridge spec:

  > **Naming:** lowercase, non-alphanumerics → `-`, collapse repeats.
  > `_DSC3453.jpeg` → `dsc3453.webp`. Collisions get a `-2` suffix.

  Note the spec's own §2/§3 examples show `dsc_2072.webp`, which retains an
  underscore and therefore contradicts the rule above. The rule wins — it is
  the normative sentence and the example is illustrative prose.
  """

  @fallback "photo"

  @doc """
  Slugify a filename or arbitrary string.

  Downcases, replaces every run of non-alphanumerics with a single `-`, and
  trims leading/trailing `-`. An input with no alphanumerics at all (e.g.
  `"___.jpg"`) would slug to the empty string, which is not a usable
  filename, so it falls back to `"#{@fallback}"`.

      iex> Orchestrator.Export.Slug.slugify("_DSC3453.jpeg")
      "dsc3453"

      iex> Orchestrator.Export.Slug.slugify("Sunset  at (Big Sur).JPG")
      "sunset-at-big-sur"
  """
  @spec slugify(String.t()) :: String.t()
  def slugify(name) when is_binary(name) do
    name
    |> Path.basename()
    |> strip_extension()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> @fallback
      slug -> slug
    end
  end

  @doc """
  Return a slug not already present in `taken`, plus the updated set.

  First collision gets `-2`, then `-3`, and so on — matching the spec's
  "collisions get a `-2` suffix" while staying well-defined for a third.

      iex> {a, taken} = Orchestrator.Export.Slug.allocate("dsc3453", MapSet.new())
      iex> {b, _} = Orchestrator.Export.Slug.allocate("dsc3453", taken)
      iex> {a, b}
      {"dsc3453", "dsc3453-2"}
  """
  @spec allocate(String.t(), MapSet.t()) :: {String.t(), MapSet.t()}
  def allocate(base, taken) do
    slug = if MapSet.member?(taken, base), do: next_free(base, taken, 2), else: base
    {slug, MapSet.put(taken, slug)}
  end

  defp next_free(base, taken, n) do
    candidate = "#{base}-#{n}"
    if MapSet.member?(taken, candidate), do: next_free(base, taken, n + 1), else: candidate
  end

  # Strips one trailing segment, and only when it looks like an extension:
  # 1–5 alphanumerics. `Path.rootname/1` would happily eat the tail of
  # "2024-06-01.sunset" or "IMG.2026-07-28"; the length bound leaves those
  # alone. It cannot distinguish "shot 3.5mm" (no extension) from a real
  # one — but every path this sees comes from `Photo.file_path`, which
  # always carries an image extension.
  defp strip_extension(name) do
    case Regex.run(~r/^(.*)\.[A-Za-z0-9]{1,5}$/, name, capture: :all_but_first) do
      [stem] when stem != "" -> stem
      _ -> name
    end
  end
end
