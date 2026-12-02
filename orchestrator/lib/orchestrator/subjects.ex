defmodule Orchestrator.Subjects do
  @moduledoc """
  Subject (alt-text) generation strategies.

  `subject` is written by the vision worker on ingest, but its output is
  uneven — across 6,455 `complete` rows, 2,803 (43%) are two words or fewer
  and 174 are empty. `"Portrait"` appears 467 times, `"Flower"` 332. Those
  are category labels, not descriptions, and they become the `alt` attribute
  on a public page (see the blog's `docs/fineshyt-bridge.md` §5).

  A strategy turns a photo's existing metadata into a readable description.

  ## Uniqueness

  Strategies do **not** guarantee uniqueness and the column carries no unique
  constraint — two genuinely similar photos may warrant the same description,
  and forcing uniqueness would mean counter suffixes (`"Flower 3"`), which
  read as noise to a screen reader. The stable identity key is the sha256
  digest used by the export manifest, not this field.

  De-duplication is instead a *quality* concern handled by the caller
  (`Mix.Tasks.Fineshyt.BackfillSubjects`), which carries an in-memory seen-set
  across a run and asks the strategy to disambiguate with a real distinguishing
  detail when two photos would otherwise land on the same description.
  """

  @type photo_meta :: %{
          optional(:tags) => [String.t()] | nil,
          optional(:mood) => String.t() | nil,
          optional(:content_type) => String.t() | nil,
          optional(:captured_at) => DateTime.t() | NaiveDateTime.t() | Date.t() | nil
        }

  @doc """
  Produce a description for `meta`.

  `taken` is the set of descriptions already claimed in this run. A strategy
  should return something not in `taken` when it reasonably can, but returning
  a duplicate is not an error — the caller decides what to do.

  The third element of the success tuple reports whether the strategy had to
  disambiguate — the caller cannot infer this, because the value it receives
  has already been made distinct.
  """
  @callback generate(meta :: photo_meta(), taken :: MapSet.t()) ::
              {:ok, String.t(), :fresh | :disambiguated} | {:error, term()}

  @strategies %{
    "tags" => Orchestrator.Subjects.TagCompose,
    "llm" => Orchestrator.Subjects.Llm
  }

  @doc "Resolve a strategy name to its module."
  @spec fetch(String.t()) :: {:ok, module()} | {:error, String.t()}
  def fetch(name) do
    case Map.fetch(@strategies, name) do
      {:ok, mod} -> {:ok, mod}
      :error -> {:error, "unknown strategy #{inspect(name)}; known: #{known() |> Enum.join(", ")}"}
    end
  end

  @spec known() :: [String.t()]
  def known, do: @strategies |> Map.keys() |> Enum.sort()
end
