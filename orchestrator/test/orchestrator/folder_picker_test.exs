defmodule Orchestrator.FolderPickerTest do
  use ExUnit.Case, async: true

  alias Orchestrator.FolderPicker

  test "each OS gets its own dialog" do
    assert {"osascript", _} = FolderPicker.command({:unix, :darwin}, "Pick one")
    assert {"zenity", _} = FolderPicker.command({:unix, :linux}, "Pick one")
    assert {"powershell.exe", args} = FolderPicker.command({:win32, :nt}, "Pick one")

    script =
      args |> List.last() |> Base.decode64!() |> :unicode.characters_to_binary({:utf16, :little})

    assert script =~ "FolderBrowserDialog"
    assert script =~ "Description = 'Pick one'"
  end

  test "a missing dialog program is reported, not raised" do
    if System.find_executable("powershell.exe") == nil do
      refute FolderPicker.available?({:win32, :nt})
      assert FolderPicker.pick("Pick one", {:win32, :nt}) == :unavailable
    end
  end

  test "parse/1 trims the dialog's trailing slash and newline" do
    assert FolderPicker.parse("/Users/a/My Photos/\n") == {:ok, "/Users/a/My Photos"}
    assert FolderPicker.parse("/\n") == {:ok, "/"}
    assert FolderPicker.parse("\n") == :cancelled
  end

  test "suggestions are absolute and exist" do
    for path <- FolderPicker.suggestions() do
      assert Path.type(path) == :absolute
      assert File.dir?(path)
    end
  end
end
