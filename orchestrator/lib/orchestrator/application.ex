defmodule Orchestrator.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    Orchestrator.Uploads.ensure_dir!()

    # The SQLite file's parent dir (e.g. ~/Library/Application Support/Fineshyt)
    # may not exist yet on a fresh install. ecto_sqlite3 creates the db file
    # but not intermediate dirs, so make them before the Repo starts.
    ensure_db_dir()

    children = [
      OrchestratorWeb.Telemetry,
      Orchestrator.Repo,
      {DNSCluster, query: Application.get_env(:orchestrator, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Orchestrator.PubSub},
      # Start a worker by calling: Orchestrator.Worker.start_link(arg)
      # {Orchestrator.Worker, arg},
      # Start the Finch HTTP client for sending emails
      {Finch, name: Orchestrator.Finch},
      {Task.Supervisor, name: Orchestrator.TaskSupervisor},
      Orchestrator.Originals,
      Orchestrator.OriginalsFinder,

      # Before Oban, so recovered jobs aren't confused with newly started ones
      %{id: :rescue_jobs, start: {__MODULE__, :rescue_interrupted_jobs, []}},
      {Oban, Application.fetch_env!(:orchestrator, Oban)},
      # Start to serve requests, typically the last entry
      OrchestratorWeb.Endpoint
    ]

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Orchestrator.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @doc false
  # Only the server owns the job queue. Mix tasks boot this app too, possibly
  # next to a running server whose jobs really are executing.
  def rescue_interrupted_jobs do
    if Phoenix.Endpoint.server?(:orchestrator, OrchestratorWeb.Endpoint) do
      count = Orchestrator.ImportStatus.rescue_interrupted()
      if count > 0, do: Logger.info("Resuming #{count} jobs interrupted when the app closed.")
    end

    :ignore
  rescue
    # E.g. a database that hasn't been migrated yet.
    e ->
      Logger.warning("Could not check for interrupted jobs: #{Exception.message(e)}")
      :ignore
  end

  # Ensure the parent directory of the configured SQLite database exists.
  # ecto_sqlite3 creates the db file itself but not intermediate dirs, which
  # matters for the prod default under a per-user data dir.
  defp ensure_db_dir do
    case Application.get_env(:orchestrator, Orchestrator.Repo)[:database] do
      path when is_binary(path) and path != "" ->
        File.mkdir_p!(Path.dirname(Path.expand(path)))

      _ ->
        :ok
    end
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    OrchestratorWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
