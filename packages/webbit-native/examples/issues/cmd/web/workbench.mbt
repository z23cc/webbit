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
  mut view : Int32
}

///|
/// Only accepts the escaped result of the shared MoonBit HTML renderer.
extern "js" fn replace_results(
  markup : String,
  url : String,
  selected : String,
  items : String,
  query : String,
) -> Unit =
  #| (markup, url, selected, items, query) => {
  #|   const root = document.querySelector("#issue-results");
  #|   root.innerHTML = markup;
  #|   root.setAttribute("data-items", items);
  #|   root.setAttribute("data-query", query);
  #|   if (selected) root.setAttribute("data-selected", selected);
  #|   else root.removeAttribute("data-selected");
  #|   history.replaceState(null, "", url);
  #| }

///|
fn Workbench::show(self : Workbench, selected : @api.IssueView?) -> Unit {
  self.view += 1
  if self.rename is Some(handle) {
    handle.dispose()
    self.rename = None
  }
  self.selected = selected
  let id = selected.map(item => item.id)
  replace_results(
    @ui.render_results(self.items, self.query, id, self.csrf).render(),
    @ui.page_url(self.query, selected?=id),
    id.unwrap_or(""),
    @api.list_issues_output_schema().encode({ items: self.items, }).stringify(),
    self.query,
  )
  self.attach_rename()
}

///|
fn Workbench::attach_rename(self : Workbench) -> Unit {
  guard self.selected is Some(item) else { return }
  let view = self.view
  let key = @ui.rename_key(item.id, item.revision)
  if @browser.attach_declarative_form(
      self.registry,
      "form[data-webbit-op='issues_rename']",
      @api.rename_issue_spec(),
      self.fetcher,
      path_params=Map([("id", item.id)]),
      csrf_token=() => self.csrf,
      idempotency_key=() => Some(key),
      enhance_human_submit=false,
      on_result=result => {
        if self.view == view && result is Ok(updated) && updated.id == item.id {
          self.items = self.items.map(i => {
            if i.id == updated.id {
              updated
            } else {
              i
            }
          })
          self.show(Some(updated))
        }
      },
    )
    is Ok(handle) {
    self.rename = Some(handle)
  }
}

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
  self.query = match url.find("?") {
    Some(i) => url[i + 1:].to_owned()
    None => ""
  }
  self.items = []
  self.show(None)
  self.fetcher.fetch_json(verb, url, headers, body, result => {
    self.obsolete = search != self.search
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
  self.items = match result {
    Ok(out) => out.items
    Err(_) => []
  }
  self.show(None)
}
