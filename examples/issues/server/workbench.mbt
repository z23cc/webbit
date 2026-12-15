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
fn workbench_head(has_web_asset : Bool) -> Array[@wb.Html] {
  let head = [
    @wb.raw_trusted(
      (
        #|<style>
        #|* { box-sizing:border-box }
        #|body { margin:0; font:15px/1.5 system-ui,sans-serif; background:#f6f8fb; color:#16283f }
        #|main { max-width:69rem; margin:auto; padding:clamp(1rem,4vw,3rem); display:grid; gap:1rem }
        #|header { grid-column:1/-1 }
        #|h1,h2,p,ul { margin:0 }
        #|h1 { font-size:1.6rem; letter-spacing:-.04em }
        #|h2 { font-size:1.1rem; margin-bottom:.8rem }
        #|section { background:white; border:1px solid #d8e0eb; border-radius:12px; padding:1.2rem; min-width:0 }
        #|#issue-results { min-width:0; overflow-wrap:anywhere }
        #|#issue-results section + section { margin-top:1rem; border-top:3px solid #126857 }
        #|ul { padding:0; list-style:none }
        #|li { padding:.7rem 0; border-top:1px solid #e2e8ef }
        #|li strong:first-child { display:block }
        #|a { color:#1759ad }
        #|[aria-current] { color:#126857 }
        #|form { display:grid; gap:1rem }
        #|label,legend { font-weight:600; text-transform:capitalize }
        #|fieldset { margin:0; padding:0; border:0; min-width:0 }
        #|input,select,button { display:block; width:100%; margin:.2rem 0; font:inherit; padding:.45rem .6rem; border:1px solid #adbacc; border-radius:6px }
        #|button { background:#1c446e; color:white; border:none; cursor:pointer; font-weight:600 }
        #|#issue-results button { background:#126857 }
        #|small,header p { color:#53667e }
        #|[role=alert] { color:#aa2d21 }
        #|pre { white-space:pre-wrap }
        #|@media (min-width:52rem) { main { grid-template-columns:19rem minmax(0,1fr); align-items:start } #issue-results { grid-column:2; grid-row:2/4 } }
        #|</style>
      ),
    ),
  ]
  if has_web_asset {
    head.push(
      @wb.raw_trusted(
        "<script type=\"module\" src=\"/assets/web.js\"></script>",
      ),
    )
  }
  head
}

///|
fn render_public_shell(has_web_asset : Bool) -> @wb.Html {
  let head_extra = workbench_head(has_web_asset)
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
          "Sign in to search issues, select a title to edit, or create an issue.",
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
  form_nonce~ : String,
  filters~ : Array[(String, String)] = [],
  filter_fault? : @wb.Fault,
  create_values~ : Map[String, Array[String]] = Map([]),
  create_fault? : @wb.Fault,
  rename_target_id? : String,
  rename_values~ : Map[String, Array[String]] = Map([]),
  rename_fault? : @wb.Fault,
  rename_revision? : Int32,
) -> @wb.Html {
  let head_extra = workbench_head(has_web_asset)
  let sections : Array[@wb.Html] = []
  sections.push(
    @wb.el("header", children=[
      @wb.el("h1", children=[@wb.text("Webbit Issues Workbench")]),
      @wb.el("p", children=[
        @wb.text(
          "Select an issue to rename it. Filtering the list clears your selection.",
        ),
      ]),
    ]),
  )

  let filter_values = @wb.form_pairs_to_values(filters)
  if !filter_values.is_empty() &&
    !filter_values.contains("limit") &&
    @api.list_issues_input_schema().decode(Json::object(Map([])))
    is Ok(defaults) {
    filter_values["limit"] = [defaults.limit.to_string()]
  }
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

  let query = @wb.encode_form_pairs(filters)
  let attrs = [("id", "issue-results"), ("aria-live", "polite")]
  if rename_target_id is Some(id) {
    attrs.push(("data-selected", id))
  }
  if has_web_asset {
    attrs.push(("data-query", query))
    attrs.push(
      (
        "data-items",
        @api.list_issues_output_schema().encode({ items, }).stringify(),
      ),
    )
    attrs.push(("data-csrf", csrf_opt.unwrap_or("")))
    // Hydration must submit against the revision the rendered form carries, not
    // the newer one the list already shows.
    if rename_revision is Some(revision) {
      attrs.push(("data-pinned-revision", revision.to_string()))
    }
  }
  sections.push(
    @wb.el("div", attrs~, children=[
      @ui.render_results(
        items,
        query,
        rename_target_id,
        csrf_opt,
        form_nonce~,
        rename_values~,
        rename_fault?,
        rename_revision?,
      ),
    ]),
  )

  // Zero-JS Create Issue form (carries secret `audit_token` password input -> intentionally non-WebMCP)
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
      @wb.el("h2", children=[@wb.text("Create Issue")]),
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
  filters : Array[(String, String)],
) -> Result[Array[@api.IssueView], @wb.Fault] {
  let spec = @api.list_issues_spec()
  let json = match @wb.decode_form_input(filters, spec.input.json_schema()) {
    Ok(value) => value
    Err(f) => return Err(f)
  }
  let input = match spec.input.decode(json) {
    Ok(value) => value
    Err(errors) => return Err(@wb.Fault::validation(errors))
  }
  match app.call(spec, svc, input, principal?, deps~) {
    Ok(out) => Ok(out.items)
    Err(f) => Err(f)
  }
}

///|
fn rename_revision(query : Array[(String, String)]) -> Int32? {
  guard query.filter(p => p.0 == "revision") is [(_, raw)] else { return None }
  let revision = @string.parse_int(raw) catch { _ => return None }
  if revision > 0 && revision.to_string() == raw {
    Some(revision)
  } else {
    None
  }
}

///|
fn rename_nonce(query : Array[(String, String)]) -> String? {
  guard query.filter(p => p.0 == "key") is [(_, raw)] else { return None }
  if @ui.is_form_nonce(raw) {
    Some(raw)
  } else {
    None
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
/// - Selection and rename both require membership in the authorized filtered page.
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
            let filters = req.query.filter(p => p.0 != "selected")
            let selection = req.query.filter(p => p.0 == "selected")
            let render = fn(items, selected, fault : @wb.Fault?) {
              let html = render_workbench_page(
                items,
                csrf_opt,
                has_web_asset,
                form_nonce=svc.mint_form_nonce(),
                filters~,
                filter_fault?=fault,
                rename_target_id?=selected,
              ).render()
              let status = match fault {
                Some(f) => f.http_status()
                None => 200
              }
              @wb.HttpResponse::html(status, html, headers=private_headers)
            }
            match load_authorized_issues(app, svc, Some(p), deps, filters) {
              Err(f) => render([], None, Some(f))
              Ok(items) =>
                match selection {
                  [] => render(items, None, None)
                  [(_, id)] if @ui.lookup(items, id) is Some(_) =>
                    render(items, Some(id), None)
                  _ => render(items, None, Some(@ui.selection_fault()))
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
          let visible = load_authorized_issues(app, svc, principal, deps, []).unwrap_or([],
          )
          let html = render_workbench_page(
            visible,
            csrf_opt,
            has_web_asset,
            form_nonce=svc.mint_form_nonce(),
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
        let filters = req.query.filter(p => p.0 != "revision" && p.0 != "key")
        let visible = match
          load_authorized_issues(app, svc, principal, deps, filters) {
          Ok(items) => items
          Err(f) => return @wb.HttpResponse::problem(f)
        }
        // An original form may be retried after its first write advanced the
        // revision. Each rendered form carries its own key, so reloading one
        // form never becomes a second write and two forms standing at the same
        // revision never collide on one key.
        guard rename_nonce(req.query) is Some(nonce) &&
          rename_revision(req.query) is Some(revision) &&
          @ui.lookup(visible, id) is Some(target) &&
          revision <= target.revision else {
          let f = @ui.selection_fault()
          let html = render_workbench_page(
            visible,
            csrf_opt,
            has_web_asset,
            form_nonce=svc.mint_form_nonce(),
            filters~,
            filter_fault=f,
          ).render()
          return @wb.HttpResponse::html(f.http_status(), html, headers=[
            ("cache-control", "private, no-store"),
            ("vary", "Authorization, Cookie"),
          ])
        }
        let values = @wb.form_pairs_to_values(pairs)
        let render_err = fn(
          f : @wb.Fault,
          items : Array[@api.IssueView],
        ) -> @wb.HttpResponse {
          // A settled failure proves this key wrote nothing, and the re-rendered
          // action may even carry a newer revision, so the next submission is a
          // new write with a key of its own. An unresolved one keeps the
          // submitted key, so a blind resubmit is refused by the replay store
          // instead of starting a second write nobody can account for.
          let retry_nonce = if f.write_outcome == Unknown {
            nonce
          } else {
            svc.mint_form_nonce()
          }
          // A conflict is the one failure that tells the person the issue moved
          // on, so its redraw may start from the revision they just read. Every
          // other failure leaves them correcting the draft they already had, and
          // advancing that form's revision would turn the fix into a silent
          // overwrite of a concurrent write nobody showed them.
          let retry_revision = if f.code == "revision_conflict" {
            None
          } else {
            Some(revision)
          }
          let html = render_workbench_page(
            items,
            csrf_opt,
            has_web_asset,
            form_nonce=retry_nonce,
            filters~,
            rename_target_id=id,
            rename_values=values,
            rename_fault=f,
            rename_revision?=retry_revision,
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
            path_params=Map([
              ("id", id),
              ("expected_revision", revision.to_string()),
            ]),
          ) {
          Ok(j) => j
          Err(f) => return render_err(f, visible)
        }
        let decoded = match @api.rename_issue_spec().input.decode(input_json) {
          Ok(v) => v
          Err(errs) => return render_err(@wb.Fault::validation(errs), visible)
        }
        match
          app.call(
            @api.rename_issue_spec(),
            svc,
            decoded,
            principal?,
            deps~,
            req=@wb.RequestMeta::new(replay_key=@ui.rename_key(nonce)),
          ) {
          Ok(_) =>
            @wb.HttpResponse::redirect_see_other(
              @ui.page_url(@wb.encode_form_pairs(filters), selected=id),
            )
          // Re-render the draft against the current revision and key.
          Err(fault) =>
            render_err(
              fault,
              load_authorized_issues(app, svc, principal, deps, filters).unwrap_or(
                visible,
              ),
            )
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
