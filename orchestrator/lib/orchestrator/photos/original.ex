defmodule Orchestrator.Photos.Original do
  @moduledoc """
  What a photo's original file holds: its size in pixels, format, bit depth and
  color profile. This is what limits how it can be printed, as the library's own
  copy is small.

  Collected on import. `read/1` gets it for photos imported before that.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Orchestrator.AiWorker

  @type t :: %__MODULE__{}

  @primary_key false
  embedded_schema do
    # As the photo is seen, after any rotation.
    field :width, :integer
    field :height, :integer
    # "raw", or Pillow's name for it, like "tiff" or "jpeg".
    field :format, :string
    field :bits, :integer
    field :profile, :string
    field :bytes, :integer
  end

  def changeset(original, attrs) do
    original
    |> cast(attrs, [:width, :height, :format, :bits, :profile, :bytes])
    |> validate_required([:width, :height, :format])
    |> validate_number(:width, greater_than: 0)
    |> validate_number(:height, greater_than: 0)
  end

  @doc """
  From the AI worker's answer. `nil` if it isn't usable, so it never stops an
  import. Anything wrong with the parts that only help is left out.
  """
  def new(%{} = attrs) do
    changeset = changeset(%__MODULE__{}, attrs)
    needed = Keyword.take(changeset.errors, [:width, :height, :format])
    if needed == [], do: apply_changes(changeset)
  end

  def new(_), do: nil

  @doc "What the file at `path` holds, or `nil` if it can't be read now."
  def read(path) do
    case Req.post(AiWorker.url("/api/v1/exif"),
           json: %{file_path: path},
           receive_timeout: 30_000,
           retry: false
         ) do
      {:ok, %{status: 200, body: %{"original" => original}}} -> new(original)
      _ -> nil
    end
  end

  @doc "Whether the format keeps everything. A JPEG threw some away to be small."
  def lossless?(%__MODULE__{format: format}), do: format not in ["jpeg", "webp", "gif"]

  @doc """
  How many times smaller the file is than its pixels, at 3 bytes each. `nil` for
  formats that lose nothing by it, or if the file's size isn't known.
  """
  def compression(%__MODULE__{bytes: bytes} = original) when is_integer(bytes) and bytes > 0 do
    if not lossless?(original), do: 3 * original.width * original.height / bytes
  end

  def compression(_), do: nil

  @doc ~S|For people: "6000 × 4000 TIFF, 16-bit, Adobe RGB (1998)".|
  def describe(%__MODULE__{} = original) do
    [
      "#{original.width} × #{original.height} #{format_name(original)}",
      original.bits && "#{original.bits}-bit",
      original.profile
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  def format_name(%__MODULE__{format: "webp"}), do: "WebP"
  def format_name(%__MODULE__{format: format}), do: String.upcase(format)
end
