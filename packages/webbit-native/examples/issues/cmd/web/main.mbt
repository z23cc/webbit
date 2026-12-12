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
/// Read the target issue `{id}` dynamically from the rendered `<form>` action
/// attribute (`/ui/issues/{id}/rename`) instead of hardcoding `"ISS-1"`.
extern "js" fn js_read_rename_target_id(selector : String) -> String =
  #| (selector) => {
  #|   try {
  #|     const g = typeof globalThis !== "undefined" ? globalThis : null;
  #|     const doc = g && g.document;
  #|     if (!doc || typeof doc.querySelector !== "function") return "";
  #|     const form = doc.querySelector(selector);
  #|     if (!form) return "";
  #|     const action =
  #|       typeof form.getAttribute === "function"
  #|         ? form.getAttribute("action")
  #|         : form.action;
  #|     if (typeof action !== "string") return "";
  #|     const m = action.match(/^\/ui\/issues\/([^/?#]+)\/rename$/);
  #|     if (!m || !m[1]) return "";
  #|     return decodeURIComponent(m[1]);
  #|   } catch (_e) {
  #|     return "";
  #|   }
  #| }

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

  let rename_selector = "form[data-webbit-op='issues_rename']"
  let rename_id = js_read_rename_target_id(rename_selector)
  if rename_id != "" {
    if @browser.attach_declarative_form(
        registry,
        rename_selector,
        @api.rename_issue_spec(),
        fetcher as &@browser.FetchHost,
        path_params=Map([("id", rename_id)]),
        enhance_human_submit=false,
      )
      is Ok(_) {
      attached += 1
    }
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
