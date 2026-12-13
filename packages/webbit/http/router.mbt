///|
fn hex_val(ch : Char) -> Int32? {
  if ch >= '0' && ch <= '9' {
    Some(ch.to_int() - '0'.to_int())
  } else if ch >= 'a' && ch <= 'f' {
    Some(ch.to_int() - 'a'.to_int() + 10)
  } else if ch >= 'A' && ch <= 'F' {
    Some(ch.to_int() - 'A'.to_int() + 10)
  } else {
    None
  }
}

///|
fn percent_decode_segment(raw : String) -> Result[String, String] {
  let chars = raw.to_array()
  let bytes : Array[Byte] = []
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '%' {
      if i + 2 >= chars.length() {
        return Err("incomplete percent-encoding in path segment '\{raw}'")
      }
      match (hex_val(chars[i + 1]), hex_val(chars[i + 2])) {
        (Some(hi), Some(lo)) => {
          bytes.push(((hi << 4) | lo).to_byte())
          i += 3
        }
        _ => return Err("invalid percent-encoding in path segment '\{raw}'")
      }
    } else {
      let encoded = @utf8.encode(chars[i].to_string())
      for b in encoded {
        bytes.push(b)
      }
      i += 1
    }
  }
  let buf = Bytes::from_array(bytes)
  try @utf8.decode(buf) catch {
    _ => Err("invalid UTF-8 sequence in percent-encoded path segment")
  } noraise {
    s => Ok(s)
  }
}

///|
/// Split a concrete request path strictly (no trailing-slash aliasing) and
/// percent-decode each segment after splitting so `%2F` stays in one segment.
fn split_and_decode_request_path(
  path : String,
) -> Result[Array[String], @spec.Fault]? {
  if path == "" || !path.has_prefix("/") {
    return None
  }
  if path == "/" {
    return Some(Ok([]))
  }
  if path.has_suffix("/") {
    return None
  }
  let out : Array[String] = []
  let mut first = true
  for part in path.split("/") {
    if first {
      first = false
      continue
    }
    let seg = part.to_owned()
    if seg == "" {
      return None
    }
    match percent_decode_segment(seg) {
      Ok(decoded) => out.push(decoded)
      Err(msg) =>
        return Some(
          Err(
            @spec.Fault::validation(
              [
                {
                  pointer: "",
                  code: "input.invalid_path_encoding",
                  message: msg,
                },
              ],
              code="input.invalid_path_encoding",
              message=msg,
            ),
          ),
        )
    }
  }
  Some(Ok(out))
}

///|
priv struct CompiledOpRoute {
  name : String
  effect : @spec.Effect
  input_schema : Json
  bind : @spec.HttpBind
  segments : Array[@spec.RouteSegment]
}

///|
priv struct CompiledRawRoute[Env] {
  route : RawRoute[Env]
  segments : Array[@spec.RouteSegment]
}

///|
priv enum MatchedTarget[Env] {
  MatchedOp(CompiledOpRoute, Map[String, String])
  MatchedRaw(CompiledRawRoute[Env], Map[String, String])
}

///|
/// Outcome of lazy HTTP authentication performed by `Router` after `/mcp`
/// completes its unconditional `Origin`, `MCP-Protocol-Version`, and verb gates.
pub(all) enum McpAuthOutcome {
  Allowed(@core.Principal?)
  Rejected(HttpResponse)
}

///|
/// A service's registry, standalone dependencies, configuration check and
/// dispatcher travel together. The router supplies the resolved dependencies.
pub struct McpMount[Env] {
  priv app : @core.App[Env]
  priv deps : @core.RuntimeDeps
  priv verify_config : () -> Array[@core.VerifyIssue]
  priv handle : async (
    Env,
    @core.RuntimeDeps,
    async () -> McpAuthOutcome,
    HttpRequest,
  ) -> HttpResponse
}

///|
/// Custom adapters must dispatch to `app` using the dependencies passed to
/// `handle`. For a Webbit MCP server use `server.http_mount()` directly.
pub fn[Env] McpMount::new(
  app : @core.App[Env],
  deps~ : @core.RuntimeDeps,
  verify_config~ : () -> Array[@core.VerifyIssue],
  handle~ : async (
    Env,
    @core.RuntimeDeps,
    async () -> McpAuthOutcome,
    HttpRequest,
  ) -> HttpResponse,
) -> McpMount[Env] {
  { app, deps, verify_config, handle, }
}

///|
/// Configuration for `Router[Env]` including local `RuntimeDeps`,
/// trusted browser origins for Cookie CSRF, discovery mounts, and optional `/mcp`.
pub struct RouterConfig[Env] {
  priv trusted_origins : Array[String]
  discovery : DiscoveryConfig
  deps : @core.RuntimeDeps
  mount_discovery : Bool
  mcp_mount : McpMount[Env]?
}

///|
/// Build a `RouterConfig[Env]` with defensive copying of `trusted_origins`.
pub fn[Env] RouterConfig::new(
  trusted_origins~ : Array[String] = [],
  discovery~ : DiscoveryConfig = DiscoveryConfig::new(),
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
  mount_discovery~ : Bool = true,
  mcp_mount? : McpMount[Env],
) -> RouterConfig[Env] {
  {
    trusted_origins: trusted_origins.copy(),
    discovery,
    deps,
    mount_discovery,
    mcp_mount,
  }
}

///|
/// Return a defensive copy of the configured trusted browser origins.
pub fn[Env] RouterConfig::trusted_origins(
  self : RouterConfig[Env],
) -> Array[String] {
  self.trusted_origins.copy()
}

///|
/// Sans-IO HTTP router projecting `App[Env]` operations, reserved framework mounts
/// (`/mcp`, `/llms.txt`, `/openapi.json`), and authenticated `RawRoute[Env]` handlers.
pub struct Router[Env] {
  app : @core.App[Env]
  priv authenticator : &@core.Authenticator?
  priv config : RouterConfig[Env]
  priv local_mcp : Bool
  priv mut cursor : Int32
  priv op_routes : Array[CompiledOpRoute]
  priv raw_decls : Array[@core.RawRouteDecl]
  priv raw_routes : Array[CompiledRawRoute[Env]]
}

///|
/// Construct a Sans-IO `Router[Env]` wrapping `app` with an optional ingress
/// `authenticator` and `RouterConfig[Env]`.
pub fn[Env] Router::new(
  app : @core.App[Env],
  authenticator? : &@core.Authenticator,
  config~ : RouterConfig[Env] = RouterConfig::new(),
) -> Router[Env] {
  let local_mcp = config.mcp_mount is Some(mount) &&
    app.same_registry(mount.app)
  let router : Router[Env] = {
    app,
    authenticator,
    config,
    local_mcp,
    cursor: 0,
    op_routes: [],
    raw_decls: [],
    raw_routes: [],
  }
  router.sync_routes()
  router
}

///|
fn[Env] Router::sync_routes(self : Router[Env]) -> Unit {
  self.cursor = self.app.visit_http_bindings(self.cursor, (
    name,
    bind,
    effect,
    input_schema,
  ) => {
    if @spec.parse_route_path(bind.path) is Ok(segments) {
      self.op_routes.push({ name, bind, effect, input_schema, segments, })
    }
  })
}

///|
/// Keep even malformed declarations for verification on this listener.
pub fn[Env] Router::raw_route(
  self : Router[Env],
  route : RawRoute[Env],
) -> Unit {
  self.raw_decls.push(route.decl)
  if @spec.parse_route_path(route.decl.path) is Ok(segs) {
    self.raw_routes.push({ route, segments: segs, })
  }
}

///|
/// Trait wrappers can be freshly allocated on JS and Wasm. A store that also
/// allocates a fresh token on every call could appear isolated from itself.
fn stable_replay_namespace(store : &@core.IdempotencyStore) -> Ref[Unit]? {
  guard store.replay_namespace() is Some(first) &&
    store.replay_namespace() is Some(second) &&
    physical_equal(first, second) else {
    return None
  }
  Some(first)
}

///|
/// Resolve the same dependencies for startup checks and direct Sans-IO calls.
fn[Env] Router::mcp_deps(
  self : Router[Env],
  mount : McpMount[Env],
) -> Result[@core.RuntimeDeps, @core.VerifyIssue] {
  if self.local_mcp {
    return Ok(self.config.deps)
  }
  if self.config.deps.idempotency is Some(host_store) &&
    mount.deps.idempotency is Some(target) {
    guard stable_replay_namespace(host_store) is Some(a) &&
      stable_replay_namespace(target) is Some(b) else {
      return Err(
        @core.VerifyIssue::new(
          op_name="/mcp",
          code="verify.unverified_replay_store",
          message="both stores must supply stable replay namespace tokens for a cross-App mount",
        ),
      )
    }
    if physical_equal(a, b) {
      return Err(
        @core.VerifyIssue::new(
          op_name="/mcp",
          code="verify.shared_replay_store",
          message="different Apps must use independent replay namespaces",
        ),
      )
    }
  }
  Ok(mount.deps)
}

///|
/// Check local HTTP and WebMCP bindings, routes, discovery budget and the
/// actual MCP service. Unmounted projections are outside this check.
pub fn[Env] Router::verify(
  self : Router[Env],
  strict~ : Bool = true,
) -> Array[@core.VerifyIssue] {
  self.sync_routes()
  let issues = self.app.verify_http(
    self.raw_decls,
    local_mcp=self.local_mcp,
    mount_discovery=self.config.mount_discovery,
    strict~,
  )
  let has_identity = self.authenticator is Some(_)
  issues.append(
    self.app.verify_replay(
      self.config.deps,
      http=true,
      mcp=self.local_mcp,
      has_identity~,
    ),
  )
  if self.config.mcp_mount is Some(mount) {
    if !self.local_mcp {
      for issue in mount.app.verify_mcp(strict~) {
        issues.push(
          @core.VerifyIssue::new(
            op_name=issue.op_name,
            code=issue.code,
            message="external MCP app: \{issue.message}",
          ),
        )
      }
    }
    for issue in (mount.verify_config)() {
      issues.push(issue)
    }
    match self.mcp_deps(mount) {
      Err(issue) => issues.push(issue)
      Ok(deps) =>
        if !self.local_mcp {
          issues.append(
            mount.app.verify_replay(deps, http=false, mcp=true, has_identity~),
          )
        }
    }
  }
  if self.config.mount_discovery {
    for
      issue in verify_discovery_budget(
        self.app,
        self.discovery_for(None),
        deps=self.config.deps,
        mcp_mounted=self.config.mcp_mount is Some(_),
        include_mcp_names=self.local_mcp,
      ) {
      issues.push(issue)
    }
  }
  issues
}

///|
fn[Env] Router::discovery_for(
  self : Router[Env],
  principal : @core.Principal?,
) -> DiscoveryConfig {
  let config = self.config.discovery
  guard self.authenticator is Some(_) && principal is None else {
    return config
  }
  let hint = "Authenticate using this host's configured method to discover capabilities available to your identity."
  let description = if config.description.is_empty() {
    hint
  } else {
    "\{config.description} \{hint}"
  }
  { ..config, description, }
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
fn enforce_cookie_csrf_headers(
  req : HttpRequest,
  trusted_origins : Array[String],
) -> @spec.Fault? {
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
fn enforce_cookie_csrf(
  req : HttpRequest,
  trusted_origins : Array[String],
) -> @spec.Fault? {
  if !is_unsafe_method(req.verb) {
    return None
  }
  enforce_cookie_csrf_headers(req, trusted_origins)
}

///|
fn discovery_cache_headers(
  principal : @core.Principal?,
) -> Array[(String, String)] {
  match principal {
    Some(_) =>
      [
        ("cache-control", "private, no-store"),
        ("vary", "Authorization, Cookie"),
      ]
    None =>
      [
        ("cache-control", "public, max-age=60"),
        ("vary", "Authorization, Cookie"),
      ]
  }
}

///|
fn method_not_allowed(allowed : Array[@spec.HttpMethod]) -> HttpResponse {
  let allow_val = allowed.map(verb_to_string).join(", ")
  HttpResponse::problem(@spec.Fault::method_not_allowed(allowed), extra_headers=[
    ("allow", allow_val),
  ])
}

///|
fn finalize_http_response(
  verb : @spec.HttpMethod,
  resp : HttpResponse,
) -> HttpResponse {
  if resp.status == 204 {
    let headers : Array[(String, String)] = []
    for pair in resp.headers {
      let lower = pair.0.to_lower()
      if lower != "content-type" &&
        lower != "content-length" &&
        lower != "transfer-encoding" {
        headers.push(pair)
      }
    }
    HttpResponse::empty(204, headers~)
  } else if resp.status == 304 || verb == Head {
    HttpResponse::empty(resp.status, headers=resp.headers)
  } else {
    resp
  }
}

///|
/// Handle an HTTP request end-to-end:
/// 1. Authenticate & enforce Cookie Origin/CSRF gate.
/// 2. Decode path segments strictly and dispatch reserved mounts (`/mcp`, `/llms.txt`, `/openapi.json`) FIRST.
/// 3. Match Op and RawRoute candidates in ONE specificity pass (explicit HEAD beats synthesized HEAD).
/// 4. Run full `Access` + `Policy::grant` BEFORE HTTP parameter merge 422.
/// 5. Return 405/404 or map unexpected errors to a 500 RFC 9457 `Fault` (with template-only trace label)
///    and strip body on every `HEAD` response.
/// A host imposing a deadline can signal expiry before cancelling this call.
/// This protects pending keyed writes for both HTTP and mounted MCP operations.
pub async fn[Env] Router::handle(
  self : Router[Env],
  env : Env,
  req : HttpRequest,
  deadline_expired? : () -> Bool,
) -> HttpResponse {
  let trace_target : Ref[String] = { val: "http.ingress", }
  let resp = self.dispatch(env, req, trace_target, deadline_expired) catch {
    _ => {
      if self.config.deps.trace is Some(sink) {
        sink.emit(
          @core.TraceEvent::new(
            op_name=trace_target.val,
            succeeded=false,
            fault_code="internal.error",
          ),
        )
      }
      HttpResponse::problem(
        @spec.Fault::internal(
          "internal server error",
          hint="Retry later or inspect server traces.",
        ),
      )
    }
  }
  finalize_http_response(req.verb, resp)
}

///|
async fn[Env] Router::authenticate_for_mcp(
  self : Router[Env],
  req : HttpRequest,
) -> McpAuthOutcome {
  match self.authenticator {
    None => Allowed(None)
    Some(auth) =>
      match auth.authenticate(req.to_auth_input()) {
        Anonymous => Allowed(None)
        Invalid(pe) =>
          Rejected(HttpResponse::problem(@spec.IntoFault::fault(pe)))
        Authenticated(id, via=Bearer) =>
          Allowed(Some(@core.Principal::from_bearer(id)))
        Authenticated(id, via=Cookie) => {
          if enforce_cookie_csrf(req, self.config.trusted_origins)
            is Some(fault) {
            return Rejected(HttpResponse::problem(fault))
          }
          Allowed(Some(@core.Principal::from_cookie_csrf_verified(id)))
        }
      }
  }
}

///|
fn[Env] Router::match_route(
  self : Router[Env],
  verb : @spec.HttpMethod,
  actual_segments : Array[String],
) -> (MatchedTarget[Env]?, Array[@spec.HttpMethod]) {
  let allowed_methods : Array[@spec.HttpMethod] = []
  let add_allowed = fn(m : @spec.HttpMethod) {
    if !allowed_methods.contains(m) {
      allowed_methods.push(m)
    }
  }

  let mut best_match : (MatchedTarget[Env], Int32, Bool)? = None
  let consider = fn(
    candidate : MatchedTarget[Env],
    score : Int32,
    is_explicit : Bool,
  ) {
    match best_match {
      Some((_, prev_score, prev_explicit)) =>
        if score > prev_score ||
          (score == prev_score && is_explicit && !prev_explicit) {
          best_match = Some((candidate, score, is_explicit))
        }
      None => best_match = Some((candidate, score, is_explicit))
    }
  }

  self.sync_routes()
  for entry in self.op_routes {
    if @spec.match_segments(entry.segments, actual_segments)
      is Some((params, score)) {
      add_allowed(entry.bind.verb)
      if entry.bind.verb == Get {
        add_allowed(Head)
      }
      if entry.bind.verb == verb {
        consider(MatchedOp(entry, params), score, true)
      } else if verb == Head && entry.bind.verb == Get {
        consider(MatchedOp(entry, params), score, false)
      }
    }
  }

  for entry in self.raw_routes {
    if @spec.match_segments(entry.segments, actual_segments)
      is Some((params, score)) {
      add_allowed(entry.route.decl.verb)
      if entry.route.decl.verb == verb {
        consider(MatchedRaw(entry, params), score, true)
      }
    }
  }

  match best_match {
    Some((target, _, _)) => (Some(target), allowed_methods)
    None => (None, allowed_methods)
  }
}

///|
/// Resolve which registered `Op` (by name) handles `(verb, path)` after
/// reserved mount precedence (`/mcp`, `/llms.txt`, `/openapi.json`) and
/// unified `Op`/`RawRoute` specificity matching. Returns `None` if the path
/// is reserved, malformed, unmatched, or routed to a `RawRoute`.
pub fn[Env] Router::resolve_op_name(
  self : Router[Env],
  verb : @spec.HttpMethod,
  path : String,
) -> String? {
  let actual_segments = match split_and_decode_request_path(path) {
    Some(Ok(segs)) => segs
    _ => return None
  }
  if actual_segments == ["mcp"] {
    return None
  }
  if self.config.mount_discovery &&
    (actual_segments == ["llms.txt"] || actual_segments == ["openapi.json"]) {
    return None
  }
  match self.match_route(verb, actual_segments).0 {
    Some(MatchedOp(entry, _)) => Some(entry.name)
    _ => None
  }
}

///|
priv enum PendingAuth {
  AuthNone
  AuthBearer(@core.Identity)
  AuthCookie(@core.Identity)
}

///|
fn resolve_standard_principal(
  auth_state : PendingAuth,
  req : HttpRequest,
  trusted_origins : Array[String],
) -> Result[@core.Principal?, @spec.Fault] {
  match auth_state {
    AuthNone => Ok(None)
    AuthBearer(id) => Ok(Some(@core.Principal::from_bearer(id)))
    AuthCookie(id) => {
      if enforce_cookie_csrf(req, trusted_origins) is Some(fault) {
        return Err(fault)
      }
      Ok(Some(@core.Principal::from_cookie_csrf_verified(id)))
    }
  }
}

///|
async fn[Env] Router::dispatch(
  self : Router[Env],
  env : Env,
  req : HttpRequest,
  trace_target : Ref[String],
  deadline_expired : (() -> Bool)?,
) -> HttpResponse {
  if split_and_decode_request_path(req.path) is Some(Ok(["mcp"])) {
    trace_target.val = "/mcp"
    match self.config.mcp_mount {
      Some(mount) => {
        let deps = match self.mcp_deps(mount) {
          Ok(deps) => deps
          Err(issue) =>
            return HttpResponse::problem(
              @spec.Fault::internal("invalid MCP mount", hint=issue.message),
            )
        }
        return (mount.handle)(
          env,
          deps.with_deadline(deadline_expired),
          () => self.authenticate_for_mcp(req),
          req,
        )
      }
      None =>
        return HttpResponse::problem(
          @spec.Fault::not_found(
            code="mcp.not_mounted",
            message="MCP handler is not mounted on this router",
            hint="Mount webbit/mcp via RouterConfig::new(mcp_mount=server.http_mount()).",
          ),
        )
    }
  }

  let auth_state : PendingAuth = match self.authenticator {
    None => AuthNone
    Some(auth) =>
      match auth.authenticate(req.to_auth_input()) {
        Anonymous => AuthNone
        Invalid(pe) => return HttpResponse::problem(@spec.IntoFault::fault(pe))
        Authenticated(id, via=Bearer) => AuthBearer(id)
        Authenticated(id, via=Cookie) => AuthCookie(id)
      }
  }

  let actual_segments = match split_and_decode_request_path(req.path) {
    None => {
      if resolve_standard_principal(
          auth_state,
          req,
          self.config.trusted_origins,
        )
        is Err(fault) {
        return HttpResponse::problem(fault)
      }
      return HttpResponse::problem(
        @spec.Fault::not_found(
          code="route.not_found",
          message="no route matches \{verb_to_string(req.verb)} \{req.path}",
          hint="Inspect available routes via GET /llms.txt or GET /openapi.json.",
        ),
      )
    }
    Some(Err(fault)) => {
      if resolve_standard_principal(
          auth_state,
          req,
          self.config.trusted_origins,
        )
        is Err(csrf_fault) {
        return HttpResponse::problem(csrf_fault)
      }
      return HttpResponse::problem(fault)
    }
    Some(Ok(segs)) => segs
  }

  if self.config.mount_discovery && actual_segments == ["llms.txt"] {
    trace_target.val = "/llms.txt"
    let principal = match
      resolve_standard_principal(auth_state, req, self.config.trusted_origins) {
      Ok(p) => p
      Err(fault) => return HttpResponse::problem(fault)
    }
    if req.verb == Options {
      return HttpResponse::empty(204, headers=[("allow", "GET, HEAD, OPTIONS")])
    }
    if req.verb != Get && req.verb != Head {
      return method_not_allowed([Get, Head, Options])
    }
    let body = render_llms_txt(
      self.app,
      self.discovery_for(principal),
      deps=self.config.deps,
      principal?,
      mcp_mounted=self.config.mcp_mount is Some(_),
      include_mcp_names=self.local_mcp,
    )
    let headers = discovery_cache_headers(principal)
    return HttpResponse::text(
      200,
      "text/markdown; charset=utf-8",
      body,
      headers~,
    )
  }

  if self.config.mount_discovery && actual_segments == ["openapi.json"] {
    trace_target.val = "/openapi.json"
    let principal = match
      resolve_standard_principal(auth_state, req, self.config.trusted_origins) {
      Ok(p) => p
      Err(fault) => return HttpResponse::problem(fault)
    }
    if req.verb == Options {
      return HttpResponse::empty(204, headers=[("allow", "GET, HEAD, OPTIONS")])
    }
    if req.verb != Get && req.verb != Head {
      return method_not_allowed([Get, Head, Options])
    }
    let doc = render_openapi_json(
      self.app,
      self.discovery_for(principal),
      principal?,
      deps=self.config.deps,
    )
    let headers = discovery_cache_headers(principal)
    return HttpResponse::json(200, doc, headers~)
  }

  let (matched, allowed_methods) = self.match_route(req.verb, actual_segments)
  match matched {
    Some(MatchedOp(entry, path_params)) => {
      trace_target.val = entry.name
      let principal = match
        resolve_standard_principal(auth_state, req, self.config.trusted_origins) {
        Ok(p) => p
        Err(fault) => return HttpResponse::problem(fault)
      }
      if auth_state is AuthCookie(_) && entry.effect != ReadOnly {
        if enforce_cookie_csrf_headers(req, self.config.trusted_origins)
          is Some(fault) {
          return HttpResponse::problem(fault)
        }
      }
      let res = self.app.invoke_deferred(
        entry.name,
        env,
        principal,
        () => merge_http_input(req, path_params, entry.input_schema),
        deps=self.config.deps.with_deadline(deadline_expired),
        load_req=() => {
          if entry.effect == ReadOnly {
            Ok(@core.RequestMeta::default())
          } else {
            match extract_replay_key(req) {
              Err(fault) => Err(fault)
              Ok(Some(k)) => Ok(@core.RequestMeta::new(replay_key=k))
              Ok(None) => Ok(@core.RequestMeta::default())
            }
          }
        },
      )
      match res {
        Ok(out_json) =>
          if entry.bind.success_status == 204 {
            HttpResponse::empty(204)
          } else {
            HttpResponse::json(entry.bind.success_status, out_json)
          }
        Err(fault) => HttpResponse::problem(fault)
      }
    }
    Some(MatchedRaw(entry, path_params)) => {
      trace_target.val = entry.route.decl.path
      match entry.route.form_post {
        None => {
          let principal = match
            resolve_standard_principal(
              auth_state,
              req,
              self.config.trusted_origins,
            ) {
            Ok(p) => p
            Err(fault) => return HttpResponse::problem(fault)
          }
          if @core.check_access(
              entry.route.decl.access,
              principal,
              entry.route.decl.path,
            )
            is Some(fault) {
            return HttpResponse::problem(fault)
          }
          (entry.route.handler)(env, principal, req, path_params)
        }
        Some(fp) => {
          if enforce_form_post_origin(req, self.config.trusted_origins)
            is Some(fault) {
            return HttpResponse::problem(fault)
          }
          let identity_opt : @core.Identity? = match auth_state {
            AuthNone => None
            AuthBearer(id) => Some(id)
            AuthCookie(id) => Some(id)
          }
          // Enforce Access (401/403 scopes) BEFORE Content-Type & body parsing,
          // without prematurely constructing Principal::from_cookie_csrf_verified.
          if @core.check_identity_access(
              entry.route.decl.access,
              identity_opt,
              entry.route.decl.path,
            )
            is Some(fault) {
            return HttpResponse::problem(fault)
          }
          let cts = req.headers_all("content-type")
          if cts.length() != 1 || !media_type_is_form_urlencoded(cts[0]) {
            return HttpResponse::problem(
              @spec.Fault::validation(
                [
                  {
                    pointer: "",
                    code: "http.unsupported_content_type",
                    message: "form action requires a single Content-Type: application/x-www-form-urlencoded header",
                  },
                ],
                code="http.unsupported_content_type",
                message="Content-Type must be a single application/x-www-form-urlencoded header",
              ),
            )
          }
          let pairs = match decode_form_pairs(req.body) {
            Ok(p) => p
            Err(fault) => return HttpResponse::problem(fault)
          }
          let csrf_opt = match extract_single_form_field(pairs, "_csrf") {
            Ok(v) => v
            Err(fault) => return HttpResponse::problem(fault)
          }
          if enforce_form_post_csrf(
              req,
              self.config.trusted_origins,
              csrf_opt,
              tok => (fp.verify_csrf)(identity_opt, req, tok),
            )
            is Some(fault) {
            return HttpResponse::problem(fault)
          }
          let principal : @core.Principal? = match auth_state {
            AuthNone => None
            AuthBearer(id) => Some(@core.Principal::from_bearer(id))
            AuthCookie(id) =>
              Some(@core.Principal::from_cookie_csrf_verified(id))
          }
          (fp.handler)(env, principal, req, path_params, pairs)
        }
      }
    }
    None => {
      if resolve_standard_principal(
          auth_state,
          req,
          self.config.trusted_origins,
        )
        is Err(fault) {
        return HttpResponse::problem(fault)
      }
      if allowed_methods.length() > 0 {
        if !allowed_methods.contains(Options) {
          allowed_methods.push(Options)
        }
        if req.verb == Options {
          let allow_val = allowed_methods.map(verb_to_string).join(", ")
          return HttpResponse::empty(204, headers=[("allow", allow_val)])
        }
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
}
