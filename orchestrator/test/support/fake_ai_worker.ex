defmodule Orchestrator.FakeAiWorker do
  @moduledoc """
  Stands in for the Python service. `replies` maps a path to `{status, body}`,
  or to a function that gets the request's params and returns one.
  """

  import ExUnit.Callbacks

  defp parse(conn) do
    opts = Plug.Parsers.init(parsers: [:multipart, :json], json_decoder: Jason, pass: ["*/*"])
    Plug.Parsers.call(conn, opts).params
  end

  def start(replies) do
    plug = fn conn, _opts ->
      {status, body} =
        case Map.fetch!(replies, conn.request_path) do
          reply when is_function(reply) -> conn |> parse() |> reply.()
          reply -> reply
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end

    # Don't wait at the end of a test for connections `Req` keeps open.
    options = [thousand_island_options: [shutdown_timeout: 0]]

    server =
      start_supervised!(
        {Bandit, [plug: plug, port: 0, ip: :loopback, startup_log: false] ++ options}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    old = Application.get_env(:orchestrator, :ai_worker_url)
    Application.put_env(:orchestrator, :ai_worker_url, "http://127.0.0.1:#{port}")
    on_exit(fn -> Application.put_env(:orchestrator, :ai_worker_url, old) end)
  end
end
