defmodule Orchestrator.Collections.OrderSheet do
  @moduledoc "A spreadsheet (CSV) of what to print, for the print shop or yourself."

  alias Orchestrator.Collections.Print

  @header ~w(File Copies Size Fit Paper Frame Mat)

  @doc """
  `prints` are `{original's path, %Print{}}` in order, and `files` is what each
  original was exported as. Photos that weren't exported are left out.
  """
  def build(prints, files) do
    rows =
      for {source, print} <- prints, file = files[source] do
        [
          file,
          print.copies,
          Print.size_name(print.size),
          Print.label(:fit, print.fit),
          Print.label(:paper, print.paper),
          Print.label(:frame, print.frame),
          Print.mat_name(print.mat)
        ]
      end

    # The mark at the start is what makes Excel read "×" correctly.
    "\uFEFF" <>
      Enum.map_join(
        [@header | rows],
        "",
        &(Enum.map_join(&1, ",", fn v -> cell(v) end) <> "\r\n")
      )
  end

  defp cell(value) do
    text = to_string(value)
    # A file name can't be allowed to act as a spreadsheet formula.
    text = if text =~ ~r/^[=+\-@]/, do: "'" <> text, else: text
    if text =~ ~r/[",\r\n]/, do: ~s("#{String.replace(text, ~s("), ~s(""))}"), else: text
  end
end
