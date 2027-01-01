defmodule OrchestratorWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use OrchestratorWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header class="navbar px-4 sm:px-6 lg:px-8">
      <div class="flex-1">
        <a href="/" class="flex-1 flex w-fit items-center gap-2">
          <img src={~p"/images/logo.svg"} width="36" />
          <span class="text-sm font-semibold">v{Application.spec(:phoenix, :vsn)}</span>
        </a>
      </div>
      <div class="flex-none">
        <ul class="flex flex-column px-1 space-x-4 items-center">
          <li>
            <a href="https://phoenixframework.org/" class="btn btn-ghost">Website</a>
          </li>
          <li>
            <a href="https://github.com/phoenixframework/phoenix" class="btn btn-ghost">GitHub</a>
          </li>
          <li>
            <.theme_toggle />
          </li>
          <li>
            <a href="https://hexdocs.pm/phoenix/overview.html" class="btn btn-primary">
              Get Started <span aria-hidden="true">&rarr;</span>
            </a>
          </li>
        </ul>
      </div>
    </header>

    <main class="px-4 py-20 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-2xl space-y-4">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc "The header on every light page: wordmark, navigation and flash messages."
  attr :active, :atom,
    required: true,
    values: [:import, :gallery, :review, :projects, :collections, :settings, :report]

  attr :flash, :map, required: true

  def site_header(assigns) do
    ~H"""
    <header class="sticky top-0 z-40 border-b border-line bg-paper/95 backdrop-blur">
      <div class="flex flex-wrap items-center justify-between gap-x-8 gap-y-2 px-6 py-3 md:px-10">
        <.link navigate={~p"/gallery"} class="flex items-center gap-2.5 text-ink">
          <.bow class="h-5 w-8" />
          <span class="font-serif text-2xl font-black tracking-tight">fineshyt</span>
        </.link>
        <nav class="flex flex-wrap items-center gap-1 font-sans text-sm">
          <.nav_link to={~p"/"} active={@active == :import}>Import</.nav_link>
          <.nav_link to={~p"/gallery"} active={@active == :gallery}>Gallery</.nav_link>
          <.nav_link to={~p"/review"} active={@active == :review}>Review</.nav_link>
          <.nav_link to={~p"/projects"} active={@active == :projects}>Projects</.nav_link>
          <.nav_link to={~p"/collections"} active={@active == :collections}>Collections</.nav_link>
          <.nav_link to={~p"/settings"} active={@active == :settings}>Settings</.nav_link>
          <.link
            navigate={~p"/report"}
            aria-current={@active == :report && "page"}
            class={[
              "ml-2 px-2 py-2 text-xs transition-colors hover:text-ink",
              if(@active == :report, do: "text-ink", else: "text-ink-soft")
            ]}
          >
            Report a problem
          </.link>
        </nav>
      </div>
    </header>
    <.flash_group flash={@flash} />
    """
  end

  attr :to, :string, required: true
  attr :active, :boolean, default: false
  slot :inner_block, required: true

  defp nav_link(assigns) do
    ~H"""
    <.link
      navigate={@to}
      aria-current={@active && "page"}
      class={[
        "rounded-full px-4 py-2 transition-colors",
        @active && "bg-kitty-soft font-semibold text-ink",
        !@active && "text-ink-soft hover:bg-kitty-soft/60 hover:text-ink"
      ]}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  @doc "The little bow used as the app's mark."
  attr :class, :string, default: nil

  def bow(assigns) do
    ~H"""
    <svg viewBox="0 0 64 40" class={@class} aria-hidden="true">
      <g fill="var(--color-kitty)" stroke="var(--color-ink)" stroke-width="3" stroke-linejoin="round">
        <path d="M28 20C20 8 9 3 5 6s-3 25 0 28 15-2 23-14Z" />
        <path d="M36 20C44 8 55 3 59 6s3 25 0 28-15-2-23-14Z" />
        <circle cx="32" cy="20" r="6.5" />
      </g>
    </svg>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
