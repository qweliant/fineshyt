defmodule OrchestratorWeb.CuratorLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  test "import page renders with usable quick-access paths", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/")

    for suggestion <- Orchestrator.FolderPicker.suggestions(), do: assert(html =~ suggestion)
    refute html =~ "~/Desktop"
  end
end
