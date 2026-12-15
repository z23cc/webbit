///|
pub fn page_url(query : String, selected? : String) -> String {
  let parts = []
  if query != "" {
    parts.push(query)
  }
  if selected is Some(id) {
    parts.push(@wb.encode_form_pairs([("selected", id)]))
  }
  if parts.is_empty() {
    "/"
  } else {
    "/?" + parts.join("&")
  }
}

///|
/// The replay key of one rendered form, never of `(id, revision)`: two
/// submissions standing at the same revision are two independent writes, and
/// sharing one key makes the second collide with the first instead of being
/// judged on its own expected revision.
pub fn rename_key(nonce : String) -> String {
  "issues-rename-\{nonce}"
}

///|
/// A rename form carries its expected revision and its own replay nonce in the
/// action query, so neither a person nor an agent can edit or drop them.
pub fn rename_action(
  id : String,
  revision : Int32,
  query : String,
  nonce~ : String,
) -> String {
  let suffix = if query == "" { "" } else { "&" + query }
  "/ui/issues/\{id}/rename?revision=\{revision}&key=\{nonce}\{suffix}"
}

///|
/// Accept only the nonce alphabet this workbench mints, so a hostile query
/// cannot smuggle separators or whitespace into a replay key.
pub fn is_form_nonce(raw : String) -> Bool {
  if raw == "" || raw.length() > 64 {
    return false
  }
  for ch in raw {
    if !(ch is ('0'..<='9' | 'a'..<='z' | 'A'..<='Z' | '-')) {
      return false
    }
  }
  true
}

///|
pub fn selection_fault() -> @wb.Fault {
  @wb.Fault::validation(
    [],
    code="issues.invalid_selection",
    message="Select one issue from the current results.",
  )
}

///|
pub fn lookup(items : Array[@api.IssueView], id : String) -> @api.IssueView? {
  for item in items {
    if item.id == id {
      return Some(item)
    }
  }
  None
}

///|
pub fn render_list(
  items : Array[@api.IssueView],
  query : String,
  selected : String?,
) -> @wb.Html {
  let list_items : Array[@wb.Html] = []
  for item in items {
    let status = match item.status {
      Open => "open"
      Closed => "closed"
    }
    let active = selected == Some(item.id)
    let control = if active {
      @wb.el("strong", attrs=[("aria-current", "true")], children=[
        @wb.text("Selected " + item.id),
      ])
    } else {
      @wb.el("a", attrs=[("href", page_url(query, selected=item.id))], children=[
        @wb.text("Select " + item.id),
      ])
    }
    list_items.push(
      @wb.el("li", attrs=[("data-issue-id", item.id)], children=[
        @wb.el("strong", children=[@wb.text("\{item.id}: \{item.title}")]),
        @wb.text(" [\{status}] · revision \{item.revision} · "),
        control,
      ]),
    )
  }
  @wb.el("section", children=[
    @wb.el("h2", children=[@wb.text("Issues (\{items.length()})")]),
    if items.is_empty() {
      @wb.el("p", children=[@wb.text("No issues to display.")])
    } else {
      @wb.el("ul", children=list_items)
    },
  ])
}

///|
pub fn render_results(
  items : Array[@api.IssueView],
  query : String,
  selected : String?,
  csrf_opt : String?,
  form_nonce~ : String,
  rename_values~ : Map[String, Array[String]] = Map([]),
  rename_fault? : @wb.Fault,
  rename_revision? : Int32,
) -> @wb.Html {
  let sections = [render_list(items, query, selected)]
  if selected is Some(focus_id) && lookup(items, focus_id) is Some(item) {
    let focus_title = item.title
    // A redrawn draft keeps the revision it was written against. Adopting the
    // stored one would let the correction silently overwrite whoever moved the
    // issue on while this draft was being fixed.
    let revision = rename_revision.unwrap_or(item.revision)
    let action = rename_action(focus_id, revision, query, nonce=form_nonce)
    let spec = @api.rename_issue_spec()
    // The revision rides in the action query, so the form shows no control for
    // it and an agent cannot bind one.
    let hidden : Set[String] = Set(["expected_revision"])
    let render_rename = fn(values, draft, replacing) {
      @wb.render_op_form(
        spec,
        action~,
        values~,
        draft~,
        fault?=rename_fault,
        csrf_token?=csrf_opt,
        submit_label=if replacing {
          "Replace title of \{focus_id}"
        } else {
          "Rename \{focus_id}"
        },
        id_prefix="rename",
        skip_fields=hidden,
      )
    }
    // The stored title determines whether replacement is needed, even on a failed draft.
    let initial = render_rename(Map([("title", [focus_title])]), false, false)
    let replace_title = match initial {
      Err(f) => f.code == "form.lossy_prefill" && f.pointer == Some("/title")
      Ok(_) => false
    }
    let rendered = if rename_fault is Some(_) {
      render_rename(rename_values, true, replace_title)
    } else if replace_title {
      render_rename(Map([]), false, true)
    } else {
      initial
    }
    let rename_form = match rendered {
      Ok(h) => h
      Err(f) =>
        @wb.el("p", attrs=[("role", "alert")], children=[@wb.text(f.message)])
    }
    let rename_children : Array[@wb.Html] = [
      @wb.el("h2", children=[@wb.text("Rename Issue (\{focus_id})")]),
    ]
    if replace_title {
      rename_children.push(
        @wb.el("p", attrs=[("class", "webbit-replace-note")], children=[
          @wb.text(
            "This form cannot save the stored title unchanged. Type a replacement title, or abandon to keep it unchanged.",
          ),
        ]),
      )
      rename_children.push(
        @wb.el(
          "pre",
          attrs=[
            ("class", "webbit-original-value"),
            ("data-original-for", "title"),
          ],
          children=[@wb.text(focus_title)],
        ),
      )
    }
    rename_children.push(rename_form)
    if replace_title {
      rename_children.push(
        @wb.el("p", children=[
          @wb.el(
            "a",
            attrs=[("href", "/"), ("class", "webbit-abandon-replace")],
            children=[@wb.text("Abandon replacement")],
          ),
        ]),
      )
    }
    sections.push(@wb.el("section", children=rename_children))
  }

  @wb.fragment(sections)
}
