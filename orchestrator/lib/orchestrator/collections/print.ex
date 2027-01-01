defmodule Orchestrator.Collections.Print do
  @moduledoc "The facet for how to print and frame a photo."

  @behaviour Orchestrator.Facet

  use Ecto.Schema
  import Ecto.Changeset

  # Short side and long side, in inches.
  @sizes [
    "4x6": {4, 6},
    "5x7": {5, 7},
    "8x10": {8, 10},
    "8x12": {8, 12},
    "11x14": {11, 14},
    "12x18": {12, 18},
    "16x20": {16, 20},
    "16x24": {16, 24},
    "20x30": {20, 30},
    "24x36": {24, 36},
    a4: {8.27, 11.69},
    a3: {11.69, 16.54}
  ]
  @papers [matte: "Matte", lustre: "Lustre", glossy: "Glossy", fine_art: "Fine art"]
  @frames [none: "No frame", black: "Black", white: "White", oak: "Oak", walnut: "Walnut"]
  @fits [fill: "Fill the paper", whole: "Whole photo"]
  @mats [0, 1, 2, 3, 4]
  @frame_width 0.75

  @type t :: %__MODULE__{}

  @primary_key false
  embedded_schema do
    field :size, Ecto.Enum, values: Keyword.keys(@sizes)
    field :fit, Ecto.Enum, values: Keyword.keys(@fits)
    field :paper, Ecto.Enum, values: Keyword.keys(@papers)
    field :frame, Ecto.Enum, values: Keyword.keys(@frames)
    field :mat, :integer
    field :copies, :integer
  end

  @impl Orchestrator.Facet
  def root, do: %{size: :"8x12", fit: :fill, paper: :matte, frame: :black, mat: 2, copies: 1}

  @impl Orchestrator.Facet
  def changeset(print, attrs) do
    print
    |> cast(attrs, [:size, :fit, :paper, :frame, :mat, :copies])
    |> validate_inclusion(:mat, @mats)
    |> validate_number(:copies, greater_than: 0, less_than: 1000)
  end

  @doc "`{label, value}` choices for a form field."
  def options(:size), do: for({id, _} <- @sizes, do: {size_name(id), id})
  def options(:paper), do: flip(@papers)
  def options(:frame), do: flip(@frames)
  def options(:fit), do: flip(@fits)
  def options(:mat), do: for(mat <- @mats, do: {mat_name(mat), mat})

  def size_name(:a4), do: "A4"
  def size_name(:a3), do: "A3"
  def size_name(id), do: id |> to_string() |> String.replace("x", " × ") |> Kernel.<>(" in")

  def mat_name(0), do: "No mat"
  def mat_name(mat), do: "#{mat} in mat"

  def label(:paper, id), do: @papers[id]
  def label(:frame, id), do: @frames[id]
  def label(:fit, id), do: @fits[id]

  @doc """
  Measurements in inches, turned to suit the photo: the paper's `:width` and
  `:height`, what's `:around` it on each side, and the `:frame` part of that.
  """
  def measure(%__MODULE__{} = print, landscape?) do
    {short, long} = @sizes[print.size]
    {width, height} = if landscape?, do: {long, short}, else: {short, long}
    frame = if print.frame == :none, do: 0, else: @frame_width
    around = frame + print.mat

    %{
      width: width,
      height: height,
      frame: frame,
      around: around,
      outer_width: width + 2 * around,
      outer_height: height + 2 * around
    }
  end

  defp flip(pairs), do: for({id, label} <- pairs, do: {label, id})
end
