defmodule SingularityWeb.Router do
  use SingularityWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {SingularityWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :assign_theme
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", SingularityWeb do
    pipe_through :browser

    get "/out", OutboundController, :show
    live "/", OverviewLive.Index, :index
    live "/overview/activity", OverviewLive.Activity, :index
    live "/knowledge", KnowledgeLive.Search, :index
    live "/knowledge/items/:id/history", KnowledgeLive.History, :index
    live "/knowledge/items/:id/excerpt", KnowledgeLive.Excerpt, :show
    live "/knowledge/software", KnowledgeLive.SoftwareIndex, :index
    live "/knowledge/software/:id", KnowledgeLive.SoftwareShow, :show
    live "/knowledge/projects", KnowledgeLive.Index, :projects
    live "/knowledge/projects/:id", KnowledgeLive.Show, :show
    live "/knowledge/wikipedia", KnowledgeLive.WikipediaIndex, :index
    live "/knowledge/wikipedia/:id", KnowledgeLive.WikipediaShow, :show
    live "/knowledge/ietf-rfcs", KnowledgeLive.RfcIndex, :index
    live "/knowledge/ietf-rfcs/:number", KnowledgeLive.RfcShow, :show
    live "/knowledge/books", KnowledgeLive.BookIndex, :index
    live "/knowledge/books/:id", KnowledgeLive.BookShow, :show
    get "/knowledge/books/:id/download", BookDownloadController, :show
    get "/knowledge/books/:id/cover", BookDownloadController, :cover
    live "/knowledge/library", KnowledgeLive.LibraryIndex, :index
    live "/knowledge/library/:id", KnowledgeLive.LibraryShow, :show
    get "/knowledge/library/:id/download", DocumentDownloadController, :show
    live "/source/manual/documents/new", SourceLive.LibraryForm, :document
    live "/source/manual/bookmarks/new", SourceLive.LibraryForm, :bookmark
    live "/source/sources", SourceLive.Index, :index
    live "/source/sources/new", SourceLive.Form, :new
    live "/source/sources/:id/edit", SourceLive.Form, :edit
    live "/source/sources/:id", SourceLive.Show, :show
    live "/source/manual", SourceLive.Manual, :index
    live "/source/manual/books/new", SourceLive.BookForm, :new
    live "/source/manual/books/import", SourceLive.BookImport, :index
    live "/source/runs", SourceLive.Runs, :index
    live "/source/runs/:id", SourceLive.RunShow, :show
    live "/system/accounts", SystemLive.Accounts, :show
    live "/system/accounts/:account", SystemLive.Accounts, :show
    live "/system/agents", SystemLive.Agents, :show
    live "/system/embeddings", SystemLive.Embeddings, :index
    live "/system/appearance", SystemLive.Appearance, :show
    live "/system/status", SystemLive.Status, :show
  end

  pipeline :agent do
    plug SingularityWeb.AgentAccess
  end

  scope "/api/v1", SingularityWeb do
    pipe_through [:agent, :api]
    get "/knowledge", AgentController, :search, log: false
    get "/knowledge/:id", AgentController, :read, log: false
  end

  scope "/", SingularityWeb do
    pipe_through :agent
    post "/mcp", AgentController, :mcp, log: false
    get "/mcp", AgentController, :stream, log: false
  end

  # The root layout renders `data-theme` from the chosen colour theme.
  defp assign_theme(conn, _opts), do: assign(conn, :theme, Singularity.Settings.theme())
end
