defmodule Orchestrator.ImportStatus do
  @moduledoc """
  What the import pipeline is doing right now, read from the job table.

  The jobs are the truth: they survive a page reload or an app restart, and
  they include work that failed before it could announce anything. Oban also
  timestamps every job, so step timings come for free.
  """

  import Ecto.Query

  alias Oban.Job
  alias Orchestrator.Repo

  @scan inspect(Orchestrator.Workers.LocalBatchImportWorker)
  @convert inspect(Orchestrator.Workers.ConversionWorker)
  @embed inspect(Orchestrator.Workers.EmbeddingWorker)
  @describe inspect(Orchestrator.Workers.AiCurationWorker)

  @steps %{@scan => :scan, @convert => :convert, @embed => :embed, @describe => :describe}
  @workers Map.keys(@steps)
  @unfinished ~w(available scheduled executing retryable)
  @timing_sample 20

  @doc """
  Returns:

    * `:left` — unfinished jobs per step
    * `:running` — `%{step, file, seconds, attempt, max_attempts}` per running job
    * `:average_ms` — mean duration per step over recent jobs, `nil` if none
    * `:waiting` — whether jobs are waiting for a service that isn't running
    * `:last_error` — why the most recent job waiting for a retry failed
  """
  def snapshot(now \\ DateTime.utc_now()) do
    %{
      left: left(),
      running: running(now),
      average_ms: Map.new(@steps, fn {worker, step} -> {step, average_ms(worker)} end),
      waiting: waiting?(),
      last_error: last_error()
    }
  end

  @doc "Whether an import still has photos to scan, convert or describe."
  def active?(%{left: left}), do: left.scan + left.convert + left.describe > 0

  @doc """
  Make jobs that were running when the app last closed available again.

  Nothing else does: Oban leaves them `executing` forever. Only the server may
  call this, at boot, before its own queues start. The interrupted attempt
  isn't counted, because it didn't fail.
  """
  def rescue_interrupted do
    {count, _} =
      Repo.update_all(
        from(j in Job,
          where: j.state == "executing",
          update: [set: [state: "available", attempt: fragment("max(? - 1, 0)", j.attempt)]]
        ),
        []
      )

    count
  end

  defp left do
    counts =
      Repo.all(
        from j in Job,
          where: j.worker in ^@workers and j.state in ^@unfinished,
          group_by: j.worker,
          select: {j.worker, count(j.id)}
      )
      |> Map.new()

    Map.new(@steps, fn {worker, step} -> {step, Map.get(counts, worker, 0)} end)
  end

  defp running(now) do
    Repo.all(
      from j in Job,
        where: j.worker in ^@workers and j.state == "executing",
        order_by: j.attempted_at
    )
    |> Enum.map(fn job ->
      %{
        step: @steps[job.worker],
        file: job.args |> Map.get("file_path", "") |> Path.basename(),
        seconds: max(DateTime.diff(now, job.attempted_at || now), 0),
        attempt: job.attempt,
        max_attempts: job.max_attempts
      }
    end)
  end

  defp average_ms(worker) do
    durations =
      Repo.all(
        from j in Job,
          where: j.worker == ^worker and j.state == "completed",
          order_by: [desc: j.id],
          limit: @timing_sample,
          select: {j.attempted_at, j.completed_at}
      )
      |> Enum.map(fn {started, finished} -> DateTime.diff(finished, started, :millisecond) end)

    if durations != [], do: round(Enum.sum(durations) / length(durations))
  end

  # A job only goes back to `scheduled` after a try when it was snoozed.
  defp waiting? do
    Repo.exists?(
      from j in Job, where: j.worker in ^@workers and j.state == "scheduled" and j.attempt > 0
    )
  end

  defp last_error do
    job =
      Repo.one(
        from j in Job,
          where: j.worker in ^@workers and j.state == "retryable",
          order_by: [desc: j.attempted_at],
          limit: 1
      )

    with %Job{errors: [_ | _] = errors} <- job,
         %{"error" => error} <- List.last(errors) do
      error |> String.split("\n") |> hd() |> String.slice(0, 300)
    else
      _ -> nil
    end
  end
end
