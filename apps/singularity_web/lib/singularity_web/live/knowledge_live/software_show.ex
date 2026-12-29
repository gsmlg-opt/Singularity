defmodule SingularityWeb.KnowledgeLive.SoftwareShow do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents
  alias Singularity.Knowledge
  alias SingularityWeb.Outbound

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    %{item: item, project: project, dependencies: dependencies} = Knowledge.software_item!(id)

    {:ok,
     assign(socket,
       page_title: item.title,
       item: item,
       project: project,
       dependencies: dependencies,
       versions: strings(item.attributes["versions"]),
       item_sources: Knowledge.list_item_sources(item.id),
       metadata: metadata(item),
       links: links(item)
     )}
  end

  defp strings(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp strings(_), do: []

  defp links(item) do
    [
      {dgettext("knowledge", "Original"), item.url},
      {dgettext("knowledge", "Documentation"), item.attributes["docs"]},
      {dgettext("knowledge", "Repository"), item.attributes["repository"]},
      {dgettext("knowledge", "Homepage"), item.attributes["homepage"]}
    ]
    |> Enum.filter(fn {_label, url} ->
      Outbound.web?(url) and match?({:ok, %URI{userinfo: nil}}, URI.new(url))
    end)
    |> Enum.uniq_by(&elem(&1, 1))
  end

  defp metadata(item) do
    attrs = item.attributes

    [
      {dgettext("knowledge", "Version"), attrs["version"]},
      {dgettext("knowledge", "License"), attrs["license"]},
      {dgettext("knowledge", "Repository"), attrs["path"]},
      {dgettext("knowledge", "File"), attrs["filename"]},
      {dgettext("knowledge", "Tag"), attrs["tag"]},
      {dgettext("knowledge", "Number"), attrs["number"]},
      {dgettext("knowledge", "State"), attrs["state"]},
      {dgettext("knowledge", "Author"), attrs["author"]},
      {dgettext("knowledge", "Category"), attrs["category"]},
      {dgettext("knowledge", "Labels"), Enum.join(strings(attrs["labels"]), ", ")},
      {dgettext("knowledge", "Comments"), attrs["comments"]},
      {dgettext("knowledge", "Published"), item.published_at && format_time(item.published_at)},
      {dgettext("knowledge", "Updated"), attrs["updated_at"]},
      {dgettext("knowledge", "Last seen"), format_time(item.last_seen_at)}
    ]
    |> Enum.filter(fn {_, value} -> is_integer(value) or (is_binary(value) and value != "") end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-software">
      <nav
        class="flex flex-wrap gap-4 text-primary text-sm"
        aria-label={dgettext("knowledge", "Software records")}
      >
        <.link navigate={~p"/knowledge/software"}>{dgettext("knowledge", "Software records")}</.link>
        <.link :if={@project} id="record-project" navigate={~p"/knowledge/projects/#{@project.id}"}>
          {@project.title}
        </.link>
        <.link id="item-history" navigate={~p"/knowledge/items/#{@item.id}/history"}>
          {dgettext("knowledge", "Links and history")}
        </.link>
      </nav>

      <header id="software-header" class="space-y-3">
        <div class="flex flex-wrap items-center gap-2">
          <.dm_badge variant="secondary" soft>{software_origin(@item)}</.dm_badge>
          <.dm_badge variant="neutral" soft>{software_label(@item.kind)}</.dm_badge>
          <.dm_badge :if={@item.attributes["draft"]} variant="warning" soft>
            {dgettext("knowledge", "Draft")}
          </.dm_badge>
          <.dm_badge :if={@item.attributes["prerelease"]} variant="warning" soft>
            {dgettext("knowledge", "Pre-release")}
          </.dm_badge>
        </div>
        <h1 class="text-2xl font-bold [overflow-wrap:anywhere]">{@item.title}</h1>
        <p
          :if={@item.summary && @item.summary != @item.content}
          class="max-w-3xl text-on-surface-variant [overflow-wrap:anywhere]"
        >
          {@item.summary}
        </p>
        <div class="flex flex-wrap gap-4 empty:hidden">
          <.external_link
            :for={{label, url} <- @links}
            href={url}
            class="text-primary hover:underline"
          >
            {label} <.dm_icon name="ui:external-link" class="size-4 inline" aria-hidden="true" />
          </.external_link>
        </div>
      </header>

      <.dm_card id="record-details">
        <h2 class="text-lg font-semibold">{dgettext("knowledge", "Record details")}</h2>
        <dl class="grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
          <div :for={{name, value} <- @metadata} class="min-w-0">
            <dt class="text-sm text-on-surface-variant">{name}</dt>
            <dd class="[overflow-wrap:anywhere]">{value}</dd>
          </div>
        </dl>
      </.dm_card>

      <%= if @item.kind == "software_package" do %>
        <section id="versions" class="space-y-3">
          <h2 class="text-lg font-semibold">{dgettext("knowledge", "Versions")}</h2>
          <p :if={@item.attributes["versions_truncated"]} class="text-sm text-on-surface-variant">
            {dgettext("knowledge", "Showing %{visible} of %{total} versions",
              visible: length(@versions),
              total: @item.attributes["versions_total"]
            )}
          </p>
          <p :if={@versions == []} class="text-sm text-on-surface-variant">
            {dgettext("knowledge", "No versions recorded.")}
          </p>
          <div :if={@versions != []} class="max-h-56 overflow-auto">
            <.dm_table id="package-versions" data={@versions} hover>
              <:col
                :let={version}
                label={dgettext("knowledge", "Version")}
                class="[overflow-wrap:anywhere]"
              >
                {version}
                <.dm_badge :if={version == @item.attributes["version"]} variant="primary" soft>
                  {dgettext("knowledge", "Selected")}
                </.dm_badge>
              </:col>
            </.dm_table>
          </div>
        </section>

        <section id="dependencies" class="space-y-3">
          <h2 class="text-lg font-semibold">{dgettext("knowledge", "Dependencies")}</h2>
          <p :if={@item.attributes["dependencies_truncated"]} class="text-sm text-on-surface-variant">
            {dgettext("knowledge", "Showing %{visible} of %{total} dependencies",
              visible: length(@dependencies),
              total: @item.attributes["dependencies_total"]
            )}
          </p>
          <p :if={@dependencies == []} class="text-sm text-on-surface-variant">
            {dgettext("knowledge", "No dependencies recorded.")}
          </p>
          <div :if={@dependencies != []} class="max-h-96 overflow-auto">
            <.dm_table id="package-dependencies" data={@dependencies} hover class="table-fixed">
              <:col
                :let={dep}
                label={dgettext("knowledge", "Package")}
                class="[overflow-wrap:anywhere]"
              >
                <.link
                  :if={dep.id}
                  navigate={~p"/knowledge/software/#{dep.id}"}
                  class="text-primary hover:underline"
                >
                  {dep.name}
                </.link>
                <span :if={!dep.id}>{dep.name}</span>
              </:col>
              <:col
                :let={dep}
                label={dgettext("knowledge", "Requirement")}
                class="[overflow-wrap:anywhere]"
              >
                {dep.requirement}
              </:col>
            </.dm_table>
          </div>
        </section>
      <% else %>
        <section :if={@item.content not in [nil, ""]} id="record-body" class="space-y-3">
          <h2 class="text-lg font-semibold">{dgettext("knowledge", "Content")}</h2>
          <pre class="max-h-[70vh] overflow-auto whitespace-pre-wrap [overflow-wrap:anywhere] text-sm">{@item.content}</pre>
        </section>
      <% end %>

      <.item_source_table :if={@item_sources != []} item_sources={@item_sources} />
    </Layouts.app>
    """
  end
end
