defmodule Orchestrator.Collections.Type do
  @moduledoc """
  What a collection is for.

  A type is a name, the tools its page offers, and where its settings start (see
  `Orchestrator.Facet`), and nothing else. Tools are what we build and maintain; a new type is one more entry in `@types`. Every
  collection stores its tools' data the same way, so changing the type only
  changes what's shown, and changing it back brings everything back.

  Tools:

    * `:frame` — size, paper, frame, mat and copies, drawn to scale, and an
      order sheet with the exported files
    * `:arrange` — put the photos in order
    * `:caption` — a line of text on each photo
    * `:checklist` — tick photos off
    * `:pages` — laid out as facing pages
  """

  alias Orchestrator.Collections.{Export, Print}

  @tools [:frame, :arrange, :caption, :checklist, :pages]

  @enforce_keys [:id, :name, :about]
  defstruct [:id, :name, :about, tools: [], caption: "Caption", done: "Done", facets: %{}]

  @type tool :: :frame | :arrange | :caption | :checklist | :pages
  @type t :: %__MODULE__{
          id: atom(),
          name: String.t(),
          about: String.t(),
          tools: [tool()],
          caption: String.t(),
          done: String.t(),
          facets: %{optional(:print | :export) => map()}
        }

  # `{id, name, about, options}`
  @types [
    {:set, "Just a set", "Photos that go together", []},
    {:print, "Prints", "Choose sizes, paper and frames, and get an order sheet", tools: [:frame]},
    {:wall, "Exhibition", "Framed pieces on a wall, in order, with labels",
     tools: [:frame, :arrange, :caption],
     caption: "Wall label",
     facets: %{print: %{mat: 3}, export: %{numbered: true}}},
    {:edit, "To edit", "Work through them, with a note on each",
     tools: [:checklist, :caption], caption: "What to change", done: "Edited"},
    {:portfolio, "Blog or portfolio", "In order, with captions",
     tools: [:arrange, :caption], facets: %{export: %{files: :jpegs, numbered: true}}},
    {:book, "Book or zine", "Laid out as facing pages",
     tools: [:pages, :arrange, :caption], facets: %{export: %{numbered: true}}},
    {:client, "For someone else", "Keep track of what they've approved",
     tools: [:checklist, :caption],
     caption: "Their comments",
     done: "Approved",
     facets: %{export: %{files: :jpegs}}}
  ]

  # A misspelt tool stops the build instead of quietly doing nothing.
  for {id, _, _, options} <- @types, tool <- options[:tools] || [], tool not in @tools do
    raise CompileError, description: "collection type #{inspect(id)}: no tool #{inspect(tool)}"
  end

  # Nor can a type start from a setting or value that doesn't exist.
  for {id, _, _, options} <- @types, {facet, level} <- options[:facets] || %{} do
    module = Map.fetch!(%{print: Print, export: Export}, facet)
    level = Map.new(level, fn {key, value} -> {to_string(key), value} end)
    changeset = module.changeset(struct!(module), level)

    if not changeset.valid? or map_size(changeset.changes) != map_size(level) do
      raise CompileError, description: "collection type #{inspect(id)}: bad #{facet} settings"
    end
  end

  @ids Enum.map(@types, &elem(&1, 0))

  @spec ids() :: [atom()]
  def ids, do: @ids

  @spec all() :: [t()]
  def all, do: Enum.map(@ids, &get/1)

  @spec get(atom()) :: t()
  for {id, name, about, options} <- @types do
    def get(unquote(id)) do
      struct!(
        %__MODULE__{id: unquote(id), name: unquote(name), about: unquote(about)},
        unquote(Macro.escape(options))
      )
    end
  end

  @spec tool?(t(), tool()) :: boolean()
  def tool?(%__MODULE__{tools: tools}, tool) when tool in @tools, do: tool in tools
end
