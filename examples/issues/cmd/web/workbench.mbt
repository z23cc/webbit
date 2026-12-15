///|
priv struct Workbench {
  registry : @browser.WebMcpRegistry
  fetcher : &@browser.FetchHost
  csrf : String?
  mut items : Array[@api.IssueView]
  mut query : String
  mut selected : @api.IssueView?
  /// The revision the attached editor submits against. It stays at the
  /// revision the draft was started from while that draft is unsaved, even
  /// after a newer revision arrives, so a stale draft is rejected with
  /// `409 revision_conflict` instead of silently overwriting the newer title.
  mut pinned_revision : Int32?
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
  #|   // Every re-render pins the editor to the revision it just drew, so any
  #|   // frozen pin and its notice are gone with the node that carried them.
  #|   root.removeAttribute("data-pinned-revision");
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
  self.pinned_revision = selected.map(item => item.revision)
  let id = selected.map(item => item.id)
  let body = match notice {
    Some(message) => @wb.el("section", children=[message])
    None =>
      @ui.render_results(
        self.items,
        self.query,
        id,
        self.csrf,
        form_nonce=new_form_nonce(),
      )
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
  let revision = self.pinned_revision.unwrap_or(item.revision)
  if @browser.attach_declarative_form(
      self.registry,
      "form[data-webbit-op='issues_rename']",
      @api.rename_issue_spec(),
      self.fetcher,
      path_params=Map([
        ("id", item.id),
        ("expected_revision", revision.to_string()),
      ]),
      csrf_token=() => self.csrf,
      // One key per submission: two submissions are two writes even when both
      // start from the same revision, and a shared key would make the second
      // collide with the first instead of being judged on its own revision.
      idempotency_key=() => Some(@ui.rename_key(new_form_nonce())),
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
    // An unsaved draft was written against the revision the editor is pinned
    // to. Advancing it here would submit that draft as if its author had read
    // `updated`, silently overwriting it, so the draft keeps its starting
    // revision and the next submit earns a 409 the person can act on.
    let pristine = self.selected.map(item => item.title).unwrap_or("")
    if self.draft_blocks_revision(updated, pristine) {
      self.selected = Some(updated)
      let pinned = self.pinned_revision.unwrap_or(updated.revision)
      announce_remote_update(
        pinned.to_string(),
        @wb.el(
          "p",
          attrs=[("role", "status"), ("class", "webbit-remote-update")],
          children=[
            @wb.text(
              "\{updated.id} is now revision \{updated.revision} ('\{updated.title}'). Your unsaved draft still targets revision \{pinned}; submit it to see the conflict, or reload to start from the newer title.",
            ),
          ],
        ).render(),
      )
      return
    }
    // Keep the editor node with its draft, focus and selection, but submit it
    // only against the new revision and key so it cannot replay this receipt.
    if self.rename is Some(handle) {
      handle.dispose()
      self.rename = None
    }
    self.selected = Some(updated)
    self.pinned_revision = Some(updated.revision)
    sync_rename_editor(
      @ui.rename_action(
        updated.id,
        updated.revision,
        self.query,
        nonce=new_form_nonce(),
      ),
      updated.title,
      "Rename \{updated.id}",
    )
    self.attach_rename()
  }
}

///|
/// Mint one replay nonce. `crypto.randomUUID` keeps two submissions, two tabs
/// and two writers from ever sharing a key.
extern "js" fn new_form_nonce() -> String =
  #| () => {
  #|   const uuid = globalThis.crypto?.randomUUID?.();
  #|   if (uuid) return uuid;
  #|   return `${Date.now().toString(36)}-${Math.floor(Math.random() * 2147483647).toString(36)}`;
  #| }

///|
/// The text the submit bridge would send for `title`, read exactly the way it
/// reads its fields, or `None` when this page has no rename editor.
extern "js" fn rename_draft_text() -> String? =
  #| () => {
  #|   const form = document.querySelector("form[data-webbit-op='issues_rename']");
  #|   if (!form) return null;
  #|   const input = form.elements?.namedItem?.("title");
  #|   if (input && typeof input.value === "string") return input.value;
  #|   if (Array.isArray(form.__webbitFields)) {
  #|     for (const entry of form.__webbitFields) {
  #|       if (String(entry[0]) === "title") return String(entry[1]);
  #|     }
  #|   }
  #|   return null;
  #| }

///|
/// What the service would store for this draft, decoded through the very schema
/// the submit path decodes, so `title`'s declared trim is applied once and here
/// too. `None` when the draft could not be stored as written.
fn settled_draft_title(id : String, revision : Int32, raw : String) -> String? {
  let spec = @api.rename_issue_spec()
  guard @wb.decode_form_input(
      [("title", raw)],
      spec.input.json_schema(),
      path_params=Map([("id", id), ("expected_revision", revision.to_string())]),
    )
    is Ok(json) else {
    return None
  }
  guard spec.input.decode(json) is Ok(input) else { return None }
  Some(input.title)
}

///|
/// Whether the editor holds a draft that must keep its pinned revision. A
/// receipt whose stored title is what this editor would submit is this
/// submission landing, not a remote write, even when the service trimmed it.
fn Workbench::draft_blocks_revision(
  self : Workbench,
  updated : @api.IssueView,
  pristine : String,
) -> Bool {
  guard rename_draft_text() is Some(raw) else { return false }
  if raw == pristine {
    return false
  }
  let pinned = self.pinned_revision.unwrap_or(updated.revision)
  guard settled_draft_title(updated.id, pinned, raw) is Some(settled) else {
    return true
  }
  settled != updated.title
}

///|
/// Tell the page the record moved on while keeping the editor node, its draft
/// and its frozen action untouched.
extern "js" fn announce_remote_update(
  pinned_revision : String,
  markup : String,
) -> Unit =
  #| (pinnedRevision, markup) => {
  #|   const root = document.querySelector("#issue-results");
  #|   if (!root) return;
  #|   root.setAttribute("data-pinned-revision", pinnedRevision);
  #|   const form = document.querySelector("form[data-webbit-op='issues_rename']");
  #|   if (!form) return;
  #|   const stale = form.parentElement?.querySelector?.(".webbit-remote-update");
  #|   if (stale) stale.remove();
  #|   form.insertAdjacentHTML?.("beforebegin", markup);
  #| }

///|
/// The only place a rename form's revision advances, so it is also the place
/// that makes the submittable text match the revision: a form standing at the
/// receipt's revision while its field still holds older text would submit that
/// older text as if its author had read the receipt.
extern "js" fn sync_rename_editor(
  action : String,
  title : String,
  label : String,
) -> Unit =
  #| (action, title, label) => {
  #|   const form = document.querySelector("form[data-webbit-op='issues_rename']");
  #|   if (!form) return;
  #|   form.setAttribute("action", action);
  #|   document.querySelector("#issue-results")?.removeAttribute("data-pinned-revision");
  #|   form.parentElement?.querySelector?.(".webbit-remote-update")?.remove();
  #|   const input = form.elements?.namedItem("title");
  #|   if (input) {
  #|     // Assigning value sets the dirty flag, so only defaultValue can refresh
  #|     // a pristine field; both must move for the text to be the receipt's.
  #|     if (input.value !== title) input.value = title;
  #|     input.defaultValue = title;
  #|   }
  #|   if (Array.isArray(form.__webbitFields)) {
  #|     for (const entry of form.__webbitFields) {
  #|       if (String(entry[0]) === "title") entry[1] = title;
  #|     }
  #|   }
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
