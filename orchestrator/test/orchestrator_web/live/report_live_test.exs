defmodule OrchestratorWeb.ReportLiveTest do
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  test "every page links to the report", %{conn: conn} do
    for path <- ~w(/ /gallery /projects /review /logs) do
      {:ok, view, _} = live(conn, path)
      assert has_element?(view, ~s(a[href="/report"]), "Report a problem"), path
    end
  end

  test "shows the whole report and where to send it", %{conn: conn} do
    {:ok, view, _} = live(conn, "/report")
    assert view |> element("#report-text") |> render() =~ "Fineshyt problem report"
    assert render(view) =~ "dmtorcode@tutanota.com"
    for target <- ~w(email copy github), do: assert(has_element?(view, "[data-send=#{target}]"))
  end
end
