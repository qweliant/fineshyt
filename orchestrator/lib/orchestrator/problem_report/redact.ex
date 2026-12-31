defmodule Orchestrator.ProblemReport.Redact do
  @moduledoc """
  Takes private details out of log text before anyone shares it.

  People paste these reports into emails and public issues. The logs contain
  photo and folder names, what the AI said about photos, and the home folder,
  which usually holds the person's name. File extensions stay, because "every
  .CR3 fails" is the useful part.

  When a rule can't tell where a name starts, it hides too much rather than too
  little: `Describing Anna and Tom.jpg...` only keeps `Describing` because that
  message is listed in `@before_photo`.
  """

  @photo_ext "\\.(?:jpe?g|png|tiff?|webp|hei[cf]|gif|bmp|xmp|mp4|mov|" <>
               "cr2|cr3|nef|arw|dng|raf|orf|rw2|pef|srw|x3f|3fr|erf|mef|mos|nrw|raw)(?![\\w(])"

  # Our own log messages that put an unquoted photo name in the middle.
  @before_photo ~r/^(?:Converting |Converted |Conversion failed for |Could not read source file |Describing |Described |Python API failed for |Failed to reach AI service for |All attempts exhausted for |Skipping (?:XMP write for )?|XMP write failed for |XMP sidecar (?:read|write) failed for |Embedding photo \d+ \(|file missing for photo \d+ \(|file missing: |operation=\w+ failed: \w+: | → )/u

  # "12:34:56.789 [error] " and "2026-01-01 12:34:56,789 [ERROR] fineshyt.ai_worker: "
  @log_prefix ~r/^(?:[\d:., -]*(?:\w+=\S+ )*\[\w+\] (?:[\w.]+: )?)?/u

  @app_folder "(?:~[\\\\/]+(?:AppData|Library[\\\\/]+(?:Application Support|Caches|Logs)|\\.cache|\\.local|\\.fineshyt)|[A-Za-z]:[\\\\/]+(?:Program Files|Windows))[\\\\/]"
  @any_folder "(?:~[\\\\/]|(?<![A-Za-z0-9])[A-Za-z]:[\\\\/]|(?<![\\w\\\\])\\\\\\\\\\w|(?<![\\w.:/])/(?:Volumes|Users|home|mnt|media|run/media)/)"

  @private_fields "subject|artistic_mood|lighting_critique|content_type|suggested_tags|tags|project|failure_reason|filename|file_path|source_path|dir_path|url"

  @doc """
  Redact `text`. `known` takes `:home`, `:username` and `:secrets` (exact
  strings to hide), and defaults to this computer's.
  """
  def redact(text, known \\ known()) do
    text
    |> String.replace_invalid()
    |> hide_secrets(known[:secrets] || [])
    |> hide_home(known[:home])
    |> String.split("\n")
    |> Enum.map_join("\n", &redact_line/1)
    |> hide_username(known[:username])
  end

  defp known do
    home = System.user_home()

    %{
      home: home,
      username:
        System.get_env("USERNAME") || System.get_env("USER") || (home && Path.basename(home)),
      secrets: [System.get_env("SECRET_KEY_BASE")]
    }
  end

  defp hide_secrets(text, secrets) do
    secrets
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= 8))
    |> Enum.reduce(text, &String.replace(&2, &1, "[secret]"))
  end

  # The real home folder, then anything shaped like one, which covers short
  # names like `C:\Users\ALANSM~1`. Slashes come in several styles.
  defp hide_home(text, home) do
    text
    |> hide_known_home(home)
    |> String.replace(~r/\b[A-Za-z]:[\\\/]+Users[\\\/]+[^\\\/:*?"'<>|\n]+/iu, "~")
    |> String.replace(~r/(?<![\w.:~\/])\/(?:Users|home)\/[^\/\s:"',)]+/u, "~")
  end

  defp hide_known_home(text, home) when is_binary(home) and byte_size(home) > 3 do
    path = home |> String.split(~r/[\\\/]+/) |> Enum.map_join("[\\\\/]+", &Regex.escape/1)
    String.replace(text, Regex.compile!(path <> "(?![\\w-])", "iu"), "~")
  end

  defp hide_known_home(text, _), do: text

  defp hide_username(text, name) when is_binary(name) and byte_size(name) >= 3 do
    String.replace(
      text,
      Regex.compile!("(?<![\\p{L}\\d_])#{Regex.escape(name)}(?![\\p{L}\\d_])", "iu"),
      "[user]"
    )
  end

  defp hide_username(text, _), do: text

  defp redact_line(line) do
    line
    # A crashed process prints everything it was holding.
    |> String.replace(~r/^(\s*(?:Last message|State|Args|Parameters)\b[^:]*:).+/u, "\\1 [hidden]")
    # The AI's whole answer, which a failed description quotes back.
    |> String.replace(~r/\bChatCompletion\(.*/u, "ChatCompletion([hidden])")
    |> String.replace(~r/\binput_value=.*?(?=, input_type=|$)/u, "input_value=[hidden]")
    |> String.replace(
      ~r/(ingest from |Directory not found: |files found in ).+?(?= \(sample: |$)/u,
      "\\1[folder]"
    )
    |> hide_private_fields()
    |> hide_quoted()
    |> hide_photo_names()
    |> hide_folders()
    |> hide_tokens()
  end

  defp hide_private_fields(line) do
    regex =
      ~r/((?<![\w])["']?(?:#{@private_fields})["']?\s*(?:=>|:|=)\s*)("(?:[^"\\]|\\.)*(?:"|$)|'(?:[^'\\]|\\.)*(?:'|$)|\[[^\]]*(?:\]|$))/u

    Regex.replace(regex, line, fn _, field, value -> field <> hide_value(value) end)
  end

  # Elixir and JSON put data in double quotes, so only keys, code locations and
  # web requests survive. Python also uses single quotes around plain words in
  # error messages; those stay unless they contain a space, a name or a path.
  defp hide_quoted(line) do
    line =
      Regex.replace(~r/("((?:[^"\\]|\\.)*)(?:"|$))(?!\w)(\s*(?:=>|:))?/u, line, fn
        all, quoted, inner, suffix ->
          key? = suffix != "" and inner =~ ~r/^\w+$/
          if key? or keep_quoted?(inner), do: all, else: hide_value(quoted) <> suffix
      end)

    Regex.replace(~r/(?<=[\s(\[{=:,]|^)'((?:[^'\\]|\\.)*)'(?=[\s,)\]}:;.]|$)/u, line, fn all,
                                                                                         inner ->
      private? = inner =~ ~r/\s|#{@photo_ext}|#{@any_folder}/iu
      if private? and not keep_quoted?(inner), do: hide_value(all), else: all
    end)
  end

  defp keep_quoted?(text) do
    text in ["", "[hidden]"] or text =~ ~r/^(?:[A-Z]+ \/\S* )?HTTP\/\d/ or
      text =~ ~r/^[A-Z]\w*(?:Error|Exception)$/ or
      (text =~ ~r/^#{@app_folder}/u and not (text =~ ~r/#{@photo_ext}/iu))
  end

  defp hide_value(value) do
    case Regex.run(~r/#{@photo_ext}(?=["'\]]?$)/iu, value) do
      [ext] -> "[photo]" <> ext
      nil -> "[hidden]"
    end
  end

  defp hide_photo_names(line) do
    ext = ~r/(?<!\[photo\])#{@photo_ext}/iu
    [prefix] = Regex.run(@log_prefix, line)
    message = String.replace_prefix(line, prefix, "")

    # Alternates text, extension, text, ..., text
    case Regex.split(ext, message, include_captures: true) do
      [_] ->
        line

      parts ->
        {before, [rest]} = Enum.split(parts, -1)

        names =
          before
          |> Enum.chunk_every(2)
          |> Enum.map_join(fn [text, ext] ->
            intro = List.first(Regex.run(@before_photo, text) || [""])
            intro <> "[photo]" <> ext
          end)

        prefix <> names <> rest
    end
  end

  # Names can contain spaces, so a folder runs until something that clearly
  # ends it. Fineshyt's own folders stay: they say nothing about the person.
  defp hide_folders(line) do
    Regex.replace(~r/(#{@app_folder}[^\s"']*)|#{@any_folder}.*?(?=: |["|]|$)/u, line, fn
      _, kept when kept != "" -> kept
      _, _ -> "[folder]"
    end)
  end

  defp hide_tokens(line) do
    line
    |> String.replace(
      ~r/((?:secret|token|password|api[_-]?key|cookie|authorization)\w*["']?\s*(?:=>|[:=])\s*["']?)(?:Bearer\s+)?[^\s"',]{12,}/iu,
      "\\1[secret]"
    )
    |> String.replace(~r/\bBearer\s+\S+/iu, "Bearer [secret]")
    |> String.replace(~r/\b(?:hf_|sk-|ghp_|github_pat_)[\w-]{8,}/u, "[secret]")
    |> String.replace(~r/(?<![\w+=-])(?=[\w+=-]*\d)(?=[\w+=-]*[A-Za-z])[\w+=-]{40,}/u, "[secret]")
    |> String.replace(~r/[\w.+-]+@[\w-]+(?:\.[\w-]+)+/u, "[email]")
  end
end
