defmodule Orchestrator.FolderPicker do
  @moduledoc """
  Native "choose a folder" dialog, plus the quick-access paths shown next to it.

  Works because the server runs on the user's own desktop: AppleScript on
  macOS, PowerShell's `FolderBrowserDialog` on Windows, `zenity` on Linux.
  """

  # The TopMost owner form keeps the dialog from opening behind the app window.
  @powershell ~S"""
  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
  Add-Type -AssemblyName System.Windows.Forms
  $owner = New-Object System.Windows.Forms.Form -Property @{TopMost = $true}
  $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
  $dialog.Description = 'PROMPT'
  if ($dialog.ShowDialog($owner) -ne 'OK') { exit 1 }
  [Console]::Out.Write($dialog.SelectedPath)
  """

  @doc """
  Open the dialog and block until it closes.

  Returns `{:ok, path}`, `:cancelled`, or `:unavailable` when this machine
  has no dialog program. `prompt` is ours, never the person's: it isn't escaped.
  """
  def pick(prompt, os \\ :os.type()) do
    {program, args} = command(os, prompt)

    case System.find_executable(program) do
      nil ->
        :unavailable

      exe ->
        case System.cmd(exe, args) do
          {output, 0} -> parse(output)
          _ -> :cancelled
        end
    end
  end

  @doc "Whether `pick/0` can open a dialog on this machine."
  def available?(os \\ :os.type()) do
    {program, _} = command(os, "")
    System.find_executable(program) != nil
  end

  @doc "The `{program, args}` that opens the dialog on `os`."
  def command({:unix, :darwin}, prompt),
    do: {"osascript", ["-e", ~s[POSIX path of (choose folder with prompt "#{prompt}")]]}

  def command({:win32, _}, prompt),
    do: {"powershell.exe", ["-NoProfile", "-STA", "-EncodedCommand", encoded_powershell(prompt)]}

  def command(_, prompt),
    do: {"zenity", ["--file-selection", "--directory", "--title=#{prompt}"]}

  @doc "Turn dialog output into a path, keeping filesystem roots intact."
  def parse(output) do
    case String.trim(output) do
      "" -> :cancelled
      path -> {:ok, Path.expand(path)}
    end
  end

  @doc "Existing folders worth offering as one-click choices."
  def suggestions do
    home = Enum.map(~w(Desktop Downloads Pictures), &Path.join(System.user_home() || "/", &1))
    Enum.filter(["/Volumes" | home], &File.dir?/1)
  end

  # Base64 UTF-16LE sidesteps Windows' argument quoting rules entirely.
  defp encoded_powershell(prompt) do
    @powershell
    |> String.replace("PROMPT", prompt)
    |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
    |> Base.encode64()
  end
end
