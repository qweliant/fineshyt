defmodule Orchestrator.ProblemReportTest do
  use Orchestrator.DataCase, async: false

  alias Orchestrator.{ErrorLog, ProblemReport}
  alias Orchestrator.ProblemReport.Redact

  @alan %{home: ~S"C:\Users\Alan Smith", username: "Alan Smith", secrets: ["s3cr3t+/base64=="]}

  defp redact(text), do: Redact.redact(text, @alan)

  describe "redacting" do
    test "the home folder, however it's written" do
      app = "AppData/Local/pyapp/x.py"
      assert redact("at C:/Users/Alan Smith/#{app}") == "at ~/#{app}"
      assert redact(~S"at C:\Users\Alan Smith\AppData\x.log") == ~S"at ~\AppData\x.log"
      assert redact(~S"at c:\\Users\\Alan Smith\\AppData\\x.log") == ~S"at ~\\AppData\\x.log"
      assert redact(~S"at C:\Users\ALANSM~1\AppData\x.log") == ~S"at ~\AppData\x.log"
      assert redact("at /Users/sam/Library/Logs/x.log") == "at ~/Library/Logs/x.log"
      assert redact("hello alan smith, Alan Smithson") == "hello [user], Alan Smithson"
    end

    test "secrets, tokens and email addresses" do
      assert redact("key s3cr3t+/base64== end") == "key [secret] end"
      assert redact("SECRET_KEY_BASE=abcdefghijklmnop") == "SECRET_KEY_BASE=[secret]"
      assert redact("Authorization: Bearer abcdefghijklmnop") == "Authorization: [secret]"
      assert redact("HF hf_abcdefghijklmnop") == "HF [secret]"
      assert redact("from alan@example.com") == "from [email]"
    end

    test "photo and folder names in our own messages, keeping the file type" do
      for {line, expected} <- [
            {~S"Starting local ingest from D:\Photos\Anna Wedding (2023) (sample: 50)...",
             "Starting local ingest from [folder] (sample: 50)..."},
            {"Local ingest failed: Directory not found: /srv/pics/Anna b",
             "Local ingest failed: Directory not found: [folder]"},
            {"Converting Anna and Tom.CR3...", "Converting [photo].CR3..."},
            {"Converted Anna and Tom.CR3 → Anna and Tom_12.jpg",
             "Converted [photo].CR3 → [photo].jpg"},
            {"Could not read source file Anna's boat.NEF: :enoent",
             "Could not read source file [photo].NEF: :enoent"},
            {~S"XMP sidecar write failed for D:\Photos\Anna's Wedding\a.CR2: :enoent",
             "XMP sidecar write failed for [photo].CR2: :enoent"},
            {"EmbeddingWorker: file missing for photo 12 (/Volumes/Anna b/x_1.jpg)",
             "EmbeddingWorker: file missing for photo 12 ([photo].jpg)"},
            {"Python API failed for Anna b.jpg with status 500: APIConnectionError: Connection error.",
             "Python API failed for [photo].jpg with status 500: APIConnectionError: Connection error."},
            # A message nobody listed loses its start rather than leaking.
            {"Some new message about Anna.jpg broke", "[photo].jpg broke"}
          ] do
        assert redact("15:49:16.910 [info] " <> line) == "15:49:16.910 [info] " <> expected
      end
    end

    # Captured from the real error handler with a made-up answer from the AI.
    test "a failed description in the Python log" do
      text =
        redact(~S"""
        2026-12-31 15:49:28,644 [ERROR] fineshyt.ai_worker: operation=curate failed: InstructorRetryException: <failed_attempts>
            1 validation error for PhotoMetadata
        content_type
          Field required [type=missing, input_value={'subject': "Anna's kids ...tistic_mood': ['Kevin']}, input_type=dict]
        suggested_tags
          Input should be a valid array [type=list_type, input_value='lake', input_type=str]
        <completion>
            ChatCompletion(id='x', choices=[Choice(message=ChatCompletionMessage(content='{\n  "subject": "Anna\'s kids at the lake", "artistic_mood": ["Kevin"]}', refusal=None))], created=1)
        </last_exception> | context={'filename': 'Anna and Tom (1).jpg'} | upstream=None
          File "C:\Users\Alan Smith\AppData\Local\pyapp\PIL\Image.py", line 3711, in open
        PIL.UnidentifiedImageError: cannot identify image file 'C:\\Users\\Alan Smith\\Pictures\\Anna\\Tom.CR2'
        """)

      for private <- ~w(Anna Tom Kevin kids lake Alan Pictures), do: refute(text =~ private)
      assert text =~ "operation=curate failed: InstructorRetryException"
      assert text =~ "Field required [type=missing"
      assert text =~ "context={'filename': [photo].jpg}"
      assert text =~ ~S(File "~\AppData\Local\pyapp\PIL\Image.py", line 3711, in open)
      assert text =~ "cannot identify image file [photo].CR2"
    end

    # Captured from a real crash.
    test "what a crashed process was holding" do
      text =
        redact(~S"""
        15:49:16.910 [error] GenServer #PID<0.109.0> terminating
        ** (KeyError) key :nope not found in:

            %{
              subject: "Anna at the lake",
              tags: [
                "kids",
              ],
              file_path: "D:\\Photos\\Anna Wedding\\IMG 1.CR2",
              project: "Kevin"
            }

            :erlang.map_get(:nope, %{subject: "Anna at the lake", tags: ["lake", "kids"], project: "Kevin"})
            (stdlib 8.0.2) gen_server.erl:2434: :gen_server.try_handle_info/3
        ** (File.Error) could not read file "/Volumes/SD Card/Anna b/x y.NEF": no such file or directory
        Last message (from #PID<0.101.0>): {:x, "beach"}
        State: %{subject: "Anna at the lake"}
        """)

      for private <- ~w(Anna Kevin kids lake Photos beach Volumes), do: refute(text =~ private)
      assert text =~ "(KeyError) key :nope not found in:"
      assert text =~ "gen_server.erl:2434"
      assert text =~ "could not read file [photo].NEF: no such file or directory"
    end

    test "leaves ordinary lines alone" do
      for line <- [
            ~S(INFO:     127.0.0.1:52344 - "POST /api/v1/curate HTTP/1.1" 500 Internal Server Error),
            "15:49:16.910 request_id=GI1aXx [info] GET /gallery",
            "ggml_vulkan: 0 = NVIDIA GeForce RTX 4060 (NVIDIA) | uma: 0 | fp16: 1",
            ~S(Embed API failed for photo 12: %{"error_type" => "UnidentifiedImageError"}),
            "print_info: EOS token = 151645 '<|im_end|>'",
            "srv  log_server_r: request: POST /v1/chat/completions 127.0.0.1 200",
            "** (DBConnection.ConnectionError) connection not available"
          ],
          do: assert(redact(line) == line)
    end
  end

  @tag :tmp_dir
  test "the report has recent import problems and the end of each log", %{tmp_dir: dir} do
    ErrorLog.record(%{
      worker: "ConversionWorker",
      file: "Anna and Tom.CR3",
      reason: "API 500: cannot identify image file 'Anna and Tom.CR3'",
      attempt: 3,
      max: 3
    })

    # Long enough that reading starts partway through a line.
    old = String.duplicate("15:00:00.000 [info] Described Anna and Tom.jpg\n", 3000)
    progress = String.duplicate("  1%\r", 5000) <> "  99%\r\n"
    long = ~s(oops "#{String.duplicate("Anna ", 200)}" end\n)
    File.write!(Path.join(dir, "orchestrator.log"), old <> progress <> long <> "the end\xFF\n")
    File.write!(Path.join(dir, "llama-server.log"), "")

    file = Path.join(dir, "hardware.json")

    File.write!(
      file,
      Jason.encode!(%{
        device: "CPU",
        choosable: true,
        cards: [%{name: "RTX 3050", free: 3301, total: 3962, integrated: false, layers: 5}],
        all_layers: 29,
        error: nil,
        gave_up_on_card: true
      })
    )

    System.put_env("FINESHYT_HARDWARE_FILE", file)
    on_exit(fn -> System.delete_env("FINESHYT_HARDWARE_FILE") end)

    report = ProblemReport.build(dir)

    assert report =~
             "run on: CPU\nGraphics cards: RTX 3050 (3301 of 3962 MiB free); crashed on the card\n"

    refute report =~ "Anna"
    assert report =~ "Version: #{Application.spec(:orchestrator, :vsn)}"
    assert report =~ "ConversionWorker .CR3 (try 3 of 3): API 500: cannot identify"
    assert report =~ "--- orchestrator.log"
    assert report =~ "\n  99%\noops [hidden] end\nthe end"
    refute report =~ "  1%"
    refute report =~ "llama-server.log"
    assert length(String.split(report, "\n")) < 110
  end

  test "opening email and GitHub uses each system's own opener" do
    url = "mailto:a@b.c?subject=x%20y&body=z"
    assert {"open", [^url]} = ProblemReport.open_command({:unix, :darwin}, url)
    assert {"xdg-open", [^url]} = ProblemReport.open_command({:unix, :linux}, url)
    assert {"powershell.exe", args} = ProblemReport.open_command({:win32, :nt}, url)

    script =
      args |> List.last() |> Base.decode64!() |> :unicode.characters_to_binary({:utf16, :little})

    assert script =~ "Start-Process '#{url}'"
  end
end
