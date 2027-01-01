defmodule OrchestratorWeb.EdgeCasesTest do
  @moduledoc """
  What goes wrong between pages: two windows open on the same thing, photos that
  vanish halfway, and promises a button makes that the click must keep.
  """
  use OrchestratorWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Orchestrator.{Collections, Originals, Photos, Repo}
  alias Orchestrator.Collections.Print
  alias Orchestrator.Photos.Original

  defp photo(name, attrs \\ %{}) do
    base = %{file_path: "/x/#{name}.jpg", url: "/uploads/#{name}.jpg"}
    {:ok, photo} = Photos.create_photo(Map.merge(base, attrs))
    photo
  end

  defp collection(name, photos, type \\ :set) do
    {:ok, collection} = Collections.create(%{name: name, type: type})
    Collections.add(collection, Enum.map(photos, & &1.id))
    collection
  end

  defp narrow(view, choices), do: view |> form("#narrow", choices) |> render_change()
  defp shown(view), do: Regex.scan(~r/id="photo-(\d+)"/, render(view), capture: :all_but_first)
  defp order(view), do: view |> shown() |> List.flatten() |> Enum.map(&String.to_integer/1)
  defp select(view, photo), do: render_click(view, "toggle_select", %{"id" => "#{photo.id}"})

  describe "gallery" do
    test "new photos show even when filters would hide them", %{conn: conn} do
      photo("old", %{content_type: "street", user_rating: 5})
      {:ok, view, _} = live(conn, "/gallery")
      narrow(view, kind: "street", stars: "5")
      new = photo("new", %{content_type: "portrait"})
      send(view.pid, {:photo_ready, new.id})
      view |> element("button", "Show 1 new photo") |> render_click()
      assert has_element?(view, "#photo-#{new.id}")
    end

    test "scores arriving don't move photos under the pointer", %{conn: conn} do
      a = photo("a", %{preference_score: 90})
      b = photo("b", %{preference_score: 50})
      {:ok, view, _} = live(conn, "/gallery")
      assert order(view) == [a.id, b.id]
      Photos.override_curation(a.id, %{preference_score: 10})
      send(view.pid, {:preference_scores_updated, 2})
      assert order(view) == [a.id, b.id]
      assert has_element?(view, "#photo-#{a.id}", "10")
    end

    test "x on a rejected photo leaves the count alone", %{conn: conn} do
      a = photo("a", %{curation_status: "rejected"})
      {:ok, view, _} = live(conn, "/gallery")
      render_click(view, "go", %{"to" => "rejected"})
      html = render_click(view, "photo_keydown", %{"id" => "#{a.id}", "key" => "x"})
      assert html =~ "All 1 photo"
      assert has_element?(view, "#photo-#{a.id}")
    end

    test "emptying the last page goes back one", %{conn: conn} do
      photos = for n <- 1..61, do: photo("p#{n}", %{preference_score: 100 - n})
      {:ok, view, _} = live(conn, "/gallery")
      render_click(view, "page", %{"n" => "2"})
      assert length(order(view)) == 1
      select(view, List.last(photos))
      html = render_click(view, "bulk_reject")
      assert length(order(view)) == 60
      refute html =~ "No photos yet"
    end

    test "photos that tie are each on one page", %{conn: conn} do
      ids = for n <- 1..130, do: photo("p#{n}", %{preference_score: 50}).id
      {:ok, view, _} = live(conn, "/gallery")

      for sort <- ~w(preference_desc preference_asc newest rating_desc vibe_desc) do
        narrow(view, sort: sort)

        seen =
          for n <- 1..3 do
            render_click(view, "page", %{"n" => "#{n}"})
            order(view)
          end

        assert Enum.sort(List.flatten(seen)) == ids, sort
      end
    end

    test "trying all again means all, not one page", %{conn: conn} do
      for n <- 1..61, do: photo("p#{n}", %{curation_status: "failed"})
      {:ok, view, _} = live(conn, "/gallery")
      assert render_click(view, "go", %{"to" => "failed"}) =~ "Try all 61 again"
      view |> element("button", "Try all 61 again") |> render_click()
      assert Photos.count_photos(filter: :failed) == 0
    end

    test "odd searches and names find what they say", %{conn: conn} do
      for {name, project} <- [
            {"a", "-"},
            {"b", "50% off_"},
            {"c", "new"},
            {"d", "Été \"1\" & <2>"}
          ],
          do: photo(name, %{project: project})

      photo("e")
      {:ok, view, _} = live(conn, "/gallery")

      for project <- ["-", "50% off_", "new", "Été \"1\" & <2>"] do
        narrow(view, project: "=" <> project)
        assert length(order(view)) == 1, project
        assert has_element?(view, "#narrow option[selected]", project)
      end

      narrow(view, project: "-")
      assert length(order(view)) == 1
      narrow(view, project: "")

      for q <- ["%", "_", "'", "\"", "*", "(", "a OR b", "\\", "🌷"] do
        view |> form("#search", q: q) |> render_change()
        assert length(order(view)) < 5, "#{q} matched everything"
      end
    end

    test "a link to a project that's gone says so and can be left", %{conn: conn} do
      photo("a", %{project: "Here"})
      {:ok, view, html} = live(conn, "/gallery?project=Gone&collection=999")
      assert html =~ "No photos match all of that."
      assert has_element?(view, "#narrow option[selected]", "Gone")
      view |> element("#narrowed button", "Gone") |> render_click()
      assert length(order(view)) == 1
    end

    @tag :tmp_dir
    test "exports keep the order on the page", %{conn: conn, tmp_dir: dir} do
      # Enough that a set of ids no longer comes out sorted.
      photos =
        for n <- 1..40 do
          path = Path.join(dir, "p#{n}.jpg")
          File.write!(path, "#{n}")
          photo("p#{n}", %{file_path: path, project: "P", preference_score: n})
        end

      wanted = photos |> Enum.reverse() |> Enum.map(&Path.basename(&1.file_path))
      on_exit(fn -> Originals.stop() && Originals.dismiss() end)
      Originals.subscribe()
      {:ok, view, _} = live(conn, "/gallery?project=P")

      export = fn view, out ->
        view |> element("button[phx-click=open_export]") |> render_click()
        choices = %{"files" => "jpegs", "numbered" => "true"}
        view |> form("#export-form", %{"export" => choices}) |> render_change()
        render_async(view, 2_000)
        out = Path.join(dir, out) |> tap(&File.mkdir_p!/1)
        view |> form("#export-form", %{"folder" => out}) |> render_submit()
        assert_receive {:originals, %{state: :done, folder: folder}}, 5_000
        for name <- Enum.sort(File.ls!(folder)), do: String.replace(name, ~r/^\d+ /, "")
      end

      assert export.(view, "project") == wanted
      render_click(view, "select_all")
      assert export.(view, "selection") == wanted
      render_click(view, "clear_selection")
      narrow(view, sort: "preference_asc")
      assert export.(view, "ascending") == Enum.reverse(wanted)
    end
  end

  describe "Add to…" do
    test "a rejected photo's project isn't lost by saving", %{conn: conn} do
      a = photo("a", %{project: "Only here", curation_status: "rejected"})
      {:ok, view, _} = live(conn, "/gallery")
      render_click(view, "go", %{"to" => "rejected"})
      render_click(view, "collect", %{"id" => "#{a.id}"})
      assert has_element?(view, "#collect-project option[selected]", "Only here")
      view |> form("#collect-form") |> render_submit()
      assert Photos.get_photo!(a.id).project == "Only here"
    end

    test "New project without a name asks for one", %{conn: conn} do
      a = photo("a")
      {:ok, view, _} = live(conn, "/gallery")
      render_click(view, "collect", %{"id" => "#{a.id}"})
      view |> form("#collect-form", project: "new") |> render_change()
      assert view |> form("#collect-form", new_project: "  ") |> render_submit() =~ "Name the new"
      assert has_element?(view, "#collect")
    end

    test "the collection or photo is deleted while it's open", %{conn: conn} do
      [a, b] = [photo("a"), photo("b")]
      [gone, kept] = [collection("Gone", []), collection("Kept", [])]
      {:ok, view, _} = live(conn, "/gallery")
      for p <- [a, b], do: select(view, p)
      view |> element("button[phx-click=collect]:not([phx-value-id])") |> render_click()

      for c <- [gone, kept],
          do: view |> element("#collect button[phx-value-id='#{c.id}']") |> render_click()

      Collections.delete(gone)
      assert view |> form("#collect-form") |> render_submit() =~ "“Gone” was deleted"
      assert Collections.items(kept) == []

      view |> element("#collect button[phx-value-id='#{gone.id}']") |> render_click()
      Repo.delete!(a)
      view |> form("#collect-form") |> render_submit()
      assert render(view) =~ "Added to “Kept”."
      assert [%{photo: %{id: id}}] = Collections.items(kept)
      assert id == b.id
    end

    test "choosing photos for a collection that's deleted meanwhile", %{conn: conn} do
      a = photo("a")
      gone = collection("Gone", [])
      {:ok, view, _} = live(conn, "/gallery?add_to=#{gone.id}")
      select(view, a)
      Collections.delete(gone)
      assert render_click(view, "add_selected") =~ "doesn&#39;t exist any more"
    end

    test "a name of 100 letters is fine, 101 isn't, and neither is one that only differs in case",
         %{conn: conn} do
      a = photo("a")
      collection("prints", [])
      {:ok, view, _} = live(conn, "/gallery")
      render_click(view, "collect", %{"id" => "#{a.id}"})
      save = &(view |> form("#collect-form", name: &1) |> render_submit())
      assert save.(String.duplicate("é", 101)) =~ "too long"
      assert save.(" PRINTS ") =~ "already have"
      assert length(Collections.list()) == 1
      save.(String.duplicate("é", 100))
      assert length(Collections.list()) == 2
    end
  end

  describe "prints" do
    test "changes to something another window deleted", %{conn: conn} do
      [a, b] = [photo("a"), photo("b")]
      hall = collection("Hall", [a, b], :print)
      {:ok, view, _} = live(conn, "/collections/#{hall.id}")
      [item, _] = Collections.items(hall)
      render_click(view, "pick", %{"id" => "#{item.id}"})
      Collections.remove(hall, [a.id])
      view |> form("#print-form", print: %{size: "5x7"}) |> render_change()
      refute has_element?(view, "#photo-#{a.id}")
      assert has_element?(view, "#photo-#{b.id}")
      # What was meant for one photo mustn't land on all of them.
      assert Collections.print(Collections.get(hall.id)).size == :"8x12"
      assert has_element?(view, "#print-panel", "All 1 photos") == false

      Collections.delete(hall)
      view |> form("#print-form", print: %{size: "5x7"}) |> render_change()
      assert_redirect(view, "/collections")
    end

    test "nonsense settings are ignored", %{conn: conn} do
      hall = collection("Hall", [photo("a")], :print)
      {:ok, view, _} = live(conn, "/collections/#{hall.id}")

      for attrs <- [
            %{"copies" => "0"},
            %{"copies" => "-1"},
            %{"copies" => "lots"},
            %{"size" => "9x9"},
            %{"mat" => "99"}
          ],
          do: render_click(view, "print", %{"print" => attrs})

      assert Map.from_struct(Collections.print(Collections.get(hall.id)))
             |> Map.take([:copies, :size, :mat]) ==
               %{copies: 1, size: :"8x12", mat: 2}
    end

    test "the wall and order survive every photo being rejected", %{conn: conn} do
      a = photo("a")
      hall = collection("Hall", [a], :print)
      Photos.reject_photo(a.id)
      {:ok, _view, html} = live(conn, "/collections/#{hall.id}")
      refute html =~ "All 0 photos"
    end

    test "quality at the edges" do
      print = %{struct!(Print, Print.root()) | size: :"8x10"}

      at =
        &Print.quality(print, struct!(%Original{width: 3000, height: 2400, format: "tiff"}, &1))

      # Exactly 300, one line short, and turned on its side.
      assert at.(%{}) == :best
      assert at.(%{height: 2395, width: 2994}) == :good
      assert at.(%{width: 2400, height: 3000}) == :best
      # A long panorama has the pixels across but not down.
      assert at.(%{width: 20_000, height: 1000}) == :low
      assert Print.ppi(%{print | fit: :whole}, %Original{width: 20_000, height: 1000}) == 2000

      # Compression right at the limits, and sizes that can't be true.
      jpeg = %{format: "jpeg"}
      assert at.(Map.put(jpeg, :bytes, 1_080_000)) == :best
      assert at.(Map.put(jpeg, :bytes, 1_079_999)) == :good
      assert at.(Map.put(jpeg, :bytes, 432_000)) == :good
      assert at.(Map.put(jpeg, :bytes, 431_999)) == :fair
      assert at.(Map.put(jpeg, :bytes, 0)) == :good
      # Too few pixels is worse than too compressed, whichever is found first.
      assert at.(%{format: "jpeg", bytes: 10, width: 300, height: 240}) == :low
    end

    test "fitting a whole photo never looks sharper than it prints" do
      # Square paper doesn't exist here, so a square photo always has room left.
      print = %{struct!(Print, Print.root()) | size: :"8x10", fit: :whole}
      assert Print.ppi(print, %Original{width: 2400, height: 2400}) == 300
      assert Print.ppi(%{print | fit: :fill}, %Original{width: 2400, height: 2400}) == 240
    end
  end

  describe "a photo deleted in another window" do
    test "does nothing in the gallery, and goes away", %{conn: conn} do
      # Rejected, or gone for good once Rejected is emptied.
      for remove <- [&Photos.reject_photo(&1.id), &Repo.delete!/1],
          {event, params} <- [
            {"rate", %{"rating" => "5"}},
            {"rate", %{"rating" => "0"}},
            {"photo_keydown", %{"key" => "x"}},
            {"toggle_match", %{}},
            {"add_tag", %{"tag" => "red"}},
            {"delete_tag", %{"tag" => "red"}},
            {"delete_photo", %{}},
            {"retry_photo", %{}},
            {"collect", %{}}
          ] do
        [a, b] = [photo("a#{event}"), photo("b#{event}")]
        {:ok, view, _} = live(conn, "/gallery")
        remove.(a)
        render_click(view, event, Map.merge(params, %{"id" => "#{a.id}", "_id" => "#{a.id}"}))
        send(view.pid, {:photo_scored, b.id})
        refute has_element?(view, "#photo-#{a.id}"), event
        assert has_element?(view, "#photo-#{b.id}"), event
      end
    end

    test "can be left in the full view", %{conn: conn} do
      [a, b] = [photo("a", %{preference_score: 9}), photo("b", %{preference_score: 1})]
      {:ok, view, _} = live(conn, "/gallery")
      render_click(view, "open_photo", %{"id" => "#{a.id}"})
      Repo.delete!(a)
      render_keydown(view, "viewer_key", %{"key" => "5"})
      render_keydown(view, "viewer_key", %{"key" => "ArrowRight"})
      render_keydown(view, "viewer_key", %{"key" => "Escape"})
      refute has_element?(view, "#photo-viewer")
      assert has_element?(view, "#photo-#{b.id}")
    end

    test "doesn't stop a review", %{conn: conn} do
      photos = for n <- 1..3, do: photo("r#{n}", %{curation_status: "complete"})
      {:ok, view, _} = live(conn, "/review")
      for p <- photos, do: Repo.delete!(p)

      for key <- ~w(5 x p ArrowRight ArrowLeft 0),
          do: render_keydown(view, "key", %{"key" => key})

      assert render(view) =~ "fineshyt"

      # Nor does undoing what was done to one before it was deleted.
      for n <- 4..5, do: photo("r#{n}", %{curation_status: "complete"})
      {:ok, view, _} = live(conn, "/review")
      render_keydown(view, "key", %{"key" => "4"})
      [rated] = Photos.list_photos(stars: "rated")
      render_keydown(view, "key", %{"key" => "ArrowRight"})
      Repo.delete!(rated)
      assert render_keydown(view, "key", %{"key" => "z"}) =~ "can&#39;t be brought back"

      # Nor does saving the window that was open on it.
      prints = collection("Prints", [])
      {:ok, view, _} = live(conn, "/review")
      render_click(view, "collect")
      view |> element("#collect-dialog button[phx-value-id='#{prints.id}']") |> render_click()
      for p <- Photos.list_photos(), do: Repo.delete!(p)
      view |> form("#collect-form") |> render_submit()
      refute has_element?(view, "#collect-dialog")
    end
  end

  test "every print control, on something that's gone", %{conn: conn} do
    for type <- [:print, :wall, :book, :client] do
      [a, b] = [photo("a#{type}"), photo("b#{type}")]
      set = collection("#{type}", [a, b], type)
      {:ok, view, _} = live(conn, "/collections/#{set.id}")
      [item, _] = Collections.items(set)
      id = "#{item.id}"
      render_click(view, "pick", %{"id" => id})
      Collections.remove(set, [a.id])
      render_click(view, "print_like_rest")
      render_click(view, "toggle_done", %{"id" => id})
      render_click(view, "caption", %{"item" => id, "caption" => "x"})
      render_click(view, "move", %{"id" => id, "step" => "1"})
      render_click(view, "remove", %{"id" => "#{a.id}"})
      assert has_element?(view, "#photo-#{b.id}"), "#{type}"
      Collections.delete(set)
      render_click(view, "edit")
      assert render_click(view, "save", %{"name" => "New name"}) =~ "deleted"
      render_click(view, "delete")
      assert_redirect(view, "/collections")
    end
  end

  describe "originals" do
    test "odd answers from the AI part never stop an import" do
      good = %{"width" => 10, "height" => 10, "format" => "tiff"}
      assert %{bytes: nil} = Original.new(good)
      assert %{width: 10} = Original.new(Map.put(good, "something_new", 1))

      for bad <- [
            nil,
            [],
            "x",
            %{},
            %{good | "width" => 0},
            %{good | "width" => -5},
            %{good | "height" => nil},
            %{good | "width" => 1.5},
            %{good | "format" => ""}
          ],
          do: assert(Original.new(bad) == nil, inspect(bad))

      # Nonsense in the parts that only help mustn't cost the rest.
      assert %{width: 10, bytes: nil, bits: nil} =
               Original.new(Map.merge(good, %{"bytes" => "big", "bits" => %{}}))
    end

    test "what the script writes is what the app reads" do
      a = photo("a")

      json =
        ~s({"width":6000,"height":4000,"format":"jpeg","bits":8,"profile":null,"bytes":9000000})

      Repo.query!("update photos set original = ? where id = ?", [json, a.id])

      assert %Original{width: 6000, bytes: 9_000_000, profile: nil} =
               Photos.get_photo!(a.id).original

      assert [%{photo: %{original: %Original{}}}] = Collections.items(collection("C", [a]))
    end
  end
end
