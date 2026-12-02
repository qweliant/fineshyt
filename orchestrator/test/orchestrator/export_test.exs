defmodule Orchestrator.ExportTest do
  @moduledoc """
  Covers the parts of the export that are pure or filesystem-only. The
  database path is exercised by `mix fineshyt.export` against a real
  collection; what is worth pinning down in a test is the arithmetic and
  string handling that the manifest's correctness rests on.
  """

  # Not async: the repo is SQLite, whose sandbox does not do concurrent
  # ownership well, and these tests also shell out to cwebp.
  use Orchestrator.DataCase, async: false

  alias Orchestrator.Export
  alias Orchestrator.Export.Image
  alias Orchestrator.Export.Manifest
  alias Orchestrator.Export.Slug

  doctest Orchestrator.Export.Slug

  describe "slugify/1" do
    test "lowercases and collapses non-alphanumeric runs" do
      assert Slug.slugify("_DSC3453.jpeg") == "dsc3453"
      assert Slug.slugify("DSC_2086.jpg") == "dsc-2086"
      assert Slug.slugify("Sunset  at (Big Sur).JPG") == "sunset-at-big-sur"
      assert Slug.slugify("000470000012.jpg") == "000470000012"
    end

    test "falls back rather than producing an empty filename" do
      assert Slug.slugify("___.jpg") == "photo"
    end

    test "strips only the trailing extension, not interior dots" do
      assert Slug.slugify("shot 3.5mm.jpg") == "shot-3-5mm"
      assert Slug.slugify("2024-06-01.sunset.jpeg") == "2024-06-01-sunset"
    end
  end

  describe "allocate/2" do
    test "numbers collisions from -2 upward" do
      {a, taken} = Slug.allocate("dsc3453", MapSet.new())
      {b, taken} = Slug.allocate("dsc3453", taken)
      {c, _taken} = Slug.allocate("dsc3453", taken)

      assert [a, b, c] == ["dsc3453", "dsc3453-2", "dsc3453-3"]
    end
  end

  describe "fit/2 (§4 never upscale)" do
    test "leaves a source smaller than max_edge alone" do
      assert Image.fit({1440, 960}, 2400) == {1440, 960}
    end

    test "scales the longest edge down, preserving aspect" do
      # 4492 * 2400 / 6774 = 1591.28…, so the short edge rounds down.
      # These are the real dimensions of the 51 MB original that §4 cites.
      assert Image.fit({6774, 4492}, 2400) == {2400, 1591}
      assert Image.fit({4492, 6774}, 2400) == {1591, 2400}
      assert Image.fit({1440, 960}, 600) == {600, 400}
    end

    test "never rounds an edge to zero" do
      assert {w, h} = Image.fit({10_000, 3}, 600)
      assert w == 600
      assert h >= 1
    end
  end

  describe "manifest encoding" do
    test "emits §3 keys in spec order with the right schema string" do
      manifest = %Manifest{
        collection: "flowers",
        exported_at: "2026-07-28T19:04:00Z",
        source: %Manifest.Source{preference_model_version: 7},
        derivative: %Manifest.Derivative{max_edge: 2400, quality: 80, thumb_max_edge: 600},
        photos: [
          %Manifest.Entry{
            id: "sha256:abc",
            file: "flowers/dsc3453.webp",
            thumb: "flowers/dsc3453.thumb.webp",
            width: 2400,
            height: 1600,
            bytes: 284_119,
            alt: "backlit hibiscus stamen",
            taken_at: "2024-06-01",
            rating: 5,
            preference_score: 88,
            chefs_pick: true,
            tags: ["macro"],
            mood: "quiet",
            content_type: "macro"
          }
        ]
      }

      json = Jason.encode!(manifest)

      assert String.starts_with?(
               json,
               ~s({"schema":"fineshyt.export/v1","collection":"flowers","exported_at":)
             )

      assert json =~ ~s("source":{"app":"fineshyt","preference_model_version":7})

      assert json =~
               ~s("derivative":{"format":"webp","max_edge":2400,"quality":80,"thumb_max_edge":600})

      assert json =~ ~s("photos":[{"id":"sha256:abc","file":"flowers/dsc3453.webp")

      # Round-trips to exactly the §3 field set — no extras, no omissions.
      %{"photos" => [photo]} = Jason.decode!(json)

      assert Enum.sort(Map.keys(photo)) ==
               Enum.sort(~w(
                 id file thumb width height bytes alt taken_at rating
                 preference_score chefs_pick tags mood content_type
               ))
    end

    test "optional fields serialise as null rather than vanishing" do
      json = Jason.encode!(%Manifest.Entry{id: "sha256:abc", alt: "a cat"})
      decoded = Jason.decode!(json)

      assert decoded["taken_at"] == nil
      assert decoded["rating"] == nil
      assert decoded["chefs_pick"] == false
      assert decoded["tags"] == []
    end
  end

  describe "run/2 against the database" do
    setup do
      out =
        Path.join(System.tmp_dir!(), "fineshyt-export-test-#{System.unique_integer([:positive])}")

      on_exit(fn -> File.rm_rf!(out) end)
      {:ok, out: out}
    end

    test "writes derivatives and a manifest for complete rows", %{out: out} do
      src = fixture_jpeg()

      insert_photo(%{
        file_path: src,
        project: "Test Coll",
        subject: "a test gradient",
        content_type: "abstract",
        artistic_mood: "flat",
        suggested_tags: ["fixture"],
        user_rating: 5,
        manual_match: true,
        preference_score: 90,
        preference_model_version: 7,
        captured_at: ~N[2024-06-01 12:00:00]
      })

      assert {:ok, report} = Export.run("test-coll", out: out)
      assert report.failures == []
      assert report.exported == 1

      manifest = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
      assert manifest["schema"] == "fineshyt.export/v1"
      assert manifest["collection"] == "test-coll"
      assert manifest["source"]["preference_model_version"] == 7

      [photo] = manifest["photos"]
      assert photo["alt"] == "a test gradient"
      assert photo["taken_at"] == "2024-06-01"
      assert photo["chefs_pick"] == true
      assert photo["id"] == "sha256:" <> expected_digest(src)

      # Dimensions describe the derivative and are read back off disk.
      assert photo["width"] == 800
      assert photo["height"] == 600
      assert photo["bytes"] > 0

      assert File.stat!(Path.join(out, photo["file"])).size == photo["bytes"]
      assert {:ok, {800, 600}} = Image.dimensions(Path.join(out, photo["file"]))
      assert {:ok, {600, 450}} = Image.dimensions(Path.join(out, photo["thumb"]))
    end

    test "fails the photo, not the batch, when subject is blank", %{out: out} do
      src = fixture_jpeg()
      insert_photo(%{file_path: src, project: "Test Coll", subject: "keeper"})
      insert_photo(%{file_path: src, project: "Test Coll", subject: "   "})

      assert {:ok, report} = Export.run("test-coll", out: out)
      assert report.exported == 1
      assert [{_photo, :missing_alt}] = report.failures

      manifest = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
      assert [%{"alt" => "keeper"}] = manifest["photos"]
    end

    test "never exports pending, failed or rejected rows", %{out: out} do
      src = fixture_jpeg()
      insert_photo(%{file_path: src, project: "Test Coll", subject: "kept"})

      for status <- ~w(pending failed rejected) do
        insert_photo(%{
          file_path: src,
          project: "Test Coll",
          subject: "excluded #{status}",
          curation_status: status
        })
      end

      assert {:ok, report} = Export.run("test-coll", out: out)
      manifest = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

      assert report.exported == 1
      assert [%{"alt" => "kept"}] = manifest["photos"]
    end

    test "--min-rating drops lower-rated and unrated rows", %{out: out} do
      src = fixture_jpeg()
      insert_photo(%{file_path: src, project: "Test Coll", subject: "five", user_rating: 5})
      insert_photo(%{file_path: src, project: "Test Coll", subject: "three", user_rating: 3})
      insert_photo(%{file_path: src, project: "Test Coll", subject: "unrated"})

      assert {:ok, report} = Export.run("test-coll", out: out, min_rating: 4)
      assert report.exported == 1

      manifest = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()
      assert [%{"alt" => "five"}] = manifest["photos"]
    end

    test "re-running yields identical ids (§7 idempotency)", %{out: out} do
      src = fixture_jpeg()
      insert_photo(%{file_path: src, project: "Test Coll", subject: "stable"})

      assert {:ok, _} = Export.run("test-coll", out: out)
      first = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

      assert {:ok, _} = Export.run("test-coll", out: out)
      second = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

      assert Enum.map(first["photos"], & &1["id"]) == Enum.map(second["photos"], & &1["id"])
      assert Enum.map(first["photos"], & &1["file"]) == Enum.map(second["photos"], & &1["file"])
    end

    test "colliding basenames get a -2 suffix", %{out: out} do
      a = fixture_jpeg("DSC_1.jpg")
      b = fixture_jpeg("dsc-1.jpg")

      insert_photo(%{file_path: a, project: "Test Coll", subject: "first"})
      insert_photo(%{file_path: b, project: "Test Coll", subject: "second"})

      assert {:ok, _} = Export.run("test-coll", out: out)
      manifest = out |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

      assert Enum.map(manifest["photos"], & &1["file"]) == [
               "test-coll/dsc-1.webp",
               "test-coll/dsc-1-2.webp"
             ]
    end

    test "a missing source file fails only that photo", %{out: out} do
      insert_photo(%{file_path: fixture_jpeg(), project: "Test Coll", subject: "present"})
      insert_photo(%{file_path: "/nonexistent/nope.jpg", project: "Test Coll", subject: "gone"})

      assert {:ok, report} = Export.run("test-coll", out: out)
      assert report.exported == 1
      assert [{_photo, {:source_missing, "/nonexistent/nope.jpg"}}] = report.failures
    end

    test "an unknown collection is an error, not an empty manifest", %{out: out} do
      insert_photo(%{file_path: fixture_jpeg(), project: "Test Coll", subject: "x"})

      assert {:error, {:no_such_collection, "nope", _known}} = Export.run("nope", out: out)
    end
  end

  # --- helpers --------------------------------------------------------------

  defp insert_photo(attrs) do
    %Orchestrator.Photos.Photo{}
    |> Orchestrator.Photos.Photo.changeset(Map.put_new(attrs, :curation_status, "complete"))
    |> Orchestrator.Repo.insert!()
  end

  defp expected_digest(path) do
    path |> File.read!() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
  end

  # A checked-in 800x600 synthetic gradient, copied to a fresh temp name per
  # call so tests can exercise filename collisions without the *contents*
  # differing — which is also what makes the two colliding rows share a
  # sha256 and prove that `id` keys on content, not on path.
  defp fixture_jpeg(name \\ "fixture.jpg") do
    dir =
      Path.join(
        System.tmp_dir!(),
        "fineshyt-export-fixtures-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    dest = Path.join(dir, name)
    File.cp!(fixture_source(), dest)
    on_exit(fn -> File.rm_rf!(dir) end)
    dest
  end

  defp fixture_source do
    Path.expand(Path.join([__DIR__, "..", "support", "fixtures", "gradient_800x600.jpg"]))
  end
end
