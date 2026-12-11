///|
priv struct UiSummaryOut {
  attached_forms : Int32
  webmcp_available : Bool
}

///|
fn ui_summary_schema() -> @schema.Schema[UiSummaryOut] {
  @schema.object(desc="Current browser workbench state", b => {
    let attached_forms = b.req(
      "attached_forms",
      @schema.int(min=0),
      s => s.attached_forms,
      desc="Number of progressively enhanced forms mounted",
    )
    let webmcp_available = b.req(
      "webmcp_available",
      @schema.boolean(),
      s => s.webmcp_available,
      desc="Whether document.modelContext is available in this browser",
    )
    r => {
      attached_forms: r.get(attached_forms),
      webmcp_available: r.get(webmcp_available),
    }
  })
}

///|
fn main {
  let host = @browser.BrowserModelContextHost::new()
  let registry = @browser.WebMcpRegistry::new(
    host as &@browser.ModelContextHost,
  )
  let fetcher = @browser.BrowserFetchHost::new()
  let mut attached = 0

  if @browser.attach_declarative_form(
      registry,
      "form[data-webbit-op='issues_list']",
      @api.list_issues_spec(),
      fetcher as &@browser.FetchHost,
      enhance_human_submit=false,
    )
    is Ok(_) {
    attached += 1
  }

  if @browser.attach_declarative_form(
      registry,
      "form[data-webbit-op='issues_rename']",
      @api.rename_issue_spec(),
      fetcher as &@browser.FetchHost,
      path_params=Map([("id", "ISS-1")]),
      enhance_human_submit=false,
    )
    is Ok(_) {
    attached += 1
  }

  if registry.is_available() {
    let _ = registry.register_client_tool(
      name="issues_ui_summary",
      description="Inspect active browser workbench forms and WebMCP availability",
      input=@schema.empty_object(),
      output=ui_summary_schema(),
      read_only=true,
      _ => Ok({ attached_forms: attached, webmcp_available: true, }),
    )
  }
}
