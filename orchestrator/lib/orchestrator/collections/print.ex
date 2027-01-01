defmodule Orchestrator.Collections.Print do
  @moduledoc "The facet for how to print and frame a photo."

  @behaviour Orchestrator.Facet

  use Ecto.Schema
  import Ecto.Changeset

  alias Orchestrator.Photos.Original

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

  # Pixels per inch it takes, best first. This is the usual rule at photo labs:
  # 300 is the standard for prints held in the hand, and labs' minimums are
  # mostly 100 to 200. It follows from what a 20/20 eye can tell apart, one
  # arcminute, or 3438 / distance in inches: 300 is for 11 inches away, 200 for
  # 17 and 150 for 23.
  @qualities [best: 300, good: 200, fair: 150, low: 0]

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

  @doc "How many of the original's pixels end up in an inch of paper."
  def ppi(%__MODULE__{} = print, %Original{width: width, height: height}) do
    {short, long} = @sizes[print.size]
    {a, b} = {min(width, height) / short, max(width, height) / long}
    # Filling the paper crops the side that has more to give.
    round(if print.fit == :fill, do: min(a, b), else: max(a, b))
  end

  @doc """
  `:best`, `:good`, `:fair` or `:low`, or `:unknown` without the original.

  The pixels decide, up to what the file's compression allows.
  """
  def quality(_print, nil), do: :unknown

  def quality(print, %Original{} = original) do
    ppi = ppi(print, original)
    {by_pixels, _} = Enum.find(@qualities, fn {_, least} -> ppi >= least end)
    Enum.max_by([by_pixels, limit(original)], &rank/1)
  end

  @doc """
  The best a file can print, however small. RAW, TIFF and PNG lose nothing. For
  a JPEG it's how far it was compressed, by the usual guide, the JPEG FAQ: up to
  20 times smaller shows no loss, and 30 to 50 small to moderate flaws.
  """
  def limit(%Original{} = original) do
    case {Original.lossless?(original), Original.compression(original)} do
      {true, _} -> :best
      {_, nil} -> :good
      {_, times} when times <= 20 -> :best
      {_, times} when times <= 50 -> :good
      _ -> :fair
    end
  end

  defp rank(quality), do: Enum.find_index(@qualities, &(elem(&1, 0) == quality))

  @doc "The largest size the original prints well at, or `nil` if none."
  def largest(print, original) do
    @sizes
    |> Enum.filter(fn {size, _} -> quality(%{print | size: size}, original) in [:best, :good] end)
    |> Enum.max_by(fn {_, {short, long}} -> short * long end, fn -> {nil, nil} end)
    |> elem(0)
  end

  def area(%__MODULE__{size: size}) do
    {short, long} = @sizes[size]
    short * long
  end

  defp flip(pairs), do: for({id, label} <- pairs, do: {label, id})
end
