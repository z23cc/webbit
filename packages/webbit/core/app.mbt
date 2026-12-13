///|
/// Metadata record for a non-Op HTTP route registered in `App::verify`.
/// Concrete request/stream handlers live in `webbit/http`'s `RawRoute[Env]`.
#derive(Debug, Eq)
pub struct RawRouteDecl {
  verb : @spec.HttpMethod
  path : String
  reason : String
  access : @spec.Access
}

///|
/// Construct a `RawRouteDecl` declaring a non-Op HTTP route for `App::verify`.
pub fn RawRouteDecl::new(
  verb : @spec.HttpMethod,
  path : String,
  reason~ : String,
  access~ : @spec.Access,
) -> RawRouteDecl {
  { verb, path, reason, access, }
}

///|
/// Core Sans-IO application registry and O(1) dispatcher.
pub struct App[Env] {
  priv ops : Array[Op[Env]]
  priv ops_by_name : Map[String, Op[Env]]
  priv ops_by_mcp : Map[String, Op[Env]]
  priv raw_routes : Array[RawRouteDecl]
}

///|
/// Create an empty `App[Env]` registry.
pub fn[Env] App::new() -> App[Env] {
  { ops: [], ops_by_name: Map([]), ops_by_mcp: Map([]), raw_routes: [], }
}

///|
/// Register a type-erased operation constructed via `bind(spec, policy, handler)`.
pub fn[Env] App::add(self : App[Env], op : Op[Env]) -> Unit {
  // Keep the registry independent of the caller's mutable op.meta JSON.
  let op = { ..op, meta: op.meta(), }
  self.ops.push(op)
  if !self.ops_by_name.contains(op.meta.name) {
    self.ops_by_name[op.meta.name] = op
  }
  if op.meta.mcp is Some(mcp) {
    let tool_name = mcp.resolved_name(op.meta.name)
    if !self.ops_by_mcp.contains(tool_name) {
      self.ops_by_mcp[tool_name] = op
    }
  }
}

///|
/// Record a `RawRouteDecl` so `App::verify` checks path collisions and non-empty
/// escape-hatch reasons against registered operations.
pub fn[Env] App::register_raw_decl(
  self : App[Env],
  decl : RawRouteDecl,
) -> Unit {
  self.raw_routes.push(decl)
}

///|
/// Visit HTTP bindings added since the previous cursor (initially zero).
/// The registry is append-only. The visitor receives an isolated input schema
/// and no output schema, error catalog or handler.
pub fn[Env] App::visit_http_bindings(
  self : App[Env],
  cursor : Int32,
  visit : (String, @spec.HttpBind, @spec.Effect, Json) -> Unit,
) -> Int32 {
  let end = self.ops.length()
  for i in cursor.max(0)..<end {
    let m = self.ops[i].meta
    if m.http is Some(http) {
      visit(
        m.name,
        http,
        m.effect,
        m.input_schema.transform(Replacer((_, v) => Some(v))),
      )
    }
  }
  end
}

///|
/// Return read-only metadata for all registered operations in registration order.
pub fn[Env] App::all_ops(self : App[Env]) -> Array[OpMeta] {
  self.ops.map(op => op.meta())
}

///|
/// Enforce `Access` against an optional verified `Principal`, returning a
/// structured 401/403 `Fault` when access is denied.
pub fn check_access(
  access : @spec.Access,
  principal : Principal?,
  target_name : String,
) -> @spec.Fault? {
  match access {
    Public => None
    Authenticated(req_scopes) =>
      match principal {
        None =>
          Some(
            @spec.Fault::unauthorized(
              "authentication required for '\{target_name}'",
            ),
          )
        Some(p) => {
          for req_scope in req_scopes {
            if !p.scopes.contains(req_scope) {
              return Some(
                @spec.Fault::forbidden(
                  "missing scope '\{req_scope}'",
                  required_scope=req_scope,
                ),
              )
            }
          }
          None
        }
      }
  }
}

///|
/// Enforce `Access` against a pre-CSRF `Identity?` so routes (such as
/// `RawRoute::form_post`) can return 401/403 before parsing request bodies
/// without prematurely constructing `Principal::from_cookie_csrf_verified`.
pub fn check_identity_access(
  access : @spec.Access,
  identity : Identity?,
  target_name : String,
) -> @spec.Fault? {
  match access {
    Public => None
    Authenticated(req_scopes) =>
      match identity {
        None =>
          Some(
            @spec.Fault::unauthorized(
              "authentication required for '\{target_name}'",
            ),
          )
        Some(id) => {
          for req_scope in req_scopes {
            if !id.scopes.contains(req_scope) {
              return Some(
                @spec.Fault::forbidden(
                  "missing scope '\{req_scope}'",
                  required_scope=req_scope,
                ),
              )
            }
          }
          None
        }
      }
  }
}

///|
fn is_reserved_path(path : String) -> Bool {
  path == "/mcp" || path == "/llms.txt" || path == "/openapi.json"
}

///|
/// Return `true` when `name` is a valid 1..64-char ASCII `[A-Za-z0-9_-]` MCP/WebMCP tool name.
pub fn is_wire_safe_tool_name(name : String) -> Bool {
  if name.length() == 0 || name.length() > 64 {
    return false
  }
  for ch in name {
    let ok = (ch >= 'a' && ch <= 'z') ||
      (ch >= 'A' && ch <= 'Z') ||
      (ch >= '0' && ch <= '9') ||
      ch == '_' ||
      ch == '-'
    if !ok {
      return false
    }
  }
  true
}

///|
fn is_reserved_meta_tool(name : String) -> Bool {
  name == "webbit_list_toolsets" ||
  name == "webbit_describe_op" ||
  name == "webbit_call_op"
}

///|
fn check_route_registration(
  owner : String,
  verb : @spec.HttpMethod,
  path : String,
  existing : Array[CheckedRoute],
  auto_head~ : Bool,
  issues : Array[VerifyIssue],
) -> Unit {
  if is_reserved_path(path) {
    issues.push({
      op_name: owner,
      code: "verify.reserved_http_path",
      message: "HTTP path '\{path}' shadows a reserved framework mount",
    })
    return
  }
  match @spec.parse_route_path(path) {
    Err(reason) =>
      issues.push({
        op_name: owner,
        code: "verify.invalid_http_path",
        message: reason,
      })
    Ok(segments) => {
      for prev in existing {
        if prev.verb != verb {
          continue
        }
        match @spec.compare_route_patterns(prev.segments, segments) {
          Identical =>
            issues.push({
              op_name: owner,
              code: "verify.duplicate_http_route",
              message: "duplicate HTTP route for '\{path}' (collides with '\{prev.path}')",
            })
          Ambiguous =>
            issues.push({
              op_name: owner,
              code: "verify.ambiguous_http_route",
              message: "ambiguous HTTP route '\{path}' overlaps '\{prev.path}' with equal specificity",
            })
          Disjoint | Ordered => ()
        }
      }
      existing.push({ verb, path, segments, auto_head, })
    }
  }
}

///|
/// True when both handles refer to the same live operation registry.
pub fn[Env] App::same_registry(self : App[Env], other : App[Env]) -> Bool {
  physical_equal(self.ops, other.ops)
}

///|
priv enum Projections {
  HttpOnly
  McpOnly
  HttpAndMcp
}

///|
/// Review all declarations, including raw routes registered directly on this App.
/// Sample checks assume the default discovery mounts unless disabled.
/// Use Router::verify to check the routes installed on an individual listener.
pub fn[Env] App::verify(
  self : App[Env],
  strict~ : Bool = true,
  mount_discovery~ : Bool = true,
) -> Array[VerifyIssue] {
  self.check_declarations(HttpAndMcp, self.raw_routes, strict, mount_discovery)
}

///|
/// Check one HTTP host's routes and WebMCP bindings, optionally serving its own MCP tools.
pub fn[Env] App::verify_http(
  self : App[Env],
  routes : Array[RawRouteDecl],
  local_mcp~ : Bool,
  mount_discovery~ : Bool = true,
  strict~ : Bool = true,
) -> Array[VerifyIssue] {
  self.check_declarations(
    if local_mcp {
      HttpAndMcp
    } else {
      HttpOnly
    },
    routes,
    strict,
    mount_discovery,
  )
}

///|
/// Check an MCP host independently of HTTP routes and browser projections.
pub fn[Env] App::verify_mcp(
  self : App[Env],
  strict~ : Bool = true,
) -> Array[VerifyIssue] {
  self.check_declarations(McpOnly, [], strict, false)
}

///|
fn[Env] App::check_declarations(
  self : App[Env],
  targets : Projections,
  routes : Array[RawRouteDecl],
  strict : Bool,
  mount_discovery : Bool,
) -> Array[VerifyIssue] {
  let issues : Array[VerifyIssue] = []
  let seen_names : Set[String] = Set([])
  let seen_mcp_names : Set[String] = Set([])
  let seen_webmcp_names : Set[String] = Set([])
  let checks : RouteChecks = { routes: [], mount_discovery, }
  let all_op_names : Set[String] = Set([])
  for op in self.ops {
    all_op_names.insert(op.meta.name)
  }

  for op in self.ops {
    let m = op.meta
    if m.name.trim().to_owned() == "" {
      issues.push({
        op_name: m.name,
        code: "verify.empty_name",
        message: "op name must not be empty",
      })
    } else if !seen_names.insert_and_check(m.name) {
      issues.push({
        op_name: m.name,
        code: "verify.duplicate_name",
        message: "duplicate op name '\{m.name}'",
      })
    }
    if m.summary.trim().to_owned() == "" {
      issues.push({
        op_name: m.name,
        code: "verify.empty_summary",
        message: "op summary must not be empty",
      })
    }
    if !(targets is McpOnly) && m.http is Some(http) {
      check_route_registration(
        m.name,
        http.verb,
        http.path,
        checks.routes,
        auto_head=http.verb == Get,
        issues,
      )
    }
    if !(targets is HttpOnly) && m.mcp is Some(mcp) {
      let tool_name = mcp.resolved_name(m.name)
      if !is_wire_safe_tool_name(tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.invalid_mcp_tool_name",
          message: "MCP tool name '\{tool_name}' must match [A-Za-z0-9_-]+ (no dots)",
        })
      } else if is_reserved_meta_tool(tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.reserved_mcp_tool_name",
          message: "MCP tool name '\{tool_name}' is reserved for progressive discovery",
        })
      } else if !seen_mcp_names.insert_and_check(tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.duplicate_mcp_tool_name",
          message: "duplicate MCP tool name '\{tool_name}'",
        })
      }
    }
    if !(targets is McpOnly) && m.webmcp is Some(wm) {
      let tool_name = wm.resolved_name(m.name)
      if !is_wire_safe_tool_name(tool_name) || tool_name.length() > 64 {
        issues.push({
          op_name: m.name,
          code: "verify.invalid_webmcp_tool_name",
          message: "WebMCP tool name '\{tool_name}' must match [A-Za-z0-9_-]{1,64}",
        })
      } else if !seen_webmcp_names.insert_and_check(tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.duplicate_webmcp_tool_name",
          message: "duplicate WebMCP tool name '\{tool_name}'",
        })
      }
    }
  }

  for route in routes {
    if route.reason.trim().to_owned() == "" {
      issues.push({
        op_name: route.path,
        code: "verify.raw_route_missing_reason",
        message: "RawRoute must state why it cannot be an Op",
      })
    }
    check_route_registration(
      route.path,
      route.verb,
      route.path,
      checks.routes,
      auto_head=false,
      issues,
    )
  }
  for op in self.ops {
    for issue in (op.self_check)(strict, all_op_names, targets, checks) {
      issues.push(issue)
    }
  }
  issues
}

///|
fn access_allows(access : @spec.Access, principal : Principal?) -> Bool {
  check_access(access, principal, "") is None
}

///|
/// List visible toolsets filtered strictly by caller access (no private leakage).
pub fn[Env] App::list_toolsets(
  self : App[Env],
  principal? : Principal,
  mcp_only~ : Bool = false,
) -> Array[String] {
  let seen : Set[String] = Set([])
  let out : Array[String] = []
  for op in self.ops {
    let m = op.meta
    if mcp_only && m.mcp is None {
      continue
    }
    if access_allows(m.access, principal) && seen.insert_and_check(m.toolset) {
      out.push(m.toolset)
    }
  }
  out
}

///|
/// Count visible MCP tools without materializing their discovery schemas.
pub fn[Env] App::mcp_tool_count(
  self : App[Env],
  principal? : Principal,
) -> Int32 {
  let mut count = 0
  for op in self.ops {
    if op.meta.mcp is Some(_) && access_allows(op.meta.access, principal) {
      count += 1
    }
  }
  count
}

///|
/// Discover operations callable on this HTTP host, including MCP-only tools
/// when this same registry serves the mounted MCP endpoint.
pub fn[Env] App::discover_http(
  self : App[Env],
  principal? : Principal,
  local_mcp~ : Bool = false,
) -> Array[OpMeta] {
  let out = []
  for op in self.ops {
    let m = op.meta
    if (m.http is Some(_) || (local_mcp && m.mcp is Some(_))) &&
      access_allows(m.access, principal) {
      out.push(op.meta())
    }
  }
  out
}

///|
/// Progressive discovery with independent input and output schemas, filtered strictly by `Access`, optional `toolset`,
/// and optional surface filter (`mcp_only`).
pub fn[Env] App::discover(
  self : App[Env],
  toolset? : String,
  principal? : Principal,
  mcp_only~ : Bool = false,
) -> Array[OpMeta] {
  let out : Array[OpMeta] = []
  for op in self.ops {
    let m = op.meta
    if mcp_only && m.mcp is None {
      continue
    }
    if toolset is Some(ts) && m.toolset != ts {
      continue
    }
    if access_allows(m.access, principal) {
      out.push(op.meta())
    }
  }
  out
}

///|
/// Invoke a registered operation with deferred input and request-metadata loaders
/// so `Access` and `Policy::grant` always execute BEFORE transport-level input
/// normalization or header validation 422s.
pub async fn[Env] App::invoke_deferred(
  self : App[Env],
  op_name : String,
  env : Env,
  principal : Principal?,
  load_input : () -> Result[Json, @spec.Fault],
  deps~ : RuntimeDeps = RuntimeDeps::default(),
  load_req~ : () -> Result[RequestMeta, @spec.Fault] = () => {
    Ok(RequestMeta::default())
  },
) -> Result[Json, @spec.Fault] {
  match self.ops_by_name.get(op_name) {
    Some(op) => (op.call_erased)(env, principal, load_input, deps, load_req)
    None =>
      Err(
        @spec.Fault::not_found(
          code="op.not_found",
          message="unknown operation '\{op_name}'",
          hint="Discover available operations via App::discover or /llms.txt.",
        ),
      )
  }
}

///|
/// Invoke a registered operation by internal `op_name` in O(1).
pub async fn[Env] App::invoke(
  self : App[Env],
  op_name : String,
  env : Env,
  principal : Principal?,
  raw_json : Json,
  deps~ : RuntimeDeps = RuntimeDeps::default(),
  req~ : RequestMeta = RequestMeta::default(),
) -> Result[Json, @spec.Fault] {
  self.invoke_deferred(op_name, env, principal, () => Ok(raw_json), deps~, load_req=() => {
    Ok(req)
  })
}

///|
/// Invoke a registered operation by `OpSpec[I, O, E]` with strongly typed `I`/`O`,
/// running the full `Access`, `Policy::grant`, `Schema`, `IdempotencyStore`, and
/// `TraceSink` pipeline in-process (for SSR pages, form actions, and tests).
pub async fn[Env, I, O, E] App::call(
  self : App[Env],
  spec : @spec.OpSpec[I, O, E],
  env : Env,
  input : I,
  principal? : Principal,
  deps~ : RuntimeDeps = RuntimeDeps::default(),
  req~ : RequestMeta = RequestMeta::default(),
) -> Result[O, @spec.Fault] {
  if self.ops_by_name.get(spec.name) is Some(registered) {
    if registered.meta.replay != spec.replay ||
      registered.meta.input_schema != spec.input.json_schema() ||
      registered.meta.output_schema != spec.output.json_schema() {
      return Err(
        @spec.Fault::internal(
          "spec '\{spec.name}' does not match the registered schema or replay policy",
          code="internal.spec_mismatch",
        ),
      )
    }
  }
  match
    self.invoke(
      spec.name,
      env,
      principal,
      spec.input.encode(input),
      deps~,
      req~,
    ) {
    Err(fault) => Err(fault)
    Ok(out_json) =>
      match spec.output.decode(out_json) {
        Ok(val) => Ok(val)
        Err(_) =>
          Err(
            @spec.Fault::internal(
              "operation '\{spec.name}' output failed schema decode",
              code="internal.output_decode",
            ),
          )
      }
  }
}

///|
/// Resolve and invoke ONLY operations explicitly exposed via `McpBind` in O(1).
/// Prevents progressive meta-tools from calling HTTP-only operations (`mcp: None`).
pub async fn[Env] App::invoke_mcp_tool(
  self : App[Env],
  tool_name : String,
  env : Env,
  principal : Principal?,
  raw_json : Json,
  deps~ : RuntimeDeps = RuntimeDeps::default(),
  req~ : RequestMeta = RequestMeta::default(),
) -> Result[Json, @spec.Fault]? {
  self
  .invoke_mcp_tool_with_shape(tool_name, env, principal, raw_json, deps~, req~)
  .map(res => res.map(pair => pair.0))
}

///|
/// How an MCP tool's business JSON maps onto `structuredContent`, decided only
/// by the declared output schema, never by the returned value.
#derive(Debug, Eq)
pub(all) enum McpOutputMode {
  /// The declaration guarantees an object root; it is returned as-is.
  Object
  /// Any other root (including `nullable(object)`) is wrapped as `{"value": ...}`.
  Value
}

///|
/// Select the wire representation from the declared business output schema.
pub fn McpOutputMode::of_output_schema(output_schema : Json) -> McpOutputMode {
  if @schema.json_schema_is_object(output_schema) {
    Object
  } else {
    Value
  }
}

///|
/// Wire label published as `_meta.webbit_output_mode`.
pub fn McpOutputMode::label(self : McpOutputMode) -> String {
  match self {
    Object => "object"
    Value => "value"
  }
}

///|
/// Like `invoke_mcp_tool`, but resolves the tool once and fixes its declared
/// `McpOutputMode` before dispatch, returning it with the business JSON.
pub async fn[Env] App::invoke_mcp_tool_with_shape(
  self : App[Env],
  tool_name : String,
  env : Env,
  principal : Principal?,
  raw_json : Json,
  deps~ : RuntimeDeps = RuntimeDeps::default(),
  req~ : RequestMeta = RequestMeta::default(),
) -> Result[(Json, McpOutputMode), @spec.Fault]? {
  guard self.ops_by_mcp.get(tool_name) is Some(op) else { return None }
  let mode = McpOutputMode::of_output_schema(op.meta.output_schema)
  let res = (op.call_erased)(env, principal, () => Ok(raw_json), deps, () => {
    Ok(req)
  })
  Some(res.map(out => (out, mode)))
}
