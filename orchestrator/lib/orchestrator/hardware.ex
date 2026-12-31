defmodule Orchestrator.Hardware do
  @moduledoc """
  What the AI runs on, and the person's choices about it.

  The desktop shell starts the AI services, so the two talk through files: it
  writes what it found and uses to `FINESHYT_HARDWARE_FILE`, and restarts the
  services when `FINESHYT_SETTINGS_FILE` changes. Without the shell (`make dev`,
  Docker) neither is set and there's nothing to choose.
  """

  @efforts ~w(light balanced full)
  @default %{"run_on" => "auto", "effort" => "balanced"}

  @doc """
  What the shell reported, or `nil` without it:

    * `"device"` — what describes photos, or `nil` on a Mac, where it's always Metal
    * `"choosable"` — whether this computer has a choice
    * `"cards"` — graphics cards with `"name"`, `"free"` and `"total"` MiB,
      `"integrated"`, and `"layers"`: how much of the model fits, `nil` if too little
    * `"all_layers"` — `"layers"` when everything fits
    * `"error"` — why looking for cards failed
    * `"gave_up_on_card"` — whether the model crashed on the card and moved
  """
  def info, do: read("FINESHYT_HARDWARE_FILE")

  @doc "The name of what describes photos, or `nil`."
  def device, do: info()["device"]

  def settings do
    saved = read("FINESHYT_SETTINGS_FILE") || %{}
    Map.merge(@default, Map.take(saved, Map.keys(@default)))
  end

  @doc "Save the choices. The shell notices within a second or two."
  def save(%{"run_on" => run_on, "effort" => effort}) when effort in @efforts do
    names = for card <- info()["cards"] || [], do: card["name"]
    path = System.get_env("FINESHYT_SETTINGS_FILE")

    if path && run_on in ["auto", "cpu" | names] do
      # Renamed into place, so the shell never reads half a file.
      temporary = path <> ".new"

      # The time makes saving the same choices again count as a change, which
      # is how to give a card that crashed another try.
      saved = %{run_on: run_on, effort: effort, saved_at: System.os_time(:millisecond)}

      with :ok <- File.write(temporary, Jason.encode!(saved)),
           do: File.rename(temporary, path)
    else
      {:error, :invalid}
    end
  end

  def save(_), do: {:error, :invalid}

  defp read(variable) do
    with path when is_binary(path) <- System.get_env(variable),
         {:ok, text} <- File.read(path),
         {:ok, %{} = map} <- Jason.decode(text) do
      map
    else
      _ -> nil
    end
  end
end
