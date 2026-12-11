///|
fn workbench_csrf_for(req : @wb.HttpRequest) -> String? {
  match req.header("cookie") {
    Some(cookie) if cookie.trim().to_owned() != "" =>
      Some("csrf-for-\{cookie.trim().to_owned()}")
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
fn render_workbench_page(
  items : Array[@api.IssueView],
  csrf_opt : String?,
  has_web_asset : Bool,
  filter_values~ : Map[String, Array[String]] = Map([]),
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
    let r_vals = if rename_target_id == Some(focus_id) {
      rename_values
    } else {
      Map([("title", [focus_title])])
    }
    let rename_form = match
      @wb.render_op_form(
        @api.rename_issue_spec(),
        action="/ui/issues/\{focus_id}/rename",
        values=r_vals,
        fault?=rename_fault,
        csrf_token?=csrf_opt,
        submit_label="Rename \{focus_id}",
        id_prefix="rename",
      ) {
      Ok(h) => h
      Err(f) =>
        @wb.el("p", attrs=[("role", "alert")], children=[@wb.text(f.message)])
    }
    sections.push(
      @wb.el("section", children=[
        @wb.el("h2", children=[@wb.text("Rename Issue (\{focus_id})")]),
        rename_form,
      ]),
    )
  }

  // 3. Zero-JS Create Issue form (carries secret `audit_token` password input -> intentionally non-WebMCP)
  let create_form = match
    @wb.render_op_form(
      @api.create_issue_spec(),
      action="/ui/issues/create",
      values=create_values,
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
fn collect_visible_issues(
  svc : IssueService,
  status_opt : @api.IssueStatus?,
) -> Array[@api.IssueView] {
  let out : Array[@api.IssueView] = []
  for _, item in svc.issues {
    if status_opt is Some(st) && item.status != st {
      continue
    }
    out.push(item)
  }
  out
}

///|
/// Register the Phase 2 SSR + WebMCP Issues Workbench routes (`GET /`,
/// `POST /ui/issues/create`, `POST /ui/issues/{id}/rename`, and optional
/// `GET /assets/web.js`) onto `router` without polluting `/mcp` or `/openapi.json`.
pub fn register_issues_workbench(
  router : @wb.Router[IssueService],
  app : @wb.App[IssueService],
  deps : @wb.RuntimeDeps,
  web_asset_js? : Bytes,
) -> Unit {
  let has_web_asset = web_asset_js is Some(_)

  router.raw_route(
    @wb.page_route(
      "/",
      reason="SSR Issues Workbench with declarative WebMCP forms and zero-JS progressive enhancement",
      access=Public,
      render=async fn(svc, principal, req, _path_params) {
        let filter_values = @wb.form_pairs_to_values(req.query)
        let items = match principal {
          Some(p) => {
            let filter_input : @api.ListIssuesInput = match
              @wb.decode_form_input(
                req.query,
                @api.list_issues_spec().input.json_schema(),
              ) {
              Ok(j) =>
                match @api.list_issues_spec().input.decode(j) {
                  Ok(v) => v
                  Err(_) => { status: None, tags: [], limit: 50, }
                }
              Err(_) => { status: None, tags: [], limit: 50, }
            }
            match
              app.call(
                @api.list_issues_spec(),
                svc,
                filter_input,
                principal=p,
                deps~,
              ) {
              Ok(out) => out.items
              Err(_) => collect_visible_issues(svc, None)
            }
          }
          None => {
            let st_opt : @api.IssueStatus? = match filter_values.get("status") {
              Some(["open", ..]) => Some(Open)
              Some(["closed", ..]) => Some(Closed)
              _ => None
            }
            collect_visible_issues(svc, st_opt)
          }
        }
        render_workbench_page(
          items,
          workbench_csrf_for(req),
          has_web_asset,
          filter_values~,
        )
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
        let render_err = fn(f : @wb.Fault) -> @wb.HttpResponse {
          let html = render_workbench_page(
            collect_visible_issues(svc, None),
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
        let render_err = fn(f : @wb.Fault) -> @wb.HttpResponse {
          let html = render_workbench_page(
            collect_visible_issues(svc, None),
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
