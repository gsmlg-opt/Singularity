defmodule SingularityWeb.SourceLive.Form do
  use SingularityWeb, :live_view

  alias Singularity.Sources

  @trending_intervals Jason.encode!(%{"daily" => 1_440, "weekly" => 10_080, "monthly" => 43_200})

  @impl true
  def mount(params, _session, socket),
    do: {:ok, apply_action(socket, socket.assigns.live_action, params)}

  defp apply_action(socket, :new, params) do
    case params["kind"] && Sources.fetch_source_type(params["kind"]) do
      {:ok, type} ->
        source = Sources.new_source(type.kind)

        assign(socket,
          page_title: dgettext("source", "New source: %{type}", type: type.label),
          source: source,
          type: type,
          form: to_form(Sources.change_source(source))
        )

      _no_type ->
        assign(socket,
          page_title: dgettext("source", "Choose a source type"),
          source: nil,
          type: nil,
          form: nil,
          types: Sources.list_source_types()
        )
    end
  end

  defp apply_action(socket, :edit, %{"id" => id}) do
    source = Sources.get_source!(id)

    case Sources.fetch_source_type(source.kind) do
      {:ok, type} ->
        assign(socket,
          page_title: dgettext("source", "Edit source"),
          source: source,
          type: type,
          form: to_form(Sources.change_source(source))
        )

      :error ->
        socket
        |> put_flash(
          :error,
          dgettext("source", "Source type %{kind} is unavailable, so the source cannot be edited",
            kind: source.kind
          )
        )
        |> push_navigate(to: ~p"/source/sources")
    end
  end

  @impl true
  def handle_event("validate", %{"source" => params}, socket) do
    changeset =
      socket.assigns.source |> Sources.change_source(params) |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset))}
  end

  def handle_event("save", %{"source" => params}, socket) do
    result =
      case socket.assigns.live_action do
        :new -> Sources.create_source(Map.put(params, "kind", socket.assigns.source.kind))
        :edit -> Sources.update_source(socket.assigns.source, params)
      end

    case result do
      {:ok, source} ->
        {:noreply,
         socket
         |> put_flash(:info, dgettext("source", "Saved"))
         |> push_navigate(to: ~p"/source/sources/#{source.id}")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  defp config_value(form, name) do
    config = form[:config].value || %{}
    Map.get(config, to_string(name)) || Map.get(config, name)
  end

  # Collector field labels are English data; translate them at runtime.
  defp field_label(field), do: Gettext.dgettext(SingularityWeb.Gettext, "source", field.label)

  attr :field, :map, required: true
  attr :value, :string, default: nil

  defp config_autocomplete(assigns) do
    {display_value, _slug} =
      List.keyfind(assigns.field.options, assigns.value, 1, {assigns.value, assigns.value})

    assigns = assign(assigns, id: "config-#{assigns.field.name}", display_value: display_value)

    ~H"""
    <div
      id={"#{@id}-autocomplete"}
      class="autocomplete"
      phx-hook="SourceAutocomplete"
      phx-update="ignore"
    >
      <.dm_input
        id={@id}
        name={nil}
        label={field_label(@field)}
        value={@display_value}
        role="combobox"
        autocomplete="off"
        aria-autocomplete="list"
        aria-expanded="false"
        aria-controls={"#{@id}-options"}
      />
      <input
        id={"#{@id}-value"}
        type="hidden"
        name={"source[config][#{@field.name}]"}
        value={@value || ""}
      />
      <ul
        id={"#{@id}-options"}
        role="listbox"
        aria-label={field_label(@field)}
        class="autocomplete-dropdown autocomplete-options bg-surface-container-high"
        hidden
      >
        <li
          :for={{label, slug} <- @field.options}
          id={"#{@id}-option-#{slug}"}
          role="option"
          aria-selected={to_string(slug == @value)}
          data-value={slug}
          class="autocomplete-option"
        >
          {label}
        </li>
      </ul>
    </div>
    """
  end

  # Marks the collectors' type and field labels for `mix gettext.extract`; never called.
  @doc false
  def collector_field_labels,
    do: [
      dgettext_noop("source", "Language (leave blank for all)"),
      dgettext_noop("source", "Range"),
      dgettext_noop("source", "GitHub Trending"),
      dgettext_noop("source", "GitHub Stars"),
      dgettext_noop("source", "IETF RFCs"),
      dgettext_noop("source", "English Wikipedia"),
      dgettext_noop("source", "Feed URL"),
      dgettext_noop("source", "GitHub repository"),
      dgettext_noop("source", "Repository (owner/repo)"),
      dgettext_noop("source", "GitHub organization"),
      dgettext_noop("source", "Organization"),
      dgettext_noop("source", "GitLab project"),
      dgettext_noop("source", "Project (group/project)"),
      dgettext_noop("source", "GitLab group"),
      dgettext_noop("source", "Group or subgroup"),
      dgettext_noop("source", "Collection scope"),
      dgettext_noop("source", "GitHub access"),
      dgettext_noop("source", "Hex package"),
      dgettext_noop("source", "Package name (e.g. phoenix)"),
      dgettext_noop("source", "npm package"),
      dgettext_noop("source", "Package name (e.g. @types/node)"),
      dgettext_noop("source", "PyPI package"),
      dgettext_noop("source", "Project name (e.g. requests)"),
      dgettext_noop("source", "crates.io package"),
      dgettext_noop("source", "Crate name (e.g. serde)"),
      dgettext_noop("source", "Go module"),
      dgettext_noop("source", "Public module path (e.g. golang.org/x/text)"),
      dgettext_noop("source", "pub.dev package"),
      dgettext_noop("source", "Dart package name (e.g. http)"),
      dgettext_noop("source", "RSS / Atom")
    ]

  defp type_presentation("github_trending") do
    %{
      icon: "ui:chart-line",
      tone: "bg-tertiary-container text-on-tertiary-container",
      category: dgettext("source", "Software projects"),
      description:
        dgettext(
          "source",
          "Track repositories on GitHub’s daily, weekly, or monthly trending charts."
        ),
      setup: dgettext("source", "Choose a time range and an optional language")
    }
  end

  defp type_presentation("github_stars") do
    %{
      icon: "ui:star",
      tone: "bg-secondary-container text-on-secondary-container",
      category: dgettext("source", "Software projects"),
      description:
        dgettext(
          "source",
          "Follow the repositories a GitHub user stars as their collection changes."
        ),
      setup: dgettext("source", "Enter a GitHub username")
    }
  end

  defp type_presentation("wikipedia") do
    %{
      icon: "ui:archive",
      tone: "bg-tertiary-container text-on-tertiary-container",
      category: dgettext("source", "Reference documents"),
      description:
        dgettext(
          "source",
          "Download the full English Wikipedia snapshot for offline search and reading."
        ),
      setup: dgettext("source", "Monthly updates via Wikimedia Enterprise")
    }
  end

  defp type_presentation("ietf_rfc") do
    %{
      icon: "ui:file-text",
      tone: "bg-primary-container text-on-primary-container",
      category: dgettext("source", "Reference documents"),
      description:
        dgettext(
          "source",
          "Read full-text RFCs from the RFC Editor and track changes to each document."
        ),
      setup: dgettext("source", "Set a name and collection interval")
    }
  end

  defp type_presentation("rss") do
    %{
      icon: "ui:broadcast",
      tone: "bg-tertiary-container text-on-tertiary-container",
      category: dgettext("source", "Articles"),
      description: dgettext("source", "Save articles from a feed as they are published."),
      setup: dgettext("source", "Enter a feed URL on a configured host")
    }
  end

  defp type_presentation(kind)
       when kind in ~w(github_repository github_organization gitlab_project gitlab_group) do
    directory? = kind in ~w(github_organization gitlab_group)

    %{
      icon: if(directory?, do: "ui:organization", else: "ui:git-repository"),
      tone: "bg-secondary-container text-on-secondary-container",
      category: dgettext("source", "Software projects"),
      description:
        if(directory?,
          do:
            dgettext(
              "source",
              "Discover projects and choose which records to collect for each one."
            ),
          else:
            dgettext("source", "Track one project, its releases, issues, README and changelog.")
        ),
      setup:
        if(directory?,
          do: dgettext("source", "Enter an organization or group path"),
          else: dgettext("source", "Enter a project path and choose a scope")
        )
    }
  end

  defp type_presentation(kind)
       when kind in ~w(hex_package npm_package pypi_package crates_package go_module pub_package) do
    %{
      icon: "ui:package",
      tone: "bg-primary-container text-on-primary-container",
      category: dgettext("source", "Software packages"),
      description:
        dgettext("source", "Track a package’s versions, dependencies and upstream links."),
      setup:
        if(kind == "go_module",
          do: dgettext("source", "Enter a public module path"),
          else: dgettext("source", "Enter the package name in this registry")
        )
    }
  end

  defp type_presentation(_kind) do
    %{
      icon: "ui:broadcast",
      tone: "bg-primary-container text-on-primary-container",
      category: nil,
      description: dgettext("source", "Collect items from this source into your knowledge base."),
      setup: dgettext("source", "Configure the source in the next step")
    }
  end

  defp option_label(:scope, "metadata"), do: dgettext("source", "Project metadata only")
  defp option_label(:scope, "all"), do: dgettext("source", "All available records")
  defp option_label(:scope, "files"), do: dgettext("source", "README and changelog")
  defp option_label(:scope, "issues"), do: dgettext("source", "Issues")
  defp option_label(:scope, "releases"), do: dgettext("source", "Releases")
  defp option_label(:scope, "discussions"), do: dgettext("source", "Discussions")
  defp option_label(:access, "public"), do: dgettext("source", "Public")
  defp option_label(:access, "authenticated"), do: dgettext("source", "Authenticated")
  defp option_label(_, value), do: value

  attr :type, :map, required: true

  defp source_type_card(assigns) do
    assigns = assign(assigns, :presentation, type_presentation(assigns.type.kind))

    ~H"""
    <.link
      navigate={~p"/source/sources/new?kind=#{@type.kind}"}
      id={"type-#{@type.kind}"}
      aria-labelledby={"type-#{@type.kind}-title"}
      aria-describedby={"type-#{@type.kind}-description type-#{@type.kind}-setup"}
      class="group block h-full rounded-xl no-underline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-on-surface"
    >
      <.dm_card
        padding="none"
        class="h-full overflow-hidden border border-outline group-hover:border-primary group-focus-visible:border-primary motion-safe:transition-[border-color]"
        body_class="flex h-full flex-col gap-0"
      >
        <div class={[
          "source-type-banner flex items-center justify-between px-5 py-4 sm:px-6",
          @presentation.tone
        ]}>
          <.dm_icon name={@presentation.icon} class="size-9" aria-hidden="true" />
          <span :if={@presentation.category} class="text-xs font-medium">{@presentation.category}</span>
        </div>
        <div class="flex flex-1 flex-col gap-3 bg-surface-container p-5 text-on-surface sm:p-6">
          <h2 id={"type-#{@type.kind}-title"} class="text-lg font-semibold">
            {Gettext.dgettext(SingularityWeb.Gettext, "source", @type.label)}
          </h2>
          <p
            id={"type-#{@type.kind}-description"}
            class="flex-1 text-sm leading-relaxed text-on-surface-variant"
          >
            {@presentation.description}
          </p>
          <div class="mt-2 flex min-h-14 items-center justify-between gap-4 border-t border-outline-variant pt-4">
            <p id={"type-#{@type.kind}-setup"} class="text-xs leading-relaxed text-on-surface-variant">
              {@presentation.setup}
            </p>
            <span class="inline-flex size-8 shrink-0 items-center justify-center rounded-full bg-primary-container text-on-primary-container group-hover:bg-primary group-hover:text-primary-content group-focus-visible:bg-primary group-focus-visible:text-primary-content">
              <.dm_icon name="ui:arrow-right" class="size-4" aria-hidden="true" />
            </span>
          </div>
        </div>
      </.dm_card>
    </.link>
    """
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :trending_intervals, @trending_intervals)

    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:source} active="source-sources">
      <div class="space-y-6">
        <.link
          :if={is_nil(@type)}
          id="back-to-sources"
          navigate={~p"/source/sources"}
          class="inline-flex items-center gap-2 rounded text-sm text-on-surface-variant hover:text-primary focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-on-surface"
        >
          <.dm_icon name="ui:arrow-left" class="h-4 w-4" aria-hidden="true" />
          {dgettext("source", "Back to sources")}
        </.link>
        <.link
          :if={@type && @live_action == :new}
          id="change-source-type"
          navigate={~p"/source/sources/new"}
          class="inline-flex items-center gap-2 rounded text-sm text-on-surface-variant hover:text-primary focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-on-surface"
        >
          <.dm_icon name="ui:arrow-left" class="h-4 w-4" aria-hidden="true" />
          {dgettext("source", "Choose another source type")}
        </.link>
        <div class="space-y-3">
          <h1 class="text-2xl font-bold">{@page_title}</h1>
          <p :if={is_nil(@type)} class="max-w-2xl text-sm leading-relaxed text-on-surface-variant">
            {dgettext(
              "source",
              "Select a source to start adding projects or reference documents to your knowledge base."
            )}
          </p>
        </div>
      </div>

      <div :if={is_nil(@type)} class="space-y-6">
        <div
          id="source-types"
          class="grid grid-cols-[repeat(auto-fit,minmax(min(100%,16rem),1fr))] items-stretch gap-6"
        >
          <.source_type_card :for={type <- @types} type={type} />
        </div>
        <div class="flex flex-col gap-4 border-t border-outline-variant pt-6 sm:flex-row sm:items-center sm:justify-between">
          <div class="flex items-center gap-3 text-sm text-on-surface-variant">
            <.dm_icon name="ui:file-add" class="h-5 w-5 shrink-0" aria-hidden="true" />
            <p>{dgettext("source", "Have a specific project in mind?")}</p>
          </div>
          <.link
            id="add-project-manually"
            navigate={~p"/source/manual"}
            class="inline-flex items-center gap-2 self-start rounded-md bg-primary-container px-3 py-2 text-sm font-medium text-on-primary-container hover:underline focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-on-surface sm:self-auto"
          >
            {dgettext("source", "Add a project manually")}
            <.dm_icon name="ui:arrow-right" class="h-4 w-4" aria-hidden="true" />
          </.link>
        </div>
      </div>

      <.form
        :if={@type}
        for={@form}
        id="source-form"
        phx-change="validate"
        phx-submit="save"
        phx-hook={@type.kind == "github_trending" && "TrendingInterval"}
        data-intervals={@type.kind == "github_trending" && @trending_intervals}
        class="max-w-lg space-y-3"
      >
        <.dm_input
          id="source-name"
          name="source[name]"
          label={dgettext("source", "Name")}
          value={@form[:name].value}
        />
        <.field_errors form={@form} field={:name} />

        <div :for={field <- @type.fields}>
          <.dm_select
            :if={field.type == :select}
            id={"config-#{field.name}"}
            name={"source[config][#{field.name}]"}
            label={field_label(field)}
            value={config_value(@form, field.name)}
            options={Enum.map(field.options, &{&1, option_label(field.name, &1)})}
          />
          <.config_autocomplete
            :if={field.type == :autocomplete}
            field={field}
            value={config_value(@form, field.name)}
          />
          <.dm_input
            :if={field.type not in [:select, :autocomplete]}
            id={"config-#{field.name}"}
            type={if field.type == :integer, do: "number", else: "text"}
            name={"source[config][#{field.name}]"}
            label={field_label(field)}
            value={config_value(@form, field.name)}
          />
        </div>
        <p :if={@type.kind == "rss"} class="text-sm text-on-surface-variant">
          {dgettext(
            "source",
            "Add the feed host and article hosts to WEB_CONTENT_HOSTS. Links on other hosts are saved without fetching their contents."
          )}
        </p>
        <p
          :if={@type.kind in ~w(github_repository github_organization)}
          id="github-access-note"
          class="text-sm text-on-surface-variant"
        >
          {dgettext(
            "source",
            "Public access skips discussions. Discussions require authenticated access and a GitHub token in Settings. Authenticated collection can archive private data visible to everyone with access to this knowledge base."
          )}
        </p>
        <p :if={@type.kind in ~w(gitlab_project gitlab_group)} class="text-sm text-on-surface-variant">
          {dgettext("source", "Use a public path on gitlab.com. Nested groups are supported.")}
        </p>
        <p :if={@type.kind == "go_module"} class="text-sm text-on-surface-variant">
          {dgettext("source", "The module path is sent to proxy.golang.org. Only enter public paths.")}
        </p>
        <.field_errors form={@form} field={:config} />

        <div
          :if={@type.kind == "wikipedia"}
          id="wikipedia-setup"
          class="space-y-3 text-sm text-on-surface-variant [overflow-wrap:anywhere]"
        >
          <p>
            {dgettext(
              "source",
              "One source manages the full English Wikipedia snapshot. Updates run on the second day of each month at 02:00 Shanghai time."
            )}
          </p>
          <p>
            {dgettext(
              "source",
              "Allow tens of gigabytes for each download and additional space for the database, search indexes and rollback copy."
            )}
          </p>
          <p>
            {dgettext(
              "source",
              "On the server, set WIKIMEDIA_ENTERPRISE_USERNAME and WIKIMEDIA_ENTERPRISE_PASSWORD for automatic updates or supply a valid WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN."
            )}
          </p>
          <.link class="text-primary hover:underline" navigate={~p"/knowledge/wikipedia"}>
            {dgettext("source", "View snapshot status")}
          </.link>
          <.field_errors form={@form} field={:kind} />
        </div>

        <.dm_input
          :if={@type.kind != "wikipedia"}
          id="source-interval"
          type="number"
          name="source[interval_minutes]"
          label={dgettext("source", "Collection interval (minutes)")}
          value={@form[:interval_minutes].value}
        />
        <.field_errors form={@form} field={:interval_minutes} />

        <.dm_btn type="submit" variant="primary" id="source-save">
          {dgettext("source", "Save")}
        </.dm_btn>
      </.form>
    </Layouts.app>
    """
  end
end
