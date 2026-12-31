defmodule Orchestrator.Subjects.Llm do
  @moduledoc """
  Placeholder for vision-model subject generation.

  The intended shape: send the photo to the already-running vision model (the
  desktop shell spawns `llama-server` on `:11434`; the compose path uses any
  OpenAI-compatible endpoint) and ask for a one-sentence description written
  for a screen reader.

  Deliberately **not implemented**. It is declared so the strategy seam is real
  rather than hypothetical — `--strategy llm` resolves, then fails loudly with
  a message saying what is missing. A silent stub returning `{:ok, ""}` would
  be worse: it would look like it worked and quietly write empty alt text.

  Implementing this means deciding, at minimum:

    * which endpoint the task talks to (the sidecar may not be running under
      `mix`, unlike in the desktop shell)
    * cost/time for a 2,803-row backfill, and whether it needs batching
    * whether output is reviewed before write — an unreviewed model writing
      the public-facing `alt` attribute is the failure mode this whole bridge
      was built to close
  """

  @behaviour Orchestrator.Subjects

  @impl true
  def generate(_meta, _taken) do
    {:error,
     "the llm strategy is not implemented yet — use --strategy tags. " <>
       "See Orchestrator.Subjects.Llm for what implementing it requires."}
  end
end
