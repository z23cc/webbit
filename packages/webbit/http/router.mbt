///|
priv enum PathSegment {
  Static(String)
  Param(String)
}

///|
fn compile_path_segments(path : String) -> Array[PathSegment] {
  let out : Array[PathSegment] = []
  for part in path.split("/") {
    let seg = part.to_owned()
    if seg == "" {
      continue
    }
    let chars = seg.to_array()
    if chars.length() >= 3 &&
      chars[0] == '{' &&
      chars[chars.length() - 1] == '}' {
      let buf = StringBuilder()
      for i = 1; i < chars.length() - 1; i = i + 1 {
        buf.write_char(chars[i])
      }
      out.push(Param(buf.to_string()))
    } else {
      out.push(Static(seg))
    }
  }
  out
}

///|
fn split_request_path(path : String) -> Array[String] {
  let out : Array[String] = []
  for part in path.split("/") {
    let seg = part.to_owned()
    if seg != "" {
      out.push(seg)
    }
  }
  out
}

///|
/// Match concrete path segments against a compiled pattern, returning captured
/// `{param}` values and a static-segment specificity score (higher wins).
fn match_segments(
  pattern : Array[PathSegment],
  actual : Array[String],
) -> (Map[String, String], Int32)? {
  if pattern.length() != actual.length() {
    return None
  }
  let params : Map[String, String] = Map([])
  let mut score = 0
  for idx, seg in pattern {
    let value = actual[idx]
    match seg {
      Static(lit) => if lit == value { score += 2 } else { return None }
      Param(name) => {
        params[name] = value
        score += 1
      }
    }
  }
  Some((params, score))
}

///|
priv struct CompiledOpRoute {
  op : @core.OpMeta
  bind : @spec.HttpBind
  segments : Array[PathSegment]
}

///|
priv struct CompiledRawRoute[Env] {
  route : RawRoute[Env]
  segments : Array[PathSegment]
}

///|
/// Configuration for `Router[Env]` including single ownership of `RuntimeDeps`,
/// trusted browser origins for Cookie CSRF, discovery mounts, and optional `/mcp`.
pub struct RouterConfig[Env] {
  trusted_origins : Array[String]
  discovery : DiscoveryConfig
  deps : @core.RuntimeDeps
  mount_discovery : Bool
  mcp_handler : (async (Env, @core.Principal?, HttpRequest) -> HttpResponse)?
}

///|
pub fn[Env] RouterConfig::new(
  trusted_origins~ : Array[String] = [],
  discovery~ : DiscoveryConfig = DiscoveryConfig::new(),
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
  mount_discovery~ : Bool = true,
  mcp_handler? : async (Env, @core.Principal?, HttpRequest) -> HttpResponse,
) -> RouterConfig[Env] {
  { trusted_origins, discovery, deps, mount_discovery, mcp_handler, }
}

///|
/// Sans-IO HTTP router projecting `App[Env]` operations, reserved framework mounts
/// (`/mcp`, `/llms.txt`, `/openapi.json`), and authenticated `RawRoute[Env]` handlers.
pub struct Router[Env] {
  app : @core.App[Env]
  priv authenticator : &@core.Authenticator?
  priv config : RouterConfig[Env]
  priv op_routes : Array[CompiledOpRoute]
  priv raw_routes : Array[CompiledRawRoute[Env]]
}

///|
pub fn[Env] Router::new(
  app : @core.App[Env],
  authenticator? : &@core.Authenticator,
  config~ : RouterConfig[Env] = RouterConfig::new(),
) -> Router[Env] {
  let op_routes : Array[CompiledOpRoute] = []
  for op in app.all_ops() {
    if op.http is Some(http) {
      op_routes.push({
        op,
        bind: http,
        segments: compile_path_segments(http.path),
      })
    }
  }
  { app, authenticator, config, op_routes, raw_routes: [], }
}

///|
/// Register a `RawRoute[Env]` on the router and register its `RawRouteDecl` on
/// `App` so `verify()` checks route collisions and reserved paths automatically.
pub fn[Env] Router::raw_route(
  self : Router[Env],
  route : RawRoute[Env],
) -> Unit {
  self.app.register_raw_decl(route.decl)
  self.raw_routes.push({
    route,
    segments: compile_path_segments(route.decl.path),
  })
}

///|
/// Run full static verification (`App::verify` + `/llms.txt` token budget).
pub fn[Env] Router::verify(
  self : Router[Env],
  strict~ : Bool = true,
) -> Array[@core.VerifyIssue] {
  let issues = self.app.verify(strict~)
  if self.config.mount_discovery {
    for issue in verify_discovery_budget(self.app, self.config.discovery) {
      issues.push(issue)
    }
  }
  issues
}

///|
fn extract_replay_key(req : HttpRequest) -> Result[String?, @spec.Fault] {
  let values = req.headers_all("idempotency-key")
  if values.length() == 0 {
    return Ok(None)
  }
  if values.length() > 1 {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "/headers/idempotency-key",
            code: "input.duplicate_conflict",
            message: "multiple Idempotency-Key headers are not allowed",
          },
        ],
        code="input.duplicate_conflict",
        message="multiple Idempotency-Key headers",
      ),
    )
  }
  let trimmed = values[0].trim().to_owned()
  if trimmed == "" {
    Err(
      @spec.Fault::validation([
        {
          pointer: "/headers/idempotency-key",
          code: "string.min_length",
          message: "Idempotency-Key header must not be empty",
        },
      ]),
    )
  } else {
    Ok(Some(trimmed))
  }
}

///|
fn enforce_cookie_csrf(
  req : HttpRequest,
  trusted_origins : Array[String],
) -> @spec.Fault? {
  if !is_unsafe_method(req.verb) {
    return None
  }
  let origins = req.headers_all("origin")
  if origins.length() != 1 || !trusted_origins.contains(origins[0]) {
    return Some(
      @spec.Fault::forbidden(
        "missing or untrusted Origin header for cookie-authenticated mutation",
        code="auth.csrf_failed",
      ),
    )
  }
  let csrf = req.headers_all("x-csrf-token")
  if csrf.length() != 1 || csrf[0].trim().to_owned() == "" {
    return Some(
      @spec.Fault::forbidden(
        "missing X-CSRF-Token header for cookie-authenticated mutation",
        code="auth.csrf_failed",
      ),
    )
  }
  None
}

///|
fn discovery_cache_headers(
  principal : @core.Principal?,
) -> Array[(String, String)] {
  match principal {
    Some(_) => [("cache-control", "private, no-store")]
    None => [("cache-control", "public, max-age=60")]
  }
}

///|
fn method_not_allowed(allowed : Array[@spec.HttpMethod]) -> HttpResponse {
  let allow_val = allowed.map(verb_to_string).join(", ")
  let fault = @spec.Fault::conflict(
    code="http.method_not_allowed",
    message="HTTP method not allowed for this path",
    hint="Retry using one of: \{allow_val}",
  )
  {
    status: 405,
    headers: [
      ("allow", allow_val),
      ("content-type", "application/problem+json; charset=utf-8"),
    ],
    body: Text(fault.to_json().stringify()),
  }
}

///|
/// Handle an HTTP request end-to-end:
/// 1. Authenticate & enforce Cookie Origin/CSRF gate.
/// 2. Dispatch reserved mounts (`/mcp`, `/llms.txt`, `/openapi.json`) FIRST.
/// 3. Match Op routes (auth/access check BEFORE parameter merge 422).
/// 4. Match `RawRoute[Env]` handlers (enforcing `Access`).
/// 5. Return 405/404 or map unexpected errors to a 500 RFC 9457 `Fault`.
pub async fn[Env] Router::handle(
  self : Router[Env],
  env : Env,
  req : HttpRequest,
) -> HttpResponse {
  self.dispatch(env, req) catch {
    _ =>
      HttpResponse::problem(
        @spec.Fault::internal(
          "internal server error",
          hint="Retry later or inspect server traces.",
        ),
      )
  }
}

///|
async fn[Env] Router::dispatch(
  self : Router[Env],
  env : Env,
  req : HttpRequest,
) -> HttpResponse {
  let principal : @core.Principal? = match self.authenticator {
    None => None
    Some(auth) =>
      match auth.authenticate(req.to_auth_input()) {
        Anonymous => None
        Invalid(pe) => return HttpResponse::problem(@spec.IntoFault::fault(pe))
        Authenticated(id, via=Bearer) => Some(@core.Principal::from_bearer(id))
        Authenticated(id, via=Cookie) => {
          if enforce_cookie_csrf(req, self.config.trusted_origins)
            is Some(fault) {
            return HttpResponse::problem(fault)
          }
          Some(@core.Principal::from_cookie_csrf_verified(id))
        }
      }
  }

  if req.path == "/mcp" {
    match self.config.mcp_handler {
      Some(handler) => return handler(env, principal, req)
      None =>
        return HttpResponse::problem(
          @spec.Fault::not_found(
            code="mcp.not_mounted",
            message="MCP handler is not mounted on this router",
            hint="Mount webbit/mcp via RouterConfig::new(mcp_handler=...).",
          ),
        )
    }
  }

  if self.config.mount_discovery && req.path == "/llms.txt" {
    if req.verb != Get && req.verb != Head {
      return method_not_allowed([Get, Head])
    }
    let body = render_llms_txt(self.app, self.config.discovery, principal?)
    let headers = discovery_cache_headers(principal)
    if req.verb == Head {
      let head_headers : Array[(String, String)] = [
        ("content-type", "text/markdown; charset=utf-8"),
      ]
      for h in headers {
        head_headers.push(h)
      }
      return HttpResponse::empty(200, headers=head_headers)
    }
    return HttpResponse::text(
      200,
      "text/markdown; charset=utf-8",
      body,
      headers~,
    )
  }

  if self.config.mount_discovery && req.path == "/openapi.json" {
    if req.verb != Get && req.verb != Head {
      return method_not_allowed([Get, Head])
    }
    let doc = render_openapi_json(self.app, self.config.discovery, principal?)
    let headers = discovery_cache_headers(principal)
    if req.verb == Head {
      let head_headers : Array[(String, String)] = [
        ("content-type", "application/json; charset=utf-8"),
      ]
      for h in headers {
        head_headers.push(h)
      }
      return HttpResponse::empty(200, headers=head_headers)
    }
    return HttpResponse::json(200, doc, headers~)
  }

  let actual_segments = split_request_path(req.path)
  let allowed_methods : Array[@spec.HttpMethod] = []

  let mut best_op : (CompiledOpRoute, Map[String, String], Int32)? = None
  for entry in self.op_routes {
    if match_segments(entry.segments, actual_segments) is Some((params, score)) {
      if entry.bind.verb == req.verb {
        match best_op {
          Some((_, _, prev_score)) if prev_score >= score => ()
          _ => best_op = Some((entry, params, score))
        }
      } else if !allowed_methods.contains(entry.bind.verb) {
        allowed_methods.push(entry.bind.verb)
      }
    }
  }

  if best_op is Some((entry, path_params, _)) {
    if @core.check_access(entry.op.access, principal, entry.op.name)
      is Some(fault) {
      return HttpResponse::problem(fault)
    }
    let replay_key = match extract_replay_key(req) {
      Err(fault) => return HttpResponse::problem(fault)
      Ok(k) => k
    }
    let merged_json = match
      merge_http_input(req, path_params, entry.op.input_schema) {
      Err(fault) => return HttpResponse::problem(fault)
      Ok(j) => j
    }
    let req_meta = match replay_key {
      Some(k) => @core.RequestMeta::new(replay_key=k)
      None => @core.RequestMeta::default()
    }
    match
      self.app.invoke(
        entry.op.name,
        env,
        principal,
        merged_json,
        deps=self.config.deps,
        req=req_meta,
      ) {
      Ok(out_json) => HttpResponse::json(entry.bind.success_status, out_json)
      Err(fault) => HttpResponse::problem(fault)
    }
  } else {
    let mut best_raw : (CompiledRawRoute[Env], Map[String, String], Int32)? = None
    for entry in self.raw_routes {
      if match_segments(entry.segments, actual_segments)
        is Some((params, score)) {
        if entry.route.decl.verb == req.verb {
          match best_raw {
            Some((_, _, prev_score)) if prev_score >= score => ()
            _ => best_raw = Some((entry, params, score))
          }
        } else if !allowed_methods.contains(entry.route.decl.verb) {
          allowed_methods.push(entry.route.decl.verb)
        }
      }
    }
    if best_raw is Some((entry, path_params, _)) {
      if @core.check_access(
          entry.route.decl.access,
          principal,
          entry.route.decl.path,
        )
        is Some(fault) {
        return HttpResponse::problem(fault)
      }
      return (entry.route.handler)(env, principal, req, path_params)
    }
    if allowed_methods.length() > 0 {
      return method_not_allowed(allowed_methods)
    }
    HttpResponse::problem(
      @spec.Fault::not_found(
        code="route.not_found",
        message="no route matches \{verb_to_string(req.verb)} \{req.path}",
        hint="Inspect available routes via GET /llms.txt or GET /openapi.json.",
      ),
    )
  }
}
