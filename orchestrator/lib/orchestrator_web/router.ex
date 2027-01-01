defmodule OrchestratorWeb.Router do
  use OrchestratorWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {OrchestratorWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", OrchestratorWeb do
    pipe_through :browser

    live "/", CuratorLive
    live "/gallery", GalleryLive
    live "/duplicates", DuplicatesLive
    live "/projects", ProjectsLive
    live "/collections", CollectionsLive
    live "/collections/:id", CollectionsLive
    live "/review", ReviewLive
    live "/logs", LogsLive
    live "/settings", SettingsLive
    live "/report", ReportLive
  end

  # Other scopes may use custom stacks.
  # scope "/api", OrchestratorWeb do
  #   pipe_through :api
  # end

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:orchestrator, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: OrchestratorWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
