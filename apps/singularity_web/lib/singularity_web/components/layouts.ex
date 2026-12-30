defmodule SingularityWeb.Layouts do
  @moduledoc """
  The root layout and the app shell, following backplane_admin: a sticky
  primary appbar with the four sections, a sticky per-section `dm_left_menu`,
  and content in `max-w-7xl`.
  """
  use SingularityWeb, :html

  embed_templates "layouts/*"

  @doc """
  Renders the app shell.

      <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-all">
        <h1>…</h1>
      </Layouts.app>
  """
  attr :flash, :map, required: true
  attr :socket, Phoenix.LiveView.Socket, required: true
  attr :section, :atom, required: true, values: [:overview, :knowledge, :source, :system]
  attr :active, :string, default: "", doc: "id of the active left-menu item"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <div class="min-h-full bg-surface text-on-surface">
      <header class="appbar appbar-sticky appbar-primary app-header">
        <.link navigate="/" class="appbar-brand no-underline">
          <.dm_icon name="brand:singularity" variant="mono" class="size-8" />
          <span class="appbar-title">Singularity</span>
        </.link>
        <nav class="appbar-actions ml-auto" aria-label={gettext("Main navigation")}>
          <.link
            :for={item <- top_nav_items()}
            id={"top-nav-#{item.section}"}
            navigate={item.to}
            class={[
              "appbar-action rounded-md whitespace-nowrap no-underline",
              item.section == @section && "bg-primary-container text-on-primary-container"
            ]}
            aria-current={item.section == @section && "page"}
          >
            {item.label}
          </.link>
        </nav>
      </header>
      <div class="min-h-[calc(100vh-4rem)] bg-surface-container-low lg:flex">
        <.dm_left_menu
          id="section-menu"
          sticky
          socket={@socket}
          groups={left_menu_groups(@section)}
          active={@active}
          nav_label={gettext("Section navigation")}
          expand_label={gettext("Expand navigation")}
          collapse_label={gettext("Collapse navigation")}
          class="app-sidebar nested-menu-secondary lg:sticky lg:top-16 lg:h-[calc(100dvh-4rem)] text-secondary-content"
        />
        <main class="min-w-0 flex-1">
          <div class="mx-auto w-full max-w-7xl space-y-6 px-4 py-6 sm:px-6 lg:px-8">
            <.dm_flash_group flash={@flash} />
            {render_slot(@inner_block)}
          </div>
        </main>
      </div>
    </div>
    """
  end

  @doc "The appbar's top-level sections."
  def top_nav_items do
    [
      %{section: :overview, label: gettext("Overview"), to: "/"},
      %{section: :knowledge, label: gettext("Knowledge"), to: "/knowledge"},
      %{section: :source, label: gettext("Source"), to: "/source/sources"},
      %{section: :system, label: gettext("System"), to: "/system/accounts"}
    ]
  end

  @doc "Left-menu groups of a section, in the data shape `dm_left_menu` expects."
  def left_menu_groups(:overview) do
    [
      %{
        id: "overview",
        label: gettext("Overview"),
        items: [
          %{
            id: "overview-home",
            label: gettext("Overview"),
            to: "/",
            icon: "ui:dashboard"
          },
          %{
            id: "overview-activity",
            label: gettext("Activity"),
            to: "/overview/activity",
            icon: "ui:activity"
          }
        ]
      }
    ]
  end

  def left_menu_groups(:knowledge) do
    [
      %{
        id: "browse",
        label: gettext("Browse"),
        items: [
          %{
            id: "knowledge-all",
            label: gettext("All knowledge"),
            to: "/knowledge",
            icon: "ui:bookmarks"
          },
          %{
            id: "knowledge-projects",
            label: gettext("Software projects"),
            to: "/knowledge/projects",
            icon: "ui:git-repository"
          },
          %{
            id: "knowledge-software",
            label: dgettext("knowledge", "Software records"),
            to: "/knowledge/software",
            icon: "ui:package"
          },
          %{
            id: "knowledge-wikipedia",
            label: dgettext("knowledge", "English Wikipedia"),
            to: "/knowledge/wikipedia",
            icon: "ui:archive"
          },
          %{
            id: "knowledge-rfcs",
            label: gettext("IETF RFCs"),
            to: "/knowledge/ietf-rfcs",
            icon: "ui:file-text"
          },
          %{
            id: "knowledge-books",
            label: dgettext("knowledge", "Published books"),
            to: "/knowledge/books",
            icon: "ui:book-open"
          },
          %{
            id: "knowledge-library",
            label: dgettext("knowledge", "Documents and articles"),
            to: "/knowledge/library",
            icon: "ui:folder"
          }
        ]
      }
    ]
  end

  def left_menu_groups(:source) do
    [
      %{
        id: "source",
        label: gettext("Source"),
        items: [
          %{
            id: "source-sources",
            label: gettext("Sources"),
            to: "/source/sources",
            icon: "ui:broadcast"
          },
          %{
            id: "source-manual",
            label: gettext("Manual"),
            to: "/source/manual",
            icon: "ui:file-add"
          },
          %{
            id: "source-runs",
            label: gettext("Collection runs"),
            to: "/source/runs",
            icon: "ui:history"
          }
        ]
      }
    ]
  end

  def left_menu_groups(:system) do
    [
      %{
        id: "system",
        label: gettext("System"),
        items: [
          %{
            id: "system-accounts",
            label: gettext("Accounts"),
            to: "/system/accounts",
            icon: "ui:account-token"
          },
          %{
            id: "system-embeddings",
            label: dgettext("system", "Embeddings"),
            to: "/system/embeddings",
            icon: "ui:network"
          },
          %{
            id: "system-agents",
            label: dgettext("system", "Agent access"),
            to: "/system/agents",
            icon: "ui:key"
          },
          %{
            id: "system-appearance",
            label: gettext("Appearance"),
            to: "/system/appearance",
            icon: "ui:palette"
          },
          %{
            id: "system-status",
            label: gettext("System status"),
            to: "/system/status",
            icon: "ui:server"
          }
        ]
      }
    ]
  end
end
