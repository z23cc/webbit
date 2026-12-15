///|
priv struct UiSummaryOut {
  attached_forms : Int32
  webmcp_available : Bool
  visible_ids : Array[String]
  selected_id : String?
  selected_revision : Int32?
  pinned_revision : Int32?
}

///|
fn ui_summary_schema() -> @schema.Schema[UiSummaryOut] {
  @schema.object(desc="Current browser workbench state", b => {
    let forms = b.req("attached_forms", @schema.int(min=0), s => {
      s.attached_forms
    })
    let available = b.req("webmcp_available", @schema.boolean(), s => {
      s.webmcp_available
    })
    let ids = b.req("visible_ids", @schema.array(@schema.string()), s => {
      s.visible_ids
    })
    let id = b.req("selected_id", @schema.nullable(@schema.string()), s => {
      s.selected_id
    })
    let revision = b.req("selected_revision", @schema.nullable(@schema.int()), s => {
      s.selected_revision
    })
    let pinned = b.req(
      "pinned_revision",
      @schema.nullable(@schema.int()),
      s => s.pinned_revision,
      desc="Revision the rename editor submits against, frozen while a draft is unsaved",
    )
    r => {
      attached_forms: r.get(forms),
      webmcp_available: r.get(available),
      visible_ids: r.get(ids),
      selected_id: r.get(id),
      selected_revision: r.get(revision),
      pinned_revision: r.get(pinned),
    }
  })
}

///|
fn selection_schema() -> @schema.Schema[String] {
  @schema.object(b => {
    let id = b.req(
      "id",
      @schema.string(min_len=1),
      id => id,
      desc="ID in the latest issue list",
    )
    r => r.get(id)
  })
}

///|
extern "js" fn initial_attr(name : String) -> String =
  #| name => globalThis.document?.querySelector?.("#issue-results")?.getAttribute(name) ?? ""

///|
/// The revision the server-rendered rename form was drawn against, when it is
/// older than the issue beside it (a redrawn draft keeps its starting revision).
fn rendered_pinned_revision() -> Int32? {
  let raw = initial_attr("data-pinned-revision")
  let revision = @string.parse_int(raw) catch { _ => return None }
  if revision > 0 && revision.to_string() == raw {
    Some(revision)
  } else {
    None
  }
}

///|
fn start() -> Unit {
  let json = @json.parse(initial_attr("data-items")) catch { _ => return }
  guard @api.list_issues_output_schema().decode(json) is Ok(out) else { return }
  let registry = @browser.WebMcpRegistry::new(
    @browser.BrowserModelContextHost::new() as &@browser.ModelContextHost,
  )
  let selected = @ui.lookup(out.items, initial_attr("data-selected"))
  let state : Workbench = {
    registry,
    fetcher: @browser.BrowserFetchHost::new() as &@browser.FetchHost,
    csrf: match initial_attr("data-csrf") {
      "" => None
      token => Some(token)
    },
    items: out.items,
    query: initial_attr("data-query"),
    selected,
    // A server-rendered page may carry a form that was redrawn against an older
    // revision than the list now shows. Hydration must submit against the form
    // on the page, not against the newer value beside it.
    pinned_revision: match selected {
      Some(item) => Some(rendered_pinned_revision().unwrap_or(item.revision))
      None => None
    },
    rename: None,
    search: 0,
    obsolete: false,
    pending_updates: None,
  }
  guard @browser.attach_declarative_form(
      registry,
      "form[data-webbit-op='issues_list']",
      @api.list_issues_spec(),
      state as &@browser.FetchHost,
      enhance_human_submit=false,
      on_result=result => state.finish_search(result),
    )
    is Ok(_) else {
    return
  }
  state.attach_rename()
  if registry.is_available() {
    let _ = registry.register_client_tool(
      name="issues_select",
      description="Select a visible issue by ID for issues_rename. Run issues_list again to clear the selection.",
      input=selection_schema(),
      read_only=false,
      output=@api.issue_view_schema(),
      id => {
        let item = @ui.lookup(state.items, id)
        if item != state.selected {
          state.show(item)
        } else if item is Some(_) {
          update_location(@ui.page_url(state.query, selected=id))
        }
        match item {
          Some(issue) => Ok(issue)
          None => Err(@ui.selection_fault())
        }
      },
    )
    let _ = registry.register_client_tool(
      name="issues_ui_summary",
      description="Inspect visible issue IDs and the selected rename target and revision",
      input=@schema.empty_object(),
      output=ui_summary_schema(),
      read_only=true,
      _ => {
        Ok({
          attached_forms: if state.rename is Some(_) {
            2
          } else {
            1
          },
          webmcp_available: true,
          visible_ids: state.items.map(i => i.id),
          selected_id: state.selected.map(i => i.id),
          selected_revision: state.selected.map(i => i.revision),
          pinned_revision: state.pinned_revision,
        })
      },
    )
  }
}

///|
fn main {
  start()
}
