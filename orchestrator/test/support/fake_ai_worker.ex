defmodule Orchestrator.FakeAiWorker do
  @moduledoc "Stands in for the Python service. `replies` maps a path to `{status, body}`."

  import ExUnit.Callbacks

  def start(replies) do
    plug = fn conn, _opts ->
      {status, body} = Map.fetch!(replies, conn.request_path)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end

    server = start_supervised!({Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    old = Application.get_env(:orchestrator, :ai_worker_url)
    Application.put_env(:orchestrator, :ai_worker_url, "http://127.0.0.1:#{port}")
    on_exit(fn -> Application.put_env(:orchestrator, :ai_worker_url, old) end)
  end
end
