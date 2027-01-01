defmodule Orchestrator.Facet do
  @moduledoc """
  Settings that fall through from general to specific.

  A facet is a group of related settings, like how to print a photo. Each place
  that can have an opinion holds its own copy, where `nil` means "whatever the
  level above says". `cascade/2` puts them together, so changing a collection's
  paper also changes a photo that only has its own size.

  The levels are the facet's `root/0`, the collection's type, the collection,
  and the photo. The idea is from PubPub's facets, which cascade from a
  community to a collection to a publication, and in turn from CodeMirror's.

  A facet is an embedded schema, so `Ecto.Enum` and changesets check its values.
  """

  @type t :: struct()

  @doc "A value for every setting."
  @callback root() :: map()
  @callback changeset(t(), map()) :: Ecto.Changeset.t()

  @doc "The settings in force, given each level's from general to specific."
  @spec cascade(module(), [map() | t() | nil]) :: t()
  def cascade(facet, levels) do
    Enum.reduce(levels, struct!(facet, facet.root()), fn level, result ->
      struct!(result, own(level))
    end)
  end

  @doc "Change one level's settings. An empty value falls through again."
  @spec change(module(), t() | nil, map()) :: {:ok, t()} | {:error, Ecto.Changeset.t()}
  def change(facet, level, attrs) do
    (level || struct!(facet)) |> facet.changeset(attrs) |> Ecto.Changeset.apply_action(:update)
  end

  @doc """
  The part of a submitted form that differs from what's in force. Forms send
  every field, and a level should only decide the ones that were changed.
  """
  @spec changed(t(), map()) :: map()
  def changed(in_force, attrs) do
    current = for {key, value} <- Map.from_struct(in_force), into: %{}, do: {"#{key}", "#{value}"}
    Map.reject(attrs, fn {key, value} -> current["#{key}"] == "#{value}" end)
  end

  @doc "Only the settings this level decides, as a map."
  @spec own(map() | t() | nil) :: map()
  def own(nil), do: %{}
  def own(%_{} = level), do: level |> Map.from_struct() |> own()
  def own(level), do: Map.reject(level, fn {_, value} -> is_nil(value) end)
end
