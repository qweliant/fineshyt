defmodule Orchestrator.SubjectsTest do
  use ExUnit.Case, async: true

  alias Orchestrator.Subjects
  alias Orchestrator.Subjects.TagCompose

  doctest Orchestrator.Subjects.TagCompose
  doctest Mix.Tasks.Fineshyt.BackfillSubjects

  describe "strategy resolution" do
    test "resolves known strategies" do
      assert {:ok, TagCompose} = Subjects.fetch("tags")
      assert {:ok, Orchestrator.Subjects.Llm} = Subjects.fetch("llm")
    end

    test "unknown strategy names the known ones" do
      assert {:error, msg} = Subjects.fetch("psychic")
      assert msg =~ "psychic"
      assert msg =~ "tags"
    end

    test "the llm strategy fails loudly rather than stubbing silently" do
      assert {:error, msg} = Orchestrator.Subjects.Llm.generate(%{}, MapSet.new())
      assert msg =~ "not implemented"
      assert msg =~ "--strategy tags"
    end
  end

  describe "TagCompose" do
    test "composes a noun phrase, not a tag dump" do
      {:ok, subject, :fresh} =
        TagCompose.generate(%{tags: ["spring", "floral", "close-up", "macro"]}, MapSet.new())

      assert subject =~ "of"
      refute subject == "spring, floral, close-up, macro"
    end

    test "splits comma-joined tags the model emits as one string" do
      {:ok, subject, _} =
        TagCompose.generate(%{tags: ["Nature, Tranquility, Flower, B&W, Macro"]}, MapSet.new())

      # would otherwise render the raw joined string verbatim
      refute subject == "nature, tranquility, flower, b&w, macro"
      assert subject =~ "and"
    end

    test "declines when there are no tags rather than emitting a category label" do
      assert {:error, :no_tags} =
               TagCompose.generate(%{tags: [], content_type: "other"}, MapSet.new())

      assert {:error, :no_tags} = TagCompose.generate(%{tags: nil}, MapSet.new())
    end

    test "does not invent spelling corrections" do
      {:ok, subject, _} = TagCompose.generate(%{tags: ["Dafeodil"]}, MapSet.new())
      assert subject =~ "dafeodil"
    end

    test "collision disambiguates with a real detail, never a counter" do
      meta = %{tags: ["flower"], mood: "Peaceful", content_type: "still_life"}
      {:ok, first, :fresh} = TagCompose.generate(meta, MapSet.new())

      taken = MapSet.new([String.downcase(first)])
      {:ok, second, :disambiguated} = TagCompose.generate(meta, taken)

      assert second != first
      assert second =~ "peaceful"
      refute second =~ ~r/\d$/
    end

    test "reports :fresh when no collision occurred" do
      assert {:ok, _, :fresh} = TagCompose.generate(%{tags: ["orchid"]}, MapSet.new())
    end

    test "drops tags that are substrings of a longer sibling" do
      assert TagCompose.normalise_tags(["floral", "floral close up", "macro"]) ==
               ["floral close up", "macro"]
    end

    test "truncates rather than emitting unbounded alt text" do
      long = Enum.map(1..40, &"verylongtagnumber#{&1}")
      {:ok, subject, _} = TagCompose.generate(%{tags: long}, MapSet.new())
      assert byte_size(subject) <= 124
    end
  end

  describe "weak?/2" do
    test "treats blank and short subjects as weak" do
      assert Mix.Tasks.Fineshyt.BackfillSubjects.weak?(nil, 3)
      assert Mix.Tasks.Fineshyt.BackfillSubjects.weak?("", 3)
      assert Mix.Tasks.Fineshyt.BackfillSubjects.weak?("   ", 3)
      assert Mix.Tasks.Fineshyt.BackfillSubjects.weak?("Flower", 3)
      assert Mix.Tasks.Fineshyt.BackfillSubjects.weak?("Crocus Flower", 3)
    end

    test "leaves real descriptions alone" do
      refute Mix.Tasks.Fineshyt.BackfillSubjects.weak?("buzzy bee on flowering plant", 3)
    end

    test "threshold is tunable" do
      assert Mix.Tasks.Fineshyt.BackfillSubjects.weak?("buzzy bee on flowering plant", 9)
    end
  end
end
