defmodule Orchestrator.AiWorker do
  @moduledoc """
  Resolves URLs for the Python AI worker service.

  The base URL is configurable so the same code works for both:

    * native dev: AI worker runs on `http://127.0.0.1:8000` on the host
    * docker compose: orchestrator and ai_worker live in separate
      containers, reachable as `http://ai_worker:8000` over the
      compose network

  Set the `AI_WORKER_URL` env var to override; otherwise we default to
  the native-dev URL. The compose file passes the docker-side URL in.
  """

  require Logger

  @default_base_url "http://127.0.0.1:8000"

  @doc """
  Returns the absolute URL for an AI worker endpoint.

  ## Examples

      iex> Orchestrator.AiWorker.url("/api/v1/curate")
      "http://127.0.0.1:8000/api/v1/curate"
  """
  @spec url(String.t()) :: String.t()
  def url(path) when is_binary(path) do
    base = Application.get_env(:orchestrator, :ai_worker_url, @default_base_url)
    base <> path
  end

  @doc """
  Whether a `Req` result means the service, or the model behind it, was
  stopped or still loading before it got the request.

  That says nothing about the photo, so workers wait with `wait/1` instead of
  using up one of its tries. A connection that breaks partway doesn't count:
  the photo may be what crashed the service.
  """
  def down?({:error, %Req.TransportError{reason: :econnrefused}}), do: true
  def down?({:ok, %Req.Response{status: 503}}), do: true
  def down?(_), do: false

  @doc "The job result for `down?/1`: look again soon. The desktop app restarts what stopped."
  def wait(what) do
    Logger.warning("The AI service isn't running, so #{what} is waiting for it.")
    {:snooze, 15}
  end
end
