defmodule SingularityWeb.KnowledgeLive.Excerpt do
  use SingularityWeb, :live_view

  import SingularityWeb.ItemComponents, only: [item_path: 1]
  alias Singularity.Knowledge

  def path(citation) do
    query = Map.take(citation, [:revision, :section, :offset, :limit, :sha256])
    ~p"/knowledge/items/#{citation.id}/excerpt?#{query}"
  end

  def character_range(citation) do
    dgettext("knowledge", "Characters %{first}–%{last}",
      first: citation.offset + 1,
      last: citation.offset + citation.limit
    )
  end

  @impl true
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: dgettext("knowledge", "Excerpt"))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Unlike an initial API read, every link must pin an explicit section and revision.
    with true <- map_size(params) == 6,
         true <- Enum.all?(~w(id revision section offset limit sha256), &is_binary(params[&1])),
         true <- params["section"] != "auto",
         {:ok, excerpt} <- Knowledge.agent_read(params) do
      size = String.to_integer(params["limit"])
      citation = excerpt.citation

      previous =
        if citation.offset > 0 do
          count = min(citation.offset, size)
          path(%{citation | offset: citation.offset - count, limit: count})
        end

      following =
        if excerpt.next_offset do
          path(%{citation | offset: excerpt.next_offset, limit: size})
        end

      {:noreply,
       assign(socket, excerpt: excerpt, previous: previous, following: following, error: nil)}
    else
      {:error, :citation_changed} ->
        {:noreply,
         unavailable(socket, dgettext("knowledge", "The text no longer matches this citation."))}

      _ ->
        {:noreply,
         unavailable(
           socket,
           dgettext(
             "knowledge",
             "This excerpt is unavailable. Check the citation or search again."
           )
         )}
    end
  end

  defp unavailable(socket, message) do
    assign(socket, excerpt: nil, previous: nil, following: nil, error: message)
  end

  defp source_path(%{kind: "ietf_rfc", metadata: %{"number" => n}} = item)
       when is_integer(n) or is_binary(n) do
    if Regex.match?(~r/\A[0-9]+\z/, to_string(n)) do
      item_path(Map.put(item, :external_id, "rfc#{n}"))
    else
      ~p"/knowledge/items/#{item.id}/history"
    end
  end

  defp source_path(item), do: item_path(item) || ~p"/knowledge/items/#{item.id}/history"

  defp section(:title), do: dgettext("knowledge", "Title")
  defp section(:summary), do: dgettext("knowledge", "Summary")
  defp section(:content), do: dgettext("knowledge", "Full text")
  defp section(:instruction), do: dgettext("knowledge", "Instruction")
  defp section(:readme), do: dgettext("knowledge", "README")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} socket={@socket} section={:knowledge} active="knowledge-all">
      <div class="mx-auto w-full max-w-3xl space-y-6">
        <div :if={@error} class="space-y-3">
          <h1 class="text-2xl font-bold">{@page_title}</h1>
          <p id="excerpt-error" role="alert" class="text-error">{@error}</p>
          <.link navigate={~p"/knowledge"} class="text-primary hover:underline">
            {dgettext("knowledge", "Search knowledge")}
          </.link>
        </div>

        <article :if={@excerpt} class="space-y-6">
          <header class="space-y-2">
            <h1 class="text-2xl font-bold [overflow-wrap:anywhere]">{@excerpt.title}</h1>
            <p id="excerpt-location" class="flex flex-wrap gap-x-3 text-sm text-on-surface-variant">
              <span>{dgettext("knowledge", "Version %{revision}", revision: @excerpt.revision)}</span>
              <span>{section(@excerpt.citation.section)}</span>
              <span>{character_range(@excerpt.citation)}</span>
            </p>
            <.link
              id="excerpt-source"
              navigate={source_path(@excerpt)}
              class="text-primary hover:underline"
            >
              {dgettext("knowledge", "View current item")}
            </.link>
          </header>

          <p
            id="excerpt-text"
            class="whitespace-pre-wrap text-base leading-relaxed [overflow-wrap:anywhere]"
          >
            {@excerpt.text}
          </p>

          <nav
            :if={@previous || @following}
            class="flex flex-wrap gap-4"
            aria-label={dgettext("knowledge", "Pagination")}
          >
            <.link
              :if={@previous}
              id="excerpt-previous"
              patch={@previous}
              class="text-primary hover:underline"
            >
              {dgettext("knowledge", "Previous excerpt")}
            </.link>
            <.link
              :if={@following}
              id="excerpt-next"
              patch={@following}
              class="ms-auto text-primary hover:underline"
            >
              {dgettext("knowledge", "Next excerpt")}
            </.link>
          </nav>

          <.dm_card>
            <h2 class="text-lg font-semibold">{dgettext("knowledge", "Citation")}</h2>
            <code id="excerpt-citation" class="block select-all break-all text-sm">{Jason.encode!(
              @excerpt.citation
            )}</code>
          </.dm_card>
        </article>
      </div>
    </Layouts.app>
    """
  end
end
