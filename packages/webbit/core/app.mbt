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
pub fn[Env] App::new() -> App[Env] {
  { ops: [], ops_by_name: Map([]), ops_by_mcp: Map([]), raw_routes: [], }
}

///|
pub fn[Env] App::add(self : App[Env], op : Op[Env]) -> Unit {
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
pub fn[Env] App::register_raw_decl(
  self : App[Env],
  decl : RawRouteDecl,
) -> Unit {
  self.raw_routes.push(decl)
}

///|
/// Return read-only metadata for all registered operations in registration order.
pub fn[Env] App::all_ops(self : App[Env]) -> Array[OpMeta] {
  self.ops.map(op => op.meta)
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
fn extract_path_params(path : String) -> Array[String] {
  let out : Array[String] = []
  let chars = path.to_array()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '{' {
      let buf = StringBuilder()
      i += 1
      while i < chars.length() && chars[i] != '}' {
        buf.write_char(chars[i])
        i += 1
      }
      let param = buf.to_string()
      if param != "" {
        out.push(param)
      }
    }
    i += 1
  }
  out
}

///|
fn normalize_route_pattern(path : String) -> String {
  let buf = StringBuilder()
  let chars = path.to_array()
  let mut i = 0
  while i < chars.length() {
    if chars[i] == '{' {
      buf.write_string("{}")
      i += 1
      while i < chars.length() && chars[i] != '}' {
        i += 1
      }
    } else {
      buf.write_char(chars[i])
    }
    i += 1
  }
  buf.to_string()
}

///|
fn is_reserved_path(path : String) -> Bool {
  path == "/mcp" || path == "/llms.txt" || path == "/openapi.json"
}

///|
fn is_wire_safe_tool_name(name : String) -> Bool {
  if name.length() == 0 {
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
/// Static graph verification executed inside `moon test` and at server startup.
pub fn[Env] App::verify(
  self : App[Env],
  strict~ : Bool = true,
) -> Array[VerifyIssue] {
  let issues : Array[VerifyIssue] = []
  let seen_names : Set[String] = Set([])
  let seen_mcp_names : Set[String] = Set([])
  let seen_http_routes : Set[(@spec.HttpMethod, String)] = Set([])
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
    if m.http is Some(http) {
      let norm = normalize_route_pattern(http.path)
      if is_reserved_path(norm) {
        issues.push({
          op_name: m.name,
          code: "verify.reserved_http_path",
          message: "HTTP path '\{http.path}' shadows a reserved framework mount",
        })
      } else if !seen_http_routes.insert_and_check((http.verb, norm)) {
        issues.push({
          op_name: m.name,
          code: "verify.duplicate_http_route",
          message: "duplicate HTTP route for '\{http.path}'",
        })
      }
    }
    if m.mcp is Some(mcp) {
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
    for issue in (op.self_check)(strict, all_op_names) {
      issues.push(issue)
    }
  }

  for route in self.raw_routes {
    if route.reason.trim().to_owned() == "" {
      issues.push({
        op_name: route.path,
        code: "verify.raw_route_missing_reason",
        message: "RawRoute must state why it cannot be an Op",
      })
    }
    let norm = normalize_route_pattern(route.path)
    if is_reserved_path(norm) {
      issues.push({
        op_name: route.path,
        code: "verify.reserved_http_path",
        message: "RawRoute path '\{route.path}' shadows a reserved framework mount",
      })
    } else if !seen_http_routes.insert_and_check((route.verb, norm)) {
      issues.push({
        op_name: route.path,
        code: "verify.duplicate_http_route",
        message: "RawRoute duplicates HTTP route '\{route.path}'",
      })
    }
  }
  issues
}

///|
fn access_allows(access : @spec.Access, principal : Principal?) -> Bool {
  match access {
    Public => true
    Authenticated(scopes) =>
      match principal {
        None => false
        Some(p) => scopes.iter().all(s => p.scopes.contains(s))
      }
  }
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
/// Progressive discovery filtered strictly by `Access`, optional `toolset`,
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
      out.push(m)
    }
  }
  out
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
  match self.ops_by_name.get(op_name) {
    Some(op) => (op.call_erased)(env, principal, raw_json, deps, req)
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
  match self.ops_by_mcp.get(tool_name) {
    Some(op) => Some((op.call_erased)(env, principal, raw_json, deps, req))
    None => None
  }
}
