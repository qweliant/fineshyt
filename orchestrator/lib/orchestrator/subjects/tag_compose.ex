defmodule Orchestrator.Subjects.TagCompose do
  @moduledoc """
  Builds a description from `suggested_tags`, falling back to `content_type`
  and `artistic_mood` for disambiguation.

  Tags in this data are mixed-case and mixed-granularity — `"Macro Flower
  Photography"`, `"botanics"`, `"Dafeodil"` (sic). We normalise case and
  collapse near-duplicates, but never "correct" spelling: a tag is the model's
  observation, and silently rewriting it would hide bad input.

  The output is a noun phrase, not a tag dump — `"macro close-up of spring
  florals"` rather than `"spring, floral, close-up, macro"` — because it is
  read aloud by a screen reader.
  """

  @behaviour Orchestrator.Subjects

  # Tags that describe the photographic technique rather than the subject.
  # Pulled to the front of the phrase, where they read naturally.
  @qualifier ~w(macro close-up closeup portrait landscape still life abstract
                monochrome black and white bokeh long exposure)

  @max_terms 4
  @max_len 120

  @impl true
  def generate(meta, taken \\ MapSet.new()) do
    tags = meta |> Map.get(:tags) |> normalise_tags()

    case tags do
      [] ->
        # 72 of 6,455 complete rows carry no tags at all. Rather than emit a
        # bare content_type ("other", "abstract") — the exact category-label
        # failure §5 exists to prevent — decline and let the caller skip.
        {:error, :no_tags}

      terms ->
        base = compose(terms, meta)

        if MapSet.member?(taken, String.downcase(base)) do
          {:ok, disambiguate(base, meta, taken), :disambiguated}
        else
          {:ok, base, :fresh}
        end
    end
  end

  @doc """
  Normalise a raw tag list: split comma-joined entries, trim, lowercase, drop
  blanks, drop tags that are substrings of a longer sibling (`"floral"` inside
  `"floral close up"`).

  The model sometimes emits an entire list as one string —
  `["Nature, Tranquility, Flower, B&W, Macro"]` — which happens on 289 of the
  6,455 `complete` rows. Left unsplit, that renders as a literal tag dump.

      iex> Orchestrator.Subjects.TagCompose.normalise_tags(["Floral", "Floral Close Up", " "])
      ["floral close up"]

      iex> Orchestrator.Subjects.TagCompose.normalise_tags(["Nature, Tranquility, B&W"])
      ["nature", "tranquility", "b&w"]

      iex> Orchestrator.Subjects.TagCompose.normalise_tags(nil)
      []
  """
  def normalise_tags(nil), do: []

  def normalise_tags(tags) when is_list(tags) do
    cleaned =
      tags
      |> Enum.filter(&is_binary/1)
      |> Enum.flat_map(&String.split(&1, ~r/\s*[,;]\s*/))
      |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    Enum.reject(cleaned, fn t ->
      Enum.any?(cleaned, &(&1 != t and String.contains?(&1, t)))
    end)
  end

  def normalise_tags(_), do: []

  defp compose(terms, meta) do
    {quals, subjects} = Enum.split_with(terms, &qualifier?/1)

    subjects = Enum.take(subjects, @max_terms)
    quals = Enum.take(quals, 2)

    phrase =
      case {quals, subjects} do
        {[], subs} -> join(subs)
        {qs, []} -> join(qs)
        {qs, subs} -> "#{join(qs)} of #{join(subs)}"
      end

    phrase
    |> fallback_if_empty(meta)
    |> truncate(@max_len)
  end

  defp qualifier?(tag), do: Enum.any?(@qualifier, &String.contains?(tag, &1))

  defp join([]), do: ""
  defp join([a]), do: a
  defp join([a, b]), do: "#{a} and #{b}"
  defp join(list) do
    {init, [last]} = Enum.split(list, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  defp fallback_if_empty("", meta), do: meta |> Map.get(:content_type) |> to_string()
  defp fallback_if_empty(phrase, _), do: phrase

  # Add a real distinguishing detail, never a counter. Mood first (it varies
  # most), then content_type, then capture date. If all three are exhausted the
  # duplicate stands — a truthful repeated description beats "Flower 3".
  defp disambiguate(base, meta, taken) do
    [
      Map.get(meta, :mood),
      Map.get(meta, :content_type),
      meta |> Map.get(:captured_at) |> date_str()
    ]
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reduce_while(base, fn detail, _acc ->
      candidate = truncate("#{base}, #{detail}", @max_len)

      if MapSet.member?(taken, String.downcase(candidate)),
        do: {:cont, base},
        else: {:halt, candidate}
    end)
  end

  defp date_str(%Date{} = d), do: Date.to_iso8601(d)
  defp date_str(%DateTime{} = d), do: d |> DateTime.to_date() |> Date.to_iso8601()
  defp date_str(%NaiveDateTime{} = d), do: d |> NaiveDateTime.to_date() |> Date.to_iso8601()
  defp date_str(_), do: nil

  defp truncate(s, max) when byte_size(s) <= max, do: s
  defp truncate(s, max), do: s |> binary_part(0, max) |> String.trim_trailing() |> Kernel.<>("…")
end
