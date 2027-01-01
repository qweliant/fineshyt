defmodule Orchestrator.Collections.Sheet do
  @moduledoc """
  A spreadsheet (CSV) of what a collection knows about its exported photos: an
  order for the print shop, captions, or what's been approved. Each of the
  type's tools adds its own columns.
  """

  alias Orchestrator.Collections
  alias Orchestrator.Collections.{Collection, Item, Print, Type}
  alias Orchestrator.Photos.Original

  @doc """
  `{file name, function}` for `Orchestrator.Originals.start/4`, or `nil` if the
  collection only has photos. The function gets what each photo's id was
  exported as, and leaves out the ones that weren't.
  """
  def new(%Collection{} = collection, items) do
    type = Type.get(collection.type)

    case Enum.flat_map(type.tools, &columns(&1, type, collection)) do
      [] ->
        nil

      columns ->
        kind = if Type.tool?(type, :frame), do: "order", else: "details"
        {"#{kind}.csv", &build(columns, items, &1)}
    end
  end

  # `{heading, function from an item to its value}`
  defp columns(:frame, _type, collection) do
    print = &Collections.print(collection, &1)

    [
      {"Copies", &print.(&1).copies},
      {"Size", &Print.size_name(print.(&1).size)},
      {"Fit", &Print.label(:fit, print.(&1).fit)},
      {"Paper", &Print.label(:paper, print.(&1).paper)},
      {"Frame", &Print.label(:frame, print.(&1).frame)},
      {"Mat", &Print.mat_name(print.(&1).mat)},
      {"Original", &(&1.photo.original && Original.describe(&1.photo.original))},
      {"Pixels per inch", &(&1.photo.original && Print.ppi(print.(&1), &1.photo.original))}
    ]
  end

  defp columns(:caption, type, _), do: [{type.caption, & &1.caption}]
  defp columns(:checklist, type, _), do: [{type.done, &if(&1.done, do: "Yes", else: "")}]
  defp columns(_, _, _), do: []

  defp build(columns, items, files) do
    header = ["File" | Enum.map(columns, &elem(&1, 0))]

    rows =
      for %Item{photo: photo} = item <- items, file = files[photo.id] do
        [file | Enum.map(columns, fn {_, value} -> value.(item) end)]
      end

    # The mark at the start is what makes Excel read "×" correctly.
    "\uFEFF" <> Enum.map_join([header | rows], &row/1)
  end

  defp row(values), do: Enum.map_join(values, ",", &cell/1) <> "\r\n"

  defp cell(value) do
    text = to_string(value)
    # Text can't be allowed to act as a spreadsheet formula.
    text = if text =~ ~r/^[=+\-@\t\r]/, do: "'" <> text, else: text
    if text =~ ~r/[",\r\n]/, do: ~s("#{String.replace(text, ~s("), ~s(""))}"), else: text
  end
end
