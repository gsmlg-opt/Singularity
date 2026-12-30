defmodule SingularityWeb.NavigationTest do
  use SingularityWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  @top [
    {"/", "Overview"},
    {"/knowledge", "Knowledge"},
    {"/source/sources", "Source"},
    {"/system/accounts", "System"}
  ]

  @sections [
    {"/", "overview", "overview-home", [{"/", "Overview"}, {"/overview/activity", "Activity"}]},
    {"/knowledge", "knowledge", "knowledge-all",
     [
       {"/knowledge", "All knowledge"},
       {"/knowledge/projects", "Software projects"},
       {"/knowledge/software", "Software records"},
       {"/knowledge/wikipedia", "English Wikipedia"},
       {"/knowledge/ietf-rfcs", "IETF RFCs"},
       {"/knowledge/books", "Published books"},
       {"/knowledge/library", "Documents and articles"}
     ]},
    {"/source/sources", "source", "source-sources",
     [
       {"/source/sources", "Sources"},
       {"/source/manual", "Manual"},
       {"/source/runs", "Collection runs"}
     ]},
    {"/system/accounts", "system", "system-accounts",
     [
       {"/system/accounts", "Accounts"},
       {"/system/embeddings", "Embeddings"},
       {"/system/agents", "Agent access"},
       {"/system/appearance", "Appearance"},
       {"/system/status", "System status"}
     ]}
  ]

  test "the appbar has four sections, each with its own left menu", %{conn: conn} do
    for {path, section, active, items} <- @sections do
      {:ok, view, _html} = live(conn, path)

      assert has_element?(
               view,
               ".appbar-brand[href='/'] svg[data-icon='brand:singularity'][data-icon-variant='mono'][aria-hidden='true']"
             )

      refute has_element?(view, "svg[data-icon-missing], svg[data-icon-provider]")

      for {top_path, label} <- @top do
        assert has_element?(view, "header.appbar a[href='#{top_path}']", label)
      end

      assert has_element?(view, "#top-nav-#{section}[aria-current='page']")
      assert has_element?(view, "#section-menu-navigation[data-active-nav='#{active}']")

      for {item_path, label} <- items do
        assert has_element?(view, "#section-menu a[href='#{item_path}'][aria-label='#{label}']")
        assert has_element?(view, "#section-menu a[href='#{item_path}'] svg[data-icon^='ui:']")
      end
    end
  end
end
