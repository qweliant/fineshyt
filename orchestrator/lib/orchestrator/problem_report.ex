defmodule Orchestrator.ProblemReport do
  @moduledoc """
  The text behind "Report a problem", and opening the place to send it.

  Nothing here sends anything. The person reads the report, copies it, and
  pastes it into their own email or a GitHub issue.

  The desktop shell passes what only it knows: `FINESHYT_VERSION`,
  `FINESHYT_LOG_DIR` and `VISION_DEVICE_FILE`. It makes its own report
  when startup fails, because this app isn't running then.
  """

  alias Orchestrator.ErrorLog
  alias Orchestrator.ProblemReport.Redact

  @logs ~w(orchestrator ai_worker llama-server orchestrator-crash ai_worker-crash llama-server-crash)
  @tail_bytes 64 * 1024
  @tail_lines 80
  @max_line 400

  @email "dmtorcode@tutanota.com"
  # The report goes on the clipboard, never in these: links have length limits
  # and end up in browser histories.
  @links %{
    "email" =>
      "mailto:#{@email}?subject=Fineshyt%20problem%20report&body=Paste%20the%20report%20here%3A%0D%0A%0D%0A",
    "github" => "https://github.com/qweliant/fineshyt/issues/new?template=problem.md"
  }

  def email, do: @email

  @doc "The whole report, already redacted."
  def build(log_dir \\ System.get_env("FINESHYT_LOG_DIR")) do
    """
    Fineshyt problem report

    Version: #{System.get_env("FINESHYT_VERSION") || "#{Application.spec(:orchestrator, :vsn)} (development)"}
    System: #{system()}
    Photo descriptions run on: #{device()}
    Made: #{now()} UTC

    --- Recent import problems ---
    #{import_problems()}
    #{logs(log_dir)}\
    """
  end

  @doc """
  Open the person's email program or the GitHub page: `"email"` or `"github"`.

  The server does this, not a link in the page, because the desktop window
  ignores `mailto:` links on a Mac and would load GitHub in place of the app.
  It runs on the same computer, like `Orchestrator.FolderPicker`.
  """
  def open(target) do
    {program, args} = open_command(:os.type(), Map.fetch!(@links, target))

    with exe when is_binary(exe) <- System.find_executable(program),
         {_, 0} <- System.cmd(exe, args, stderr_to_stdout: true) do
      :ok
    else
      _ -> :error
    end
  end

  @doc false
  def open_command({:unix, :darwin}, url), do: {"open", [url]}

  def open_command({:win32, _}, url) do
    # Encoded, so nothing along the way interprets the `&` and `%`.
    script = "$ErrorActionPreference = 'Stop'; Start-Process '#{url}'"
    encoded = script |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> Base.encode64()
    {"powershell.exe", ["-NoProfile", "-EncodedCommand", encoded]}
  end

  def open_command(_, url), do: {"xdg-open", [url]}

  defp system do
    name =
      case :os.type() do
        {:win32, _} -> "Windows"
        {:unix, :darwin} -> "macOS, Darwin"
        {:unix, name} -> to_string(name)
      end

    version =
      case :os.version() do
        version when is_tuple(version) -> version |> Tuple.to_list() |> Enum.join(".")
        version -> to_string(version)
      end

    arch =
      System.get_env("PROCESSOR_ARCHITECTURE") ||
        :system_architecture |> :erlang.system_info() |> to_string() |> String.split("-") |> hd()

    "#{name} #{version} (#{arch})"
  end

  @doc """
  What the vision model runs on, or `nil`. Only Windows has a choice to report.

  A file, because the shell moves the model to the CPU if the GPU lets it down.
  """
  def vision_device do
    with [name | _] when name != "" <- device_file(), do: name, else: (_ -> nil)
  end

  # The name, then what the shell found when it looked for graphics cards.
  defp device_file do
    with path when is_binary(path) <- System.get_env("VISION_DEVICE_FILE"),
         {:ok, text} <- File.read(path) do
      text |> String.split(["\r\n", "\n"], trim: false) |> Enum.map(&String.trim/1)
    else
      _ -> []
    end
  end

  defp graphics_cards do
    case device_file() |> Enum.drop(1) |> Enum.reject(&(&1 in ["", "Available devices:"])) do
      [] -> "none found"
      found -> Enum.join(found, "; ")
    end
  end

  defp device do
    case {vision_device(), :os.type()} do
      {name, _} when is_binary(name) -> "#{name}\nGraphics cards: #{graphics_cards()}"
      {nil, {:unix, :darwin}} -> "Mac graphics (Metal)"
      _ -> "unknown"
    end
  end

  defp now, do: DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M")

  defp import_problems do
    case ErrorLog.list(10) do
      [] -> "None."
      entries -> Enum.map_join(entries, "\n", &import_problem/1)
    end
  rescue
    # A broken database is a good reason to report a problem.
    e -> "Couldn't read them: #{e |> Exception.message() |> one_line()}"
  end

  defp import_problem(entry) do
    ext = Path.extname(entry.file || "")
    kind = if ext =~ ~r/^\.\w{2,5}$/, do: " #{ext}", else: ""
    try = if entry.attempt, do: " (try #{entry.attempt} of #{entry.max_attempts})", else: ""
    at = Calendar.strftime(entry.inserted_at, "%Y-%m-%d %H:%M")
    "#{at} #{entry.worker}#{kind}#{try}: #{one_line(entry.reason)}"
  end

  defp one_line(text) do
    text |> Redact.redact() |> String.replace(~r/\s+/, " ") |> String.slice(0, 500)
  end

  defp logs(nil), do: "\n(No log files: they're in the terminal during development.)\n"

  defp logs(dir) do
    for name <- @logs, {:ok, tail, written} <- [log_tail(Path.join(dir, name <> ".log"))] do
      # The time shows when a log is left over from an earlier session.
      "\n--- #{name}.log, last written #{written} UTC ---\n#{tail}\n"
    end
  end

  defp log_tail(path) do
    with {:ok, %{size: size, mtime: mtime}} when size > 0 <- File.stat(path),
         start = max(size - @tail_bytes, 0),
         {:ok, {:ok, bytes}} <- File.open(path, [:read], &:file.pread(&1, start, @tail_bytes)) do
      {:ok, bytes |> whole_lines(start) |> tail(),
       mtime |> NaiveDateTime.from_erl!() |> to_string()}
    end
  end

  # Starting mid-line could start mid-name, which redaction wouldn't recognize.
  defp whole_lines(bytes, 0), do: bytes
  defp whole_lines(bytes, _), do: bytes |> String.split(["\n", "\r"], parts: 2) |> Enum.at(1, "")

  # Redact before shortening, for the same reason.
  defp tail(bytes) do
    bytes
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&last_redraw/1)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take(-@tail_lines)
    |> Enum.join("\n")
    |> Redact.redact()
    |> String.split("\n")
    |> Enum.map_join("\n", &String.slice(&1, 0, @max_line))
  end

  # Progress bars redraw one line using `\r`; only the last state matters.
  defp last_redraw(line) do
    line |> String.split("\r") |> Enum.reject(&(String.trim(&1) == "")) |> List.last() || ""
  end
end
