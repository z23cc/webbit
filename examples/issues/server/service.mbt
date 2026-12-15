///|
/// Reference in-memory issue & export service backing the `examples/issues`
/// dual-transport (HTTP + Streamable HTTP MCP + STDIO MCP + SSE) server.
pub struct IssueService {
  issues : Map[String, @api.IssueView]
  exports : Map[String, @api.ExportJobView]
  mut next_issue_id : Int32
  mut next_export_id : Int32
  mut next_form_nonce : Int32
  mut mutations : Int32
  mut slow_ms : Int32
}

///|
/// Mint the replay key of one rendered rename form. Two submissions are two
/// writes even when they start from the same issue revision, so a key may never
/// be derived from `(id, revision)`: that let a person's draft and an agent's
/// rename collide on one key.
///
/// A counter is enough for this in-memory demo, where the store restarts with
/// the service. Backed by a persistent `IdempotencyStore`, prefix it with
/// per-process random entropy so a restart cannot reissue a retired key.
pub fn IssueService::mint_form_nonce(self : IssueService) -> String {
  self.next_form_nonce += 1
  "k\{self.next_form_nonce}"
}

///|
pub fn IssueService::new() -> IssueService {
  let issues : Map[String, @api.IssueView] = Map([])
  issues["ISS-1"] = {
    id: "ISS-1",
    title: "Initial issue",
    status: Open,
    tags: ["mcp", "http"],
    revision: 1,
  }
  issues["ISS-2"] = {
    id: "ISS-2",
    title: "Closed ticket",
    status: Closed,
    tags: ["docs"],
    revision: 1,
  }
  {
    issues,
    exports: Map([]),
    next_issue_id: 3,
    next_export_id: 1,
    next_form_nonce: 0,
    mutations: 0,
    slow_ms: 0,
  }
}

///|
pub fn IssueService::set_slow_ms(self : IssueService, ms : Int32) -> Unit {
  self.slow_ms = ms
}

///|
/// Reference authenticator supporting Bearer tokens (`editor-tok`,
/// `editor-revoked-tok`, `reader-tok`) and session Cookie (`sid=editor-cookie`).
pub struct DemoAuth {}

///|
pub fn DemoAuth::new() -> DemoAuth {
  DemoAuth::{ }
}

///|
/// Extract a named cookie value from one or more `Cookie` request headers
/// (properly splitting `;`-delimited pairs and trimming outer whitespace).
pub fn extract_cookie_value(
  cookie_headers : Array[String],
  name : String,
) -> String? {
  for header in cookie_headers {
    for part in header.split(";") {
      let trimmed = part.trim().to_owned()
      if trimmed == "" {
        continue
      }
      let chars = trimmed.to_array()
      let mut eq_idx : Int32? = None
      for i = 0; i < chars.length(); i = i + 1 {
        if chars[i] == '=' {
          eq_idx = Some(i)
          break
        }
      }
      if eq_idx is Some(idx) {
        let kb = StringBuilder()
        for i = 0; i < idx; i = i + 1 {
          kb.write_char(chars[i])
        }
        if kb.to_string().trim().to_owned() == name {
          let vb = StringBuilder()
          for i = idx + 1; i < chars.length(); i = i + 1 {
            vb.write_char(chars[i])
          }
          return Some(vb.to_string().trim().to_owned())
        }
      }
    }
  }
  None
}

///|
pub impl @wb.Authenticator for DemoAuth with fn authenticate(_self, input) {
  if input.header("authorization") is Some(auth_val) {
    if auth_val == "Bearer editor-tok" {
      return Authenticated(
        @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
          "issues:read", "issues:write",
        ]),
        via=Bearer,
      )
    }
    if auth_val == "Bearer editor-revoked-tok" {
      return Authenticated(
        @wb.Identity::new(subject="agent-alice", tenant="acme", scopes=[
          "issues:read",
        ]),
        via=Bearer,
      )
    }
    if auth_val == "Bearer reader-tok" {
      return Authenticated(
        @wb.Identity::new(subject="agent-bob", tenant="acme", scopes=[
          "issues:read",
        ]),
        via=Bearer,
      )
    }
    return Invalid(@wb.PolicyError::Unauthenticated("invalid bearer token"))
  }
  let cookie_headers = input.headers_all("cookie")
  if cookie_headers.length() > 0 {
    match extract_cookie_value(cookie_headers, "sid") {
      Some("editor-cookie") =>
        return Authenticated(
          @wb.Identity::new(subject="human-carol", tenant="acme", scopes=[
            "issues:read", "issues:write",
          ]),
          via=Cookie,
        )
      Some(_) =>
        return Invalid(
          @wb.PolicyError::Unauthenticated("invalid session cookie"),
        )
      None =>
        // Other unrelated cookies (e.g. theme=dark) without `sid` are anonymous.
        return Anonymous
    }
  }
  Anonymous
}

///|
priv struct RepoCap {
  svc : IssueService
}

///|
pub fn build_issues_app() -> @wb.App[IssueService] {
  let app : @wb.App[IssueService] = @wb.App::new()

  app.add(
    @wb.bind(@api.ping_spec(), @wb.Policy::public_unit(), (_, _) => {
      status: "ok",
    }),
  )

  let read_policy = @wb.Policy::authenticated(scopes=["issues:read"], grant=(
    svc,
    _,
  ) => { svc, })
  let write_policy = @wb.Policy::authenticated(scopes=["issues:write"], grant=(
    svc,
    _,
  ) => { svc, })

  app.add(
    @wb.bind(@api.list_issues_spec(), read_policy, (cap : RepoCap, input) => {
      let out : Array[@api.IssueView] = []
      for _, issue in cap.svc.issues {
        if input.status is Some(st) && issue.status != st {
          continue
        }
        let mut all_tags = true
        for req_tag in input.tags {
          if !issue.tags.contains(req_tag) {
            all_tags = false
            break
          }
        }
        if !all_tags {
          continue
        }
        out.push(issue)
        if out.length() >= input.limit {
          break
        }
      }
      { items: out, }
    }),
  )

  app.add(
    @wb.bind(@api.create_issue_spec(), write_policy, (cap : RepoCap, input) => {
      if cap.svc.slow_ms > 0 {
        @async.sleep(cap.svc.slow_ms)
      }
      for _, existing in cap.svc.issues {
        if existing.title == input.title {
          raise @api.IssueError::TitleTaken(title=input.title)
        }
      }
      let id = "ISS-\{cap.svc.next_issue_id}"
      cap.svc.next_issue_id += 1
      let created : @api.IssueView = {
        id,
        title: input.title,
        status: Open,
        tags: input.tags,
        revision: 1,
      }
      cap.svc.issues[id] = created
      cap.svc.mutations += 1
      created
    }),
  )

  app.add(
    @wb.bind(@api.rename_issue_spec(), write_policy, (cap : RepoCap, input) => {
      if cap.svc.slow_ms > 0 {
        @async.sleep(cap.svc.slow_ms)
      }
      guard cap.svc.issues.get(input.id) is Some(existing) else {
        raise @api.IssueError::NotFound(id=input.id)
      }
      // Every entry (HTTP, MCP, HTML) states the revision it read, and no await
      // separates this check from the write below.
      if input.expected_revision != existing.revision {
        raise @api.IssueError::RevisionConflict(
          id=input.id,
          expected=input.expected_revision,
          actual=existing.revision,
        )
      }
      for k, other in cap.svc.issues {
        if k != input.id && other.title == input.title {
          raise @api.IssueError::TitleTaken(title=input.title)
        }
      }
      let updated : @api.IssueView = {
        ..existing,
        title: input.title,
        revision: existing.revision + 1,
      }
      cap.svc.issues[input.id] = updated
      cap.svc.mutations += 1
      updated
    }),
  )

  app.add(
    @wb.bind(@api.export_submit_spec(), read_policy, (cap : RepoCap, _) => {
      let id = "EXP-\{cap.svc.next_export_id}"
      cap.svc.next_export_id += 1
      let job : @api.ExportJobView = {
        export_id: id,
        state: Running,
        progress_pct: 10,
      }
      cap.svc.exports[id] = job
      job
    }),
  )

  app.add(
    @wb.bind(@api.export_status_spec(), read_policy, (cap : RepoCap, input) => {
      guard cap.svc.exports.get(input.export_id) is Some(job) else {
        raise @api.IssueError::ExportNotFound(export_id=input.export_id)
      }
      job
    }),
  )

  app.add(
    @wb.bind(@api.export_cancel_spec(), write_policy, (cap : RepoCap, input) => {
      guard cap.svc.exports.get(input.export_id) is Some(job) else {
        raise @api.IssueError::ExportNotFound(export_id=input.export_id)
      }
      let cancelled : @api.ExportJobView = { ..job, state: Cancelled, }
      cap.svc.exports[input.export_id] = cancelled
      cancelled
    }),
  )

  app
}

///|
pub fn register_issues_sse_route(router : @wb.Router[IssueService]) -> Unit {
  router.raw_route(
    @wb.RawRoute::new(
      Get,
      "/exports/{export_id}/events",
      reason="SSE progress subscription decoupled from export job lifetime",
      access=Authenticated(["issues:read"]),
      handler=(svc, _principal, _req, params) => {
        let export_id = params.get("export_id").unwrap_or("")
        guard svc.exports.get(export_id) is Some(job) else {
          return @wb.HttpResponse::problem(
            @wb.Fault::not_found(
              code="export_not_found",
              message="export '\{export_id}' was not found",
            ),
          )
        }
        @wb.HttpResponse::sse(sink => {
          let ev = @wb.SseEvent::new(
            @api.export_job_view_schema().encode(job).stringify(),
            event="progress",
            id="1",
          )
          sink.write(ev.encode())
          sink.flush()
          sink.write(@wb.sse_heartbeat())
          sink.flush()
        })
      },
    ),
  )
}

///|
pub fn build_issues_router(
  deps~ : @wb.RuntimeDeps = @wb.RuntimeDeps::default(),
) -> @wb.Router[IssueService] {
  let app = build_issues_app()
  let auth = DemoAuth::new()
  let config = @wb.RouterConfig::new(
    trusted_origins=["https://app.example.com"],
    discovery=@wb.DiscoveryConfig::new(
      title="Issues API",
      version="1.0.0",
      description="Reference agent-first issue tracker",
    ),
    deps~,
  )
  let router = @wb.Router::new(
    app,
    authenticator=auth as &@wb.Authenticator,
    config~,
  )
  register_issues_sse_route(router)
  router
}

///|
/// Build a complete dual-transport `Router` + `McpServer` sharing one
/// `MemoryIdempotencyStore` (keyed by `@async.now`) and `SSE` export route.
pub fn build_issues_stack(
  exposure~ : @wb.ExposureMode = Direct,
  allowed_origins~ : Array[String] = ["https://app.example.com"],
  allow_loopback_origins~ : Bool = true,
  mount_workbench~ : Bool = false,
  web_asset_js? : Bytes,
) -> (@wb.Router[IssueService], @wb.McpServer[IssueService]) {
  let store = @wb.MemoryIdempotencyStore::new(now_ms=@async.now)
  let deps = @wb.RuntimeDeps::new(idempotency=store as &@wb.IdempotencyStore)
  let app = build_issues_app()
  let mcp = @wb.McpServer::new(
    app,
    config=@wb.McpConfig::new(
      server_info=@wb.ServerInfo::new(name="webbit-issues", version="1.0.0"),
      exposure~,
      allowed_origins~,
      allow_loopback_origins~,
      deps~,
    ),
  )
  let router = @wb.Router::new(
    app,
    authenticator=DemoAuth::new() as &@wb.Authenticator,
    config=@wb.RouterConfig::new(
      trusted_origins=allowed_origins,
      discovery=@wb.DiscoveryConfig::new(
        title="Issues API",
        version="1.0.0",
        description="Reference agent-first issue tracker",
      ),
      deps~,
      mcp_mount=mcp.http_mount(),
    ),
  )
  register_issues_sse_route(router)
  if mount_workbench {
    register_issues_workbench(router, app, deps, web_asset_js?)
  }
  (router, mcp)
}
