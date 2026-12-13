///|
priv struct Workbench {
  registry : @browser.WebMcpRegistry
  fetcher : &@browser.FetchHost
  csrf : String?
  mut items : Array[@api.IssueView]
  mut query : String
  mut selected : @api.IssueView?
  mut rename : @browser.ToolHandle?
  mut search : Int32
  mut obsolete : Bool
  mut pending_updates : Map[String, @api.IssueView]?
}

///|
/// Only accepts the escaped result of the shared MoonBit HTML renderer.
extern "js" fn replace_results(
  markup : String,
  selected : String,
  items : String,
  query : String,
) -> Unit =
  #| (markup, selected, items, query) => {
  #|   const root = document.querySelector("#issue-results");
  #|   root.innerHTML = markup;
  #|   root.setAttribute("data-items", items);
  #|   root.setAttribute("data-query", query);
  #|   if (selected) root.setAttribute("data-selected", selected);
  #|   else root.removeAttribute("data-selected");
  #| }

///|
extern "js" fn update_location(url : String) -> Unit =
  #| url => history.replaceState(null, "", url)

///|
fn Workbench::show(
  self : Workbench,
  selected : @api.IssueView?,
  notice? : @wb.Html,
) -> Unit {
  if self.rename is Some(handle) {
    handle.dispose()
    self.rename = None
  }
  self.selected = selected
  let id = selected.map(item => item.id)
  let body = match notice {
    Some(message) => @wb.el("section", children=[message])
    None => @ui.render_results(self.items, self.query, id, self.csrf)
  }
  replace_results(
    body.render(),
    id.unwrap_or(""),
    @api.list_issues_output_schema().encode({ items: self.items, }).stringify(),
    self.query,
  )
  self.attach_rename()
  update_location(@ui.page_url(self.query, selected?=id))
}

///|
fn Workbench::attach_rename(self : Workbench) -> Unit {
  guard self.selected is Some(item) else { return }
  let key = @ui.rename_key(item.id, item.revision)
  if @browser.attach_declarative_form(
      self.registry,
      "form[data-webbit-op='issues_rename']",
      @api.rename_issue_spec(),
      self.fetcher,
      path_params=Map([
        ("id", item.id),
        ("expected_revision", item.revision.to_string()),
      ]),
      csrf_token=() => self.csrf,
      idempotency_key=() => Some(key),
      enhance_human_submit=false,
      on_result=result => {
        if result is Ok(updated) && updated.id == item.id {
          self.accept_rename(updated)
        }
      },
    )
    is Ok(handle) {
    self.rename = Some(handle)
  }
}

///|
/// Keep the current editor node, its draft and focus when a different issue changes.
extern "js" fn replace_list(markup : String, items : String) -> Unit =
  #| (markup, items) => {
  #|   const root = document.querySelector("#issue-results");
  #|   root.firstElementChild.outerHTML = markup;
  #|   root.setAttribute("data-items", items);
  #| }

///|
fn Workbench::accept_rename(self : Workbench, updated : @api.IssueView) -> Unit {
  // Search and PATCH can cross in flight. Never let an older list snapshot
  // replace a receipt, or let a receipt add an ID outside the current filter.
  if self.pending_updates is Some(updates) {
    if updates.get(updated.id) is Some(newer) &&
      newer.revision >= updated.revision {
      return
    }
    updates[updated.id] = updated
    return
  }
  guard @ui.lookup(self.items, updated.id) is Some(current) &&
    current.revision < updated.revision else {
    return
  }
  self.items = self.items.map(i => if i.id == updated.id { updated } else { i })
  let selected = self.selected.map(i => i.id)
  replace_list(
    @ui.render_list(self.items, self.query, selected).render(),
    @api.list_issues_output_schema().encode({ items: self.items, }).stringify(),
  )
  if selected == Some(updated.id) {
    // Keep the editor node with its draft, focus and selection, but submit it
    // only against the new revision and key so it cannot replay this receipt.
    if self.rename is Some(handle) {
      handle.dispose()
      self.rename = None
    }
    self.selected = Some(updated)
    sync_rename_editor(
      @ui.rename_action(updated.id, updated.revision, self.query),
      updated.title,
      "Rename \{updated.id}",
    )
    self.attach_rename()
  }
}

///|
extern "js" fn sync_rename_editor(
  action : String,
  title : String,
  label : String,
) -> Unit =
  #| (action, title, label) => {
  #|   const form = document.querySelector("form[data-webbit-op='issues_rename']");
  #|   if (!form) return;
  #|   form.setAttribute("action", action);
  #|   // defaultValue refreshes a pristine field without overwriting a dirty one.
  #|   const input = form.elements?.namedItem("title");
  #|   if (input) input.defaultValue = title;
  #|   const editor = form.parentElement;
  #|   const note = editor?.querySelector(".webbit-replace-note");
  #|   if (!note) return;
  #|   note.remove();
  #|   editor.querySelector(".webbit-original-value")?.remove();
  #|   editor.querySelector(".webbit-abandon-replace")?.parentElement?.remove();
  #|   form.querySelector("button[type=submit]").textContent = label;
  #| }

///|
/// Retire the previous form before the list request can suspend. Each agent
/// still receives its own response, but only the newest search owns the page.
impl @browser.FetchHost for Workbench with fn fetch_json(
  self,
  verb,
  url,
  headers,
  body,
  done,
) {
  self.search += 1
  let search = self.search
  let query = match url.find("?") {
    Some(i) => url[i + 1:].to_owned()
    None => ""
  }
  self.query = ""
  self.items = []
  self.pending_updates = Some(Map([]))
  self.show(
    None,
    notice=@wb.el("p", attrs=[("role", "status")], children=[
      @wb.text("Searching issues…"),
    ]),
  )
  self.fetcher.fetch_json(verb, url, headers, body, result => {
    self.obsolete = search != self.search
    if !self.obsolete {
      self.query = query
    }
    defer {
      self.obsolete = false
    }
    done(result)
  })
}

///|
fn Workbench::finish_search(
  self : Workbench,
  result : Result[@api.ListIssuesOutput, @wb.Fault],
) -> Unit {
  if self.obsolete {
    return
  }
  self.search += 1
  let updates = self.pending_updates
  self.pending_updates = None
  match result {
    Ok(out) => {
      self.items = out.items.map(item => {
        if updates is Some(receipts) &&
          receipts.get(item.id) is Some(saved) &&
          saved.revision > item.revision {
          saved
        } else {
          item
        }
      })
      self.show(None)
    }
    Err(_) => {
      self.items = []
      self.show(
        None,
        notice=@wb.el("p", attrs=[("role", "alert")], children=[
          @wb.text("Search failed. Check the message above and try again."),
        ]),
      )
    }
  }
}
