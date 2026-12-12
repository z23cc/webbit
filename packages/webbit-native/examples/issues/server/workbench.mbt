///|
/// Separate opaque CSRF tokens associated with demo sessions so raw `Cookie`
/// credentials (`HttpOnly`) are NEVER embedded in HTML forms or DOM attributes.
const DEMO_EDITOR_CSRF : String = "wb-csrf-editor-9f4c2a1b"

///|
const DEMO_LOGIN_CSRF : String = "wb-csrf-demo-login-3a7e"

///|
fn workbench_csrf_for(req : @wb.HttpRequest) -> String? {
  match extract_cookie_value(req.headers_all("cookie"), "sid") {
    Some("editor-cookie") => Some(DEMO_EDITOR_CSRF)
    _ => None
  }
}

///|
fn verify_workbench_csrf(
  id : @wb.Identity?,
  req : @wb.HttpRequest,
  token : String,
) -> Bool {
  match (id, workbench_csrf_for(req)) {
    (Some(_), Some(expected)) => token == expected
    _ => false
  }
}

///|
fn render_public_shell(has_web_asset : Bool) -> @wb.Html {
  let head_extra : Array[@wb.Html] = []
  if has_web_asset {
    head_extra.push(
      @wb.raw_trusted(
        "<script type=\"module\" src=\"/assets/web.js\"></script>",
      ),
    )
  }
  let login_form = @wb.el(
    "form",
    attrs=[("method", "post"), ("action", "/ui/demo-login")],
    children=[
      @wb.el("input", attrs=[
        ("type", "hidden"),
        ("name", "_csrf"),
        ("value", DEMO_LOGIN_CSRF),
      ]),
      @wb.el("button", attrs=[("type", "submit")], children=[
        @wb.text("Sign in as Demo Editor (human-carol)"),
      ]),
    ],
  )
  let body = @wb.el("main", children=[
    @wb.el("header", children=[
      @wb.el("h1", children=[@wb.text("Webbit Issues Workbench")]),
      @wb.el("p", children=[
        @wb.text(
          "Sign in to inspect issues and use zero-JS + W3C WebMCP declarative forms.",
        ),
      ]),
    ]),
    @wb.el("section", children=[
      @wb.el("h2", children=[@wb.text("Demo Session Sign In")]),
      login_form,
    ]),
    @wb.el("section", children=[
      @wb.el("h2", children=[@wb.text("Agent Discovery")]),
      @wb.el("ul", children=[
        @wb.el("li", children=[
          @wb.el("a", attrs=[("href", "/llms.txt")], children=[
            @wb.text("/llms.txt"),
          ]),
        ]),
        @wb.el("li", children=[
          @wb.el("a", attrs=[("href", "/openapi.json")], children=[
            @wb.text("/openapi.json"),
          ]),
        ]),
      ]),
    ]),
  ])
  @wb.render_document(title="Webbit Issues Workbench", body, head_extra~)
}

///|
fn render_workbench_page(
  items : Array[@api.IssueView],
  csrf_opt : String?,
  has_web_asset : Bool,
  filter_values~ : Map[String, Array[String]] = Map([]),
  filter_fault? : @wb.Fault,
  create_values~ : Map[String, Array[String]] = Map([]),
  create_fault? : @wb.Fault,
  rename_target_id? : String,
  rename_values~ : Map[String, Array[String]] = Map([]),
  rename_fault? : @wb.Fault,
) -> @wb.Html {
  let head_extra : Array[@wb.Html] = []
  if has_web_asset {
    head_extra.push(
      @wb.raw_trusted(
        "<script type=\"module\" src=\"/assets/web.js\"></script>",
      ),
    )
  }

  let sections : Array[@wb.Html] = []
  sections.push(
    @wb.el("header", children=[
      @wb.el("h1", children=[@wb.text("Webbit Issues Workbench")]),
      @wb.el("p", children=[
        @wb.text(
          "Zero-JS SSR + W3C WebMCP declarative/imperative projection over one shared OpSpec.",
        ),
      ]),
    ]),
  )

  // 1. ReadOnly declarative WebMCP filter form (`toolname="issues_list" toolautosubmit`)
  let filter_form = match
    @wb.render_op_form(
      @api.list_issues_spec(),
      action="/",
      verb=Get,
      values=filter_values,
      draft=!filter_values.is_empty(),
      fault?=filter_fault,
      submit_label="Filter Issues",
      id_prefix="filter",
    ) {
    Ok(h) => h
    Err(f) =>
      @wb.el("p", attrs=[("role", "alert")], children=[@wb.text(f.message)])
  }
  sections.push(
    @wb.el("section", children=[
      @wb.el("h2", children=[@wb.text("Search Issues")]),
      filter_form,
    ]),
  )

  // 2. Issue list + single declarative WebMCP rename form for the selected/first issue
  //    (guarantees strictly unique `toolname="issues_rename"` per HTML document).
  let list_items : Array[@wb.Html] = []
  for item in items {
    let status_str = match item.status {
      Open => "open"
      Closed => "closed"
    }
    list_items.push(
      @wb.el("li", attrs=[("data-issue-id", item.id)], children=[
        @wb.el("strong", children=[@wb.text("\{item.id}: \{item.title}")]),
        @wb.text(" [\{status_str}]"),
      ]),
    )
  }
  sections.push(
    @wb.el("section", children=[
      @wb.el("h2", children=[@wb.text("Issues (\{items.length()})")]),
      @wb.el("ul", children=list_items),
    ]),
  )

  let rename_focus_id : String? = match rename_target_id {
    Some(id) => Some(id)
    None => if items.length() > 0 { Some(items[0].id) } else { None }
  }
  if rename_focus_id is Some(focus_id) {
    let mut focus_title = ""
    for item in items {
      if item.id == focus_id {
        focus_title = item.title
      }
    }
    let action = "/ui/issues/\{focus_id}/rename"
    let spec = @api.rename_issue_spec()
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
      )
    }
    // The stored title determines whether replacement is needed, even on a failed draft.
    let initial = render_rename(Map([("title", [focus_title])]), false, false)
    let replace_title = match initial {
      Err(f) => f.code == "form.lossy_prefill" && f.pointer == Some("/title")
      Ok(_) => false
    }
    let rendered = if rename_target_id == Some(focus_id) {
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

  // 3. Zero-JS Create Issue form (carries secret `audit_token` password input -> intentionally non-WebMCP)
  let create_form = match
    @wb.render_op_form(
      @api.create_issue_spec(),
      action="/ui/issues/create",
      values=create_values,
      draft=create_fault is Some(_),
      fault?=create_fault,
      csrf_token?=csrf_opt,
      submit_label="Create Issue",
      id_prefix="create",
    ) {
    Ok(h) => h
    Err(f) =>
      @wb.el("p", attrs=[("role", "alert")], children=[@wb.text(f.message)])
  }
  sections.push(
    @wb.el("section", children=[
      @wb.el("h2", children=[@wb.text("Create Issue (Zero-JS Form)")]),
      create_form,
    ]),
  )

  @wb.render_document(
    title="Webbit Issues Workbench",
    @wb.el("main", children=sections),
    head_extra~,
  )
}

///|
async fn load_authorized_issues(
  app : @wb.App[IssueService],
  svc : IssueService,
  principal : @wb.Principal?,
  deps : @wb.RuntimeDeps,
  focus_id? : String,
) -> Array[@api.IssueView] {
  match
    app.call(
      @api.list_issues_spec(),
      svc,
      { status: None, tags: [], limit: 50, },
      principal?,
      deps~,
    ) {
    Ok(out) =>
      // A filtered selection can be beyond the first unfiltered page. Only
      // look it up after the app has granted this principal issue-list access.
      if focus_id is Some(id) &&
        !out.items.iter().any(item => item.id == id) &&
        svc.issues.get(id) is Some(item) {
        [..out.items, item]
      } else {
        out.items
      }
    Err(_) => []
  }
}

///|
/// Register the Phase 2 SSR + WebMCP Issues Workbench routes (`GET /`,
/// `POST /ui/demo-login`, `POST /ui/issues/create`, `POST /ui/issues/{id}/rename`,
/// and optional `GET /assets/web.js`) onto `router` without polluting `/mcp` or
/// `/openapi.json`.
///
/// Authorization & privacy invariants:
/// - Anonymous `GET /` serves only a public sign-in shell (zero private issues exposed).
/// - The issue list and any off-page replacement target require a successful `app.call(list_issues_spec)`.
/// - Invalid filter query parameters return `422 text/html` preserving submitted values.
/// - CSRF tokens are opaque session-associated strings, never embedding raw `Cookie` headers.
pub fn register_issues_workbench(
  router : @wb.Router[IssueService],
  app : @wb.App[IssueService],
  deps : @wb.RuntimeDeps,
  web_asset_js? : Bytes,
) -> Unit {
  let has_web_asset = web_asset_js is Some(_)

  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/",
      reason="SSR Issues Workbench (public sign-in shell for anonymous, authorized WebMCP workbench for signed-in callers)",
      access=Public,
      handler=async fn(svc, principal, req, _path_params) {
        match principal {
          None =>
            @wb.HttpResponse::html(
              200,
              render_public_shell(has_web_asset).render(),
              headers=[("vary", "Authorization, Cookie")],
            )
          Some(p) => {
            let private_headers : Array[(String, String)] = [
              ("cache-control", "private, no-store"),
              ("vary", "Authorization, Cookie"),
            ]
            let csrf_opt = workbench_csrf_for(req)
            let filter_values = @wb.form_pairs_to_values(req.query)
            let filter_json = match
              @wb.decode_form_input(
                req.query,
                @api.list_issues_spec().input.json_schema(),
              ) {
              Ok(j) => j
              Err(f) => {
                let html = render_workbench_page(
                  [],
                  csrf_opt,
                  has_web_asset,
                  filter_values~,
                  filter_fault=f,
                ).render()
                return @wb.HttpResponse::html(
                  f.http_status(),
                  html,
                  headers=private_headers,
                )
              }
            }
            let filter_input = match
              @api.list_issues_spec().input.decode(filter_json) {
              Ok(v) => v
              Err(errs) => {
                let f = @wb.Fault::validation(errs)
                let html = render_workbench_page(
                  [],
                  csrf_opt,
                  has_web_asset,
                  filter_values~,
                  filter_fault=f,
                ).render()
                return @wb.HttpResponse::html(
                  f.http_status(),
                  html,
                  headers=private_headers,
                )
              }
            }
            match
              app.call(
                @api.list_issues_spec(),
                svc,
                filter_input,
                principal=p,
                deps~,
              ) {
              Ok(out) => {
                // Show the applied limit even when a link omitted the field.
                if !filter_values.contains("limit") {
                  filter_values["limit"] = [filter_input.limit.to_string()]
                }
                let html = render_workbench_page(
                  out.items,
                  csrf_opt,
                  has_web_asset,
                  filter_values~,
                ).render()
                @wb.HttpResponse::html(200, html, headers=private_headers)
              }
              Err(fault) => {
                let html = render_workbench_page(
                  [],
                  csrf_opt,
                  has_web_asset,
                  filter_values~,
                  filter_fault=fault,
                ).render()
                @wb.HttpResponse::html(
                  fault.http_status(),
                  html,
                  headers=private_headers,
                )
              }
            }
          }
        }
      },
    ),
  )

  router.raw_route(
    @wb.form_action_route(
      "/ui/demo-login",
      reason="Demo editor sign-in issuing an HttpOnly SameSite=Lax session cookie",
      access=Public,
      verify_csrf=(_id, _req, tok) => tok == DEMO_LOGIN_CSRF,
      handle=(_svc, _principal, _req, _path_params, _pairs) => {
        @wb.HttpResponse::redirect_see_other("/", headers=[
          ("set-cookie", "sid=editor-cookie; HttpOnly; SameSite=Lax; Path=/"),
        ])
      },
    ),
  )

  router.raw_route(
    @wb.form_action_route(
      "/ui/issues/create",
      reason="Zero-JS POST create issue action with PRG 303 and 422/409 HTML re-render",
      access=Authenticated(["issues:write"]),
      verify_csrf=verify_workbench_csrf,
      handle=async fn(svc, principal, req, _path_params, pairs) {
        let csrf_opt = workbench_csrf_for(req)
        let values = @wb.form_pairs_to_values(pairs)
        let render_err = async fn(f : @wb.Fault) -> @wb.HttpResponse {
          let visible = load_authorized_issues(app, svc, principal, deps)
          let html = render_workbench_page(
            visible,
            csrf_opt,
            has_web_asset,
            create_values=values,
            create_fault=f,
          ).render()
          @wb.HttpResponse::html(f.http_status(), html, headers=[
            ("cache-control", "private, no-store"),
            ("vary", "Authorization, Cookie"),
          ])
        }
        let input_json = match
          @wb.decode_form_input(
            pairs,
            @api.create_issue_spec().input.json_schema(),
          ) {
          Ok(j) => j
          Err(f) => return render_err(f)
        }
        let decoded = match @api.create_issue_spec().input.decode(input_json) {
          Ok(v) => v
          Err(errs) => return render_err(@wb.Fault::validation(errs))
        }
        match
          app.call(@api.create_issue_spec(), svc, decoded, principal?, deps~) {
          Ok(_) => @wb.HttpResponse::redirect_see_other("/")
          Err(fault) => render_err(fault)
        }
      },
    ),
  )

  router.raw_route(
    @wb.form_action_route(
      "/ui/issues/{id}/rename",
      reason="Zero-JS POST rename issue action with PRG 303 and 422/409 HTML re-render",
      access=Authenticated(["issues:write"]),
      verify_csrf=verify_workbench_csrf,
      handle=async fn(svc, principal, req, path_params, pairs) {
        let id = path_params.get("id").unwrap_or("")
        let csrf_opt = workbench_csrf_for(req)
        let values = @wb.form_pairs_to_values(pairs)
        let render_err = async fn(f : @wb.Fault) -> @wb.HttpResponse {
          let visible = load_authorized_issues(
            app,
            svc,
            principal,
            deps,
            focus_id=id,
          )
          let html = render_workbench_page(
            visible,
            csrf_opt,
            has_web_asset,
            rename_target_id=id,
            rename_values=values,
            rename_fault=f,
          ).render()
          @wb.HttpResponse::html(f.http_status(), html, headers=[
            ("cache-control", "private, no-store"),
            ("vary", "Authorization, Cookie"),
          ])
        }
        let input_json = match
          @wb.decode_form_input(
            pairs,
            @api.rename_issue_spec().input.json_schema(),
            path_params~,
          ) {
          Ok(j) => j
          Err(f) => return render_err(f)
        }
        let decoded = match @api.rename_issue_spec().input.decode(input_json) {
          Ok(v) => v
          Err(errs) => return render_err(@wb.Fault::validation(errs))
        }
        match
          app.call(@api.rename_issue_spec(), svc, decoded, principal?, deps~) {
          Ok(_) => @wb.HttpResponse::redirect_see_other("/")
          Err(fault) => render_err(fault)
        }
      },
    ),
  )

  if web_asset_js is Some(js_bytes) {
    router.raw_route(
      @wb.RawRoute::new(
        Get,
        "/assets/web.js",
        reason="Compiled MoonBit WebMCP browser bundle for progressive enhancement",
        access=Public,
        handler=(_svc, _principal, _req, _params) => {
          @wb.HttpResponse::bytes(
            200,
            "text/javascript; charset=utf-8",
            js_bytes,
            headers=[
              ("x-content-type-options", "nosniff"),
              ("cache-control", "public, max-age=60"),
            ],
          )
        },
      ),
    )
  }
}
