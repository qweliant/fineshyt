defmodule Orchestrator.Export.Manifest do
  @moduledoc """
  Structs for the `fineshyt.export/v1` manifest.

  These exist as structs rather than plain maps for one reason: `@derive
  {Jason.Encoder, only: [...]}` emits keys in the order given, so the written
  `manifest.json` matches the field order in the bridge spec's §3 example
  literally. A plain map would serialise in Erlang term order, which is
  alphabetical and makes a hand-diff against the spec tedious.

  See `docs/fineshyt-bridge.md` in the blog repo — that file is the contract;
  this module is one half of the implementation.
  """

  defmodule Source do
    @moduledoc "Manifest `source` object — who produced this batch."
    @derive {Jason.Encoder, only: [:app, :preference_model_version]}
    defstruct app: "fineshyt", preference_model_version: nil
  end

  defmodule Derivative do
    @moduledoc """
    Manifest `derivative` object — what the exporter actually produced.

    The importer trusts these and does not re-encode, so they must describe
    the real encoder settings rather than an aspiration. Note the spec's §3
    object has no field for the *thumb* quality; it lives in
    `Orchestrator.Export` as a module attribute and is deliberately not
    emitted, because adding keys the schema does not define is a change to
    the contract.
    """
    @derive {Jason.Encoder, only: [:format, :max_edge, :quality, :thumb_max_edge]}
    defstruct format: "webp", max_edge: nil, quality: nil, thumb_max_edge: nil
  end

  defmodule Entry do
    @moduledoc """
    One element of `photos[]`.

    Named `Entry` rather than `Photo` so it never reads as
    `Orchestrator.Photos.Photo`, which is the Ecto row this is projected
    from — a different thing with overlapping field names.
    """
    @derive {Jason.Encoder,
             only: [
               :id,
               :file,
               :thumb,
               :width,
               :height,
               :bytes,
               :alt,
               :taken_at,
               :rating,
               :preference_score,
               :chefs_pick,
               :tags,
               :mood,
               :content_type
             ]}
    defstruct [
      :id,
      :file,
      :thumb,
      :width,
      :height,
      :bytes,
      :alt,
      :taken_at,
      :rating,
      :preference_score,
      :mood,
      :content_type,
      chefs_pick: false,
      tags: []
    ]
  end

  @schema "fineshyt.export/v1"

  # `source` and `derivative` default to nil rather than to their structs:
  # a nested module cannot be used as a struct literal in the same
  # compilation context that defines it. Both are always populated by
  # `Orchestrator.Export.run/2`.
  @derive {Jason.Encoder,
           only: [:schema, :collection, :exported_at, :source, :derivative, :photos]}
  defstruct schema: @schema,
            collection: nil,
            exported_at: nil,
            source: nil,
            derivative: nil,
            photos: []

  @doc "The schema string this exporter writes. Importers reject anything else."
  def schema_version, do: @schema
end
