///|
/// Read-only W3C WebMCP tool descriptor passed to `ModelContextHost::register`.
#derive(Debug, Eq)
pub struct ToolDescriptor {
  name : String
  description : String
  input_schema : Json
  read_only : Bool
  idempotent : Bool
  destructive : Bool
}

///|
pub fn ToolDescriptor::new(
  name~ : String,
  description~ : String,
  input_schema~ : Json,
  read_only~ : Bool = false,
  idempotent~ : Bool = false,
  destructive~ : Bool = false,
) -> ToolDescriptor {
  { name, description, input_schema, read_only, idempotent, destructive, }
}

///|
/// Serialize as a W3C WebMCP `ModelContextTool` metadata object
/// (`name`, `description`, `inputSchema`, `annotations` with `readOnlyHint` and
/// W3C `consequentialHint` mapped from `destructive`).
pub fn ToolDescriptor::to_webmcp_json(self : ToolDescriptor) -> Json {
  let annotations : Map[String, Json] = Map([
    ("readOnlyHint", Json::boolean(self.read_only)),
    ("consequentialHint", Json::boolean(self.destructive)),
    ("idempotentHint", Json::boolean(self.idempotent)),
  ])
  Json::object(
    Map([
      ("name", Json::string(self.name)),
      ("description", Json::string(self.description)),
      ("inputSchema", self.input_schema),
      ("annotations", Json::object(annotations)),
    ]),
  )
}

///|
/// Injectable browser WebMCP host boundary (`document.modelContext` /
/// `navigator.modelContext` in browsers; fake host in Node/native unit tests).
pub(open) trait ModelContextHost {
  fn is_available(Self) -> Bool
  /// Register a tool with an `AbortController`-backed unregister callback.
  /// `on_async_error` is invoked if a Promise-returning `registerTool` rejects
  /// asynchronously (e.g. `NotAllowedError` / `InvalidStateError`), allowing
  /// `WebMcpRegistry` to roll back tool reservation and notify observers.
  fn register(
    Self,
    descriptor : ToolDescriptor,
    execute : (Json, (Result[Json, @spec.Fault]) -> Unit) -> Unit,
    on_async_error : (String) -> Unit,
  ) -> Result[() -> Unit, String]
}

///|
/// Injectable same-origin JSON `fetch` boundary.
/// Callback receives `Ok((status, parsed_json_or_none))` (`None` for 204 or
/// non-JSON error bodies) or `Err(network_error_message)`.
pub(open) trait FetchHost {
  fn fetch_json(
    Self,
    verb : @spec.HttpMethod,
    url : String,
    headers : Array[(String, String)],
    body : Json?,
    on_done : (Result[(Int32, Json?), String]) -> Unit,
  ) -> Unit
}

///|
/// Idempotent handle returned by imperative tool or declarative-form registration.
/// Calling `dispose()` unregisters the tool/listener and frees its tool name
/// for subsequent re-registration in the same document.
pub struct ToolHandle {
  priv disposed : Ref[Bool]
  priv dispose_fn : () -> Unit
}

///|
pub fn ToolHandle::dispose(self : ToolHandle) -> Unit {
  if !self.disposed.val {
    self.disposed.val = true
    (self.dispose_fn)()
  }
}

///|
pub fn ToolHandle::is_disposed(self : ToolHandle) -> Bool {
  self.disposed.val
}

///|
/// Single-document WebMCP tool registry tracking BOTH active imperative tools
/// and attached declarative `<form toolname="...">` handles to enforce global
/// name uniqueness and one-call `dispose_all()` cleanup on logout / tenant switch.
pub struct WebMcpRegistry {
  priv host : &ModelContextHost
  priv mut next_reg_id : Int32
  priv active_names : Map[String, Int32]
  priv declared_form_names : Set[String]
  priv handles : Map[Int32, ToolHandle]
}

///|
pub fn WebMcpRegistry::new(host : &ModelContextHost) -> WebMcpRegistry {
  {
    host,
    next_reg_id: 1,
    active_names: Map([]),
    declared_form_names: Set([]),
    handles: Map([]),
  }
}

///|
pub fn WebMcpRegistry::is_available(self : WebMcpRegistry) -> Bool {
  self.host.is_available()
}

///|
/// Return active imperative tool names currently registered in this document.
pub fn WebMcpRegistry::active_tool_names(
  self : WebMcpRegistry,
) -> Array[String] {
  let out : Array[String] = []
  for name, _ in self.active_names {
    out.push(name)
  }
  out
}

///|
/// Reserve a declarative `<form toolname="...">` name in this document so
/// imperative registrations cannot collide with it.
pub fn WebMcpRegistry::reserve_declarative_name(
  self : WebMcpRegistry,
  name : String,
) -> Result[Unit, String] {
  if !@core.is_wire_safe_tool_name(name) {
    return Err("declarative WebMCP tool name '\{name}' is not wire-safe")
  }
  if self.active_names.contains(name) || self.declared_form_names.contains(name) {
    return Err(
      "duplicate WebMCP tool name '\{name}' in document (already registered)",
    )
  }
  self.declared_form_names.insert(name)
  Ok(())
}

///|
pub fn WebMcpRegistry::release_declarative_name(
  self : WebMcpRegistry,
  name : String,
) -> Unit {
  self.declared_form_names.remove(name)
}

///|
/// Track an attached declarative form handle inside this registry so
/// `dispose_all()` removes its listener, clears its DOM tool exposure, and
/// releases its reserved name cleanly on logout / tenant switch.
pub fn WebMcpRegistry::track_declarative_handle(
  self : WebMcpRegistry,
  reserved_name : String?,
  cleanup : () -> Unit,
) -> ToolHandle {
  let reg_id = self.next_reg_id
  self.next_reg_id += 1
  let handle : ToolHandle = {
    disposed: { val: false, },
    dispose_fn: fn() {
      self.handles.remove(reg_id)
      if reserved_name is Some(n) {
        self.declared_form_names.remove(n)
      }
      cleanup()
    },
  }
  self.handles[reg_id] = handle
  handle
}

///|
/// Dispose every active imperative tool handle AND every tracked declarative
/// form handle (e.g. on logout or tenant switch), clearing all active and
/// reserved tool names.
pub fn WebMcpRegistry::dispose_all(self : WebMcpRegistry) -> Unit {
  let snapshot : Array[ToolHandle] = []
  for _, handle in self.handles {
    snapshot.push(handle)
  }
  for handle in snapshot {
    handle.dispose()
  }
  self.handles.clear()
  self.active_names.clear()
  self.declared_form_names.clear()
}

///|
/// Validate `base_path` as empty or a strict same-origin path prefix:
/// - Must start with `/`
/// - No control characters, `?`, `#`, `\`, or `%` (prevents `%2e%2e` dot-segment normalization drift)
/// - No empty segments (`//` or trailing `/`) and no `.` or `..` segments
fn is_safe_same_origin_base(base_path : String) -> Bool {
  if base_path == "" {
    return true
  }
  if !base_path.has_prefix("/") || base_path == "/" {
    return false
  }
  for ch in base_path {
    let code = ch.to_int()
    if code < 0x20 ||
      code == 0x7f ||
      ch == '?' ||
      ch == '#' ||
      ch == '\\' ||
      ch == '%' {
      return false
    }
  }
  if base_path.has_suffix("/") {
    return false
  }
  let mut first = true
  for part in base_path.split("/") {
    if first {
      first = false
      continue
    }
    let seg = part.to_owned()
    if seg == "" || seg == "." || seg == ".." {
      return false
    }
  }
  true
}

///|
fn url_hex_char(n : Int32) -> Char {
  if n < 10 {
    Int32::unsafe_to_char('0'.to_int() + n)
  } else {
    Int32::unsafe_to_char('A'.to_int() + (n - 10))
  }
}

///|
fn is_rfc3986_unreserved(b : Byte) -> Bool {
  let v = b.to_int()
  (v >= 'A'.to_int() && v <= 'Z'.to_int()) ||
  (v >= 'a'.to_int() && v <= 'z'.to_int()) ||
  (v >= '0'.to_int() && v <= '9'.to_int()) ||
  v == '-'.to_int() ||
  v == '.'.to_int() ||
  v == '_'.to_int() ||
  v == '~'.to_int()
}

///|
fn percent_encode_component(raw : String) -> String {
  let bytes = @utf8.encode(raw)
  let sb = StringBuilder()
  for b in bytes {
    if is_rfc3986_unreserved(b) {
      sb.write_char(Int32::unsafe_to_char(b.to_int()))
    } else {
      let v = b.to_int()
      sb.write_char('%')
      sb.write_char(url_hex_char((v >> 4) & 0x0f))
      sb.write_char(url_hex_char(v & 0x0f))
    }
  }
  sb.to_string()
}

///|
fn json_scalar_to_string(v : Json) -> String? {
  match v {
    String(s) => Some(s)
    True => Some("true")
    False => Some("false")
    Number(n, ..) =>
      if n.is_nan() || n.is_inf() {
        None
      } else {
        let i = n.to_int()
        if i.to_double() == n {
          Some(i.to_string())
        } else {
          Some(n.to_string())
        }
      }
    _ => None
  }
}

///|
/// Return true ONLY when omitting field `key` from a bodyless query string is
/// provably lossless for an empty array `[]`: i.e., `key` is NOT in `required`
/// AND its JSON Schema property declares `"default": []`.
fn property_defaults_to_empty_array(input_schema : Json, key : String) -> Bool {
  guard input_schema is Object(root) else { return false }
  if root.get("required") is Some(Array(req_arr)) {
    for item in req_arr {
      if item is String(name) && name == key {
        return false
      }
    }
  }
  guard root.get("properties") is Some(Object(props)) else { return false }
  guard props.get(key) is Some(Object(pm)) else { return false }
  match pm.get("default") {
    Some(Array(def_items)) => def_items.is_empty()
    _ => false
  }
}

///|
/// Project a typed `OpSpec` input value onto its same-origin HTTP `(verb, url, body?)`
/// matching `webbit/http`'s `merge_http_input` wire contract:
/// - `{param}` segments are percent-encoded strictly (rejecting empty, `.`, or `..`).
/// - Safe / bodyless methods (`GET`, `HEAD`, `DELETE`) encode remaining scalar/array
///   fields into the URL query string with `body = None`, failing closed when a
///   required array is empty (since URL query strings cannot carry an empty-array marker).
/// - Body methods (`POST`, `PUT`, `PATCH`) send remaining fields as a JSON object body.
pub fn[I, O, E] build_op_http_request(
  spec : @spec.OpSpec[I, O, E],
  input : I,
  base_path~ : String = "",
) -> Result[(@spec.HttpMethod, String, Json?), @spec.Fault] {
  guard spec.http is Some(http_bind) else {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "browser.missing_http_bind",
            message: "operation '\{spec.name}' has no HttpBind",
          },
        ],
        code="browser.missing_http_bind",
        message="operation '\{spec.name}' has no HttpBind",
      ),
    )
  }
  if !is_safe_same_origin_base(base_path) {
    return Err(
      @spec.Fault::validation(
        [
          {
            pointer: "",
            code: "browser.unsafe_base_path",
            message: "base_path must be empty or a normalized same-origin path prefix without '?', '#', '..', or trailing '/'",
          },
        ],
        code="browser.unsafe_base_path",
        message="base_path must be a normalized same-origin path prefix",
      ),
    )
  }
  let segments = match @spec.parse_route_path(http_bind.path) {
    Ok(segs) => segs
    Err(msg) =>
      return Err(
        @spec.Fault::validation(
          [{ pointer: "", code: "browser.invalid_route_path", message: msg, }],
          code="browser.invalid_route_path",
          message=msg,
        ),
      )
  }
  let encoded = spec.input.encode(input)
  guard encoded is Object(fields) else {
    return Err(
      @spec.Fault::validation([
        {
          pointer: "",
          code: "type.expected_object",
          message: "HTTP-bound operation input must encode as a JSON object",
        },
      ]),
    )
  }
  let path_keys : Set[String] = Set([])
  let path_parts : Array[String] = []
  for seg in segments {
    match seg {
      Static(lit) => path_parts.push(lit)
      Param(param) => {
        path_keys.insert(param)
        let raw_val = match fields.get(param) {
          Some(v) =>
            match json_scalar_to_string(v) {
              Some(s) => s
              None =>
                return Err(
                  @spec.Fault::validation([
                    {
                      pointer: @schema.join_pointer("", param),
                      code: "browser.non_scalar_path_param",
                      message: "path parameter '\{param}' must be a finite scalar value",
                    },
                  ]),
                )
            }
          None =>
            return Err(
              @spec.Fault::validation([
                {
                  pointer: @schema.join_pointer("", param),
                  code: "field.required",
                  message: "missing required path parameter '\{param}'",
                },
              ]),
            )
        }
        if raw_val == "" || raw_val == "." || raw_val == ".." {
          return Err(
            @spec.Fault::validation([
              {
                pointer: @schema.join_pointer("", param),
                code: "browser.invalid_path_param",
                message: "path parameter '\{param}' must not be empty, '.', or '..'",
              },
            ]),
          )
        }
        path_parts.push(percent_encode_component(raw_val))
      }
    }
  }
  let concrete_path = if path_parts.is_empty() {
    if base_path == "" {
      "/"
    } else {
      base_path
    }
  } else {
    "\{base_path}/" + path_parts.join("/")
  }

  let uses_body = http_bind.verb == Post ||
    http_bind.verb == Put ||
    http_bind.verb == Patch
  if uses_body {
    let body_map : Map[String, Json] = Map([])
    for k, v in fields {
      if !path_keys.contains(k) {
        body_map[k] = v
      }
    }
    Ok((http_bind.verb, concrete_path, Some(Json::object(body_map))))
  } else {
    let input_schema = spec.input.json_schema()
    let query_parts : Array[String] = []
    for k, v in fields {
      if path_keys.contains(k) {
        continue
      }
      let enc_k = percent_encode_component(k)
      match v {
        Array(items) => {
          if items.is_empty() &&
            !property_defaults_to_empty_array(input_schema, k) {
            return Err(
              @spec.Fault::validation(
                [
                  {
                    pointer: @schema.join_pointer("", k),
                    code: "browser.unrepresentable_empty_array",
                    message: "empty array field '\{k}' cannot be encoded losslessly in a URL query string unless it defaults to []",
                  },
                ],
                code="browser.unrepresentable_empty_array",
                message="empty array cannot be represented losslessly in URL query string",
              ),
            )
          }
          for item in items {
            match json_scalar_to_string(item) {
              Some(s) =>
                query_parts.push("\{enc_k}=\{percent_encode_component(s)}")
              None =>
                return Err(
                  @spec.Fault::validation([
                    {
                      pointer: @schema.join_pointer("", k),
                      code: "browser.unrepresentable_query_param",
                      message: "query array field '\{k}' contains non-scalar or non-finite item",
                    },
                  ]),
                )
            }
          }
        }
        other =>
          match json_scalar_to_string(other) {
            Some(s) =>
              query_parts.push("\{enc_k}=\{percent_encode_component(s)}")
            None =>
              return Err(
                @spec.Fault::validation([
                  {
                    pointer: @schema.join_pointer("", k),
                    code: "browser.unrepresentable_query_param",
                    message: "query field '\{k}' cannot be encoded as a URL query parameter",
                  },
                ]),
              )
          }
      }
    }
    let full_url = if query_parts.is_empty() {
      concrete_path
    } else {
      "\{concrete_path}?" + query_parts.join("&")
    }
    Ok((http_bind.verb, full_url, None))
  }
}

///|
/// Parse an RFC 9457 `application/problem+json` response into a structured
/// `@spec.Fault`, falling back cleanly to a status-derived `Fault` when the
/// body is absent or non-JSON (such as a proxy 502 page).
pub fn parse_fault_json(status : Int32, raw_opt : Json?) -> @spec.Fault {
  if raw_opt is Some(raw) {
    if @spec.Fault::from_json(raw, fallback_status=status) is Some(fault) {
      return fault
    }
  }
  match @spec.FaultCategory::from_http_status(status) {
    Validation =>
      @spec.Fault::validation(
        [],
        code="http.validation_failed",
        message="HTTP \{status} validation error",
      )
    Unauthorized =>
      @spec.Fault::unauthorized("HTTP \{status} authentication required")
    Forbidden => @spec.Fault::forbidden("HTTP \{status} forbidden")
    NotFound =>
      @spec.Fault::not_found(
        code="http.not_found",
        message="HTTP \{status} not found",
      )
    MethodNotAllowed => @spec.Fault::method_not_allowed([])
    Conflict =>
      @spec.Fault::conflict(
        code="http.conflict",
        message="HTTP \{status} conflict",
      )
    RateLimited =>
      @spec.Fault::rate_limited(
        "HTTP \{status} rate limited",
        code="http.rate_limited",
      )
    Transient =>
      @spec.Fault::transient(
        code="http.transient",
        message="HTTP \{status} transient server error",
      )
    Internal => @spec.Fault::internal("HTTP \{status} internal server error")
  }
}

///|
/// Parse a UTF-8 JSON string into `Json?` without raising (shared helper for
/// JS FFI bridges and pure tests).
pub fn parse_json_opt(raw : String) -> Json? {
  try @json.parse(raw) catch {
    _ => None
  } noraise {
    v => Some(v)
  }
}

///|
fn build_fetch_headers(
  verb : @spec.HttpMethod,
  effect : @spec.Effect,
  csrf_token : String?,
  idempotency_key : String?,
) -> Array[(String, String)] {
  let headers : Array[(String, String)] = [("accept", "application/json")]
  if !verb.is_safe() {
    if csrf_token is Some(tok) {
      let trimmed = tok.trim().to_owned()
      if trimmed != "" {
        headers.push(("x-csrf-token", trimmed))
      }
    }
  }
  if effect != ReadOnly {
    if idempotency_key is Some(k) {
      let trimmed = k.trim().to_owned()
      if trimmed != "" {
        headers.push(("idempotency-key", trimmed))
      }
    }
  }
  headers
}

///|
/// Shared response decoder for `register_server_tool` and `attach_declarative_form`.
/// Requires `status == expected_status` and takes the empty-object path ONLY
/// when `expected_status == 204`.
fn[O] decode_server_response(
  op_name : String,
  expected_status : Int32,
  output_schema : @schema.Schema[O],
  res : Result[(Int32, Json?), String],
) -> Result[O, @spec.Fault] {
  match res {
    Err(net_msg) =>
      Err(@spec.Fault::transient(code="browser.network_error", message=net_msg))
    Ok((status, body_opt)) =>
      if status == expected_status {
        let decode_target = if expected_status == 204 {
          Json::object(Map([]))
        } else {
          match body_opt {
            Some(j) => j
            None =>
              return Err(
                @spec.Fault::internal(
                  "expected JSON response body for HTTP \{status}",
                  code="browser.invalid_response",
                ),
              )
          }
        }
        match output_schema.decode(decode_target) {
          Ok(out_val) => Ok(out_val)
          Err(_) =>
            Err(
              @spec.Fault::internal(
                "server response did not match output schema for '\{op_name}'",
                code="browser.output_decode",
              ),
            )
        }
      } else if status >= 200 && status < 300 {
        Err(
          @spec.Fault::internal(
            "unexpected HTTP status \{status} for '\{op_name}' (expected \{expected_status})",
            code="browser.unexpected_status",
          ),
        )
      } else {
        Err(parse_fault_json(status, body_opt))
      }
  }
}

///|
fn[I, O, E] validate_server_tool_spec(
  spec : @spec.OpSpec[I, O, E],
  base_path : String,
) -> Result[(String, @spec.WebMcpBind, @spec.HttpBind), String] {
  guard spec.webmcp is Some(wm) else {
    return Err(
      "operation '\{spec.name}' does not opt into WebMCP (webmcp is None)",
    )
  }
  guard spec.http is Some(http_bind) else {
    return Err(
      "operation '\{spec.name}' requires HttpBind to register as a server-backed WebMCP tool",
    )
  }
  if !is_safe_same_origin_base(base_path) {
    return Err(
      "base_path must be empty or a normalized same-origin path prefix without '?', '#', '..', or trailing '/'",
    )
  }
  if http_bind.verb == Head || http_bind.verb == Options {
    return Err(
      "operation '\{spec.name}' with \{http_bind.verb.as_str()} verb cannot return a WebMCP tool output body",
    )
  }
  if spec.effect != ReadOnly && http_bind.verb.is_safe() {
    return Err(
      "non-ReadOnly operation '\{spec.name}' cannot bind to safe HTTP method \{http_bind.verb.as_str()}",
    )
  }
  if wm.auto_submit && spec.effect != ReadOnly {
    return Err(
      "WebMCP auto_submit=true is forbidden on non-ReadOnly operation '\{spec.name}'",
    )
  }
  if spec.input.contains_secret() || spec.output.contains_secret() {
    return Err(
      "WebMCP tool cannot expose operation '\{spec.name}' containing secret (writeOnly) fields",
    )
  }
  if !spec.input.is_object() || spec.input.is_dynamic_map() {
    return Err(
      "WebMCP server tool '\{spec.name}' input schema must be a fixed object",
    )
  }
  let segments = match @spec.parse_route_path(http_bind.path) {
    Ok(segs) => segs
    Err(msg) => return Err(msg)
  }
  let path_params : Set[String] = Set([])
  for seg in segments {
    if seg is Param(p) {
      path_params.insert(p)
      if !spec.input.has_scalar_property(p) {
        return Err(
          "path parameter '{\{p}}' on '\{spec.name}' must be a scalar top-level input field",
        )
      }
    }
  }
  let uses_body = http_bind.verb == Post ||
    http_bind.verb == Put ||
    http_bind.verb == Patch
  if !uses_body {
    let bad_query = spec.input.unrepresentable_query_properties(path_params)
    if !bad_query.is_empty() {
      return Err(
        "operation '\{spec.name}' has non-query-representable field '\{bad_query[0]}' on \{http_bind.verb.as_str()} route",
      )
    }
  }
  let tool_name = wm.resolved_name(spec.name)
  if !@core.is_wire_safe_tool_name(tool_name) {
    return Err(
      "WebMCP tool name '\{tool_name}' is not wire-safe (1..64 [A-Za-z0-9_-])",
    )
  }
  Ok((tool_name, wm, http_bind))
}

///|
/// Register a server-backed `OpSpec[I, O, E]` as an imperative W3C WebMCP tool
/// backed by same-origin typed JSON `fetch`.
///
/// Enforces all Phase 2 D3 + M7 `verify` runtime fail-closed gates, rolls back
/// active registration automatically if the browser's `registerTool` Promise
/// rejects asynchronously, and settles agent Promises before notifying UI
/// observers.
pub fn[I, O, E] WebMcpRegistry::register_server_tool(
  self : WebMcpRegistry,
  spec : @spec.OpSpec[I, O, E],
  fetcher : &FetchHost,
  csrf_token~ : () -> String?,
  idempotency_key~ : () -> String? = () => None,
  base_path~ : String = "",
  on_result~ : (Result[O, @spec.Fault]) -> Unit = _ => (),
  on_register_error~ : (String) -> Unit = _ => (),
) -> Result[ToolHandle, String] {
  let (tool_name, wm, http_bind) = match
    validate_server_tool_spec(spec, base_path) {
    Ok(v) => v
    Err(msg) => return Err(msg)
  }
  if self.active_names.contains(tool_name) ||
    self.declared_form_names.contains(tool_name) {
    return Err(
      "duplicate WebMCP tool name '\{tool_name}' in document (already registered)",
    )
  }
  if !self.host.is_available() {
    return Err("WebMCP modelContext is unavailable in this environment")
  }

  let descriptor = ToolDescriptor::new(
    name=tool_name,
    description=wm.title.unwrap_or(spec.summary),
    input_schema=spec.input.json_schema(),
    read_only=spec.effect == ReadOnly,
    idempotent=spec.idempotent,
    destructive=spec.effect == Destructive,
  )

  let expected_status = http_bind.success_status
  let execute = fn(
    raw_args : Json,
    on_done : (Result[Json, @spec.Fault]) -> Unit,
  ) {
    let decoded_input = match spec.input.decode(raw_args) {
      Ok(v) => v
      Err(errs) => {
        let f = @spec.Fault::validation(errs)
        on_done(Err(f))
        on_result(Err(f))
        return
      }
    }
    let (verb, url, body) = match
      build_op_http_request(spec, decoded_input, base_path~) {
      Ok(built) => built
      Err(f) => {
        on_done(Err(f))
        on_result(Err(f))
        return
      }
    }
    let headers = build_fetch_headers(
      verb,
      spec.effect,
      csrf_token(),
      idempotency_key(),
    )
    fetcher.fetch_json(verb, url, headers, body, fn(res) {
      match
        decode_server_response(spec.name, expected_status, spec.output, res) {
        Ok(out_val) => {
          // Always settle agent Promise BEFORE UI observer so observer throws cannot strand it.
          on_done(Ok(spec.output.encode(out_val)))
          on_result(Ok(out_val))
        }
        Err(fault) => {
          on_done(Err(fault))
          on_result(Err(fault))
        }
      }
    })
  }

  let reg_id = self.next_reg_id
  self.next_reg_id += 1
  let disposed_flag : Ref[Bool] = { val: false, }
  let on_async_error = fn(err_msg : String) {
    if !disposed_flag.val {
      disposed_flag.val = true
      if self.active_names.get(tool_name) == Some(reg_id) {
        self.active_names.remove(tool_name)
      }
      self.handles.remove(reg_id)
      on_register_error(err_msg)
      on_result(
        Err(
          @spec.Fault::forbidden(err_msg, code="webmcp.registration_rejected"),
        ),
      )
    }
  }

  match self.host.register(descriptor, execute, on_async_error) {
    Err(err) => Err(err)
    Ok(host_dispose) => {
      if disposed_flag.val {
        host_dispose()
        return Err("WebMCP registration rejected")
      }
      self.active_names[tool_name] = reg_id
      let handle : ToolHandle = {
        disposed: disposed_flag,
        dispose_fn: fn() {
          if self.active_names.get(tool_name) == Some(reg_id) {
            self.active_names.remove(tool_name)
          }
          self.handles.remove(reg_id)
          host_dispose()
        },
      }
      self.handles[reg_id] = handle
      Ok(handle)
    }
  }
}

///|
/// Register a pure client-side (tab-local) WebMCP tool sharing the same
/// `@schema.Schema[I]` / `@schema.Schema[O]` validation and redaction model,
/// with zero backend network round-trip.
pub fn[I, O] WebMcpRegistry::register_client_tool(
  self : WebMcpRegistry,
  name~ : String,
  description~ : String,
  input~ : @schema.Schema[I],
  output~ : @schema.Schema[O],
  read_only~ : Bool = true,
  idempotent~ : Bool = true,
  destructive~ : Bool = false,
  on_register_error~ : (String) -> Unit = _ => (),
  run : (I) -> Result[O, @spec.Fault],
) -> Result[ToolHandle, String] {
  if read_only && destructive {
    return Err(
      "WebMCP client tool '\{name}' cannot be both read_only and destructive",
    )
  }
  if !@core.is_wire_safe_tool_name(name) {
    return Err(
      "WebMCP client tool name '\{name}' is not wire-safe (1..64 [A-Za-z0-9_-])",
    )
  }
  if input.contains_secret() || output.contains_secret() {
    return Err(
      "WebMCP client tool '\{name}' cannot carry secret (writeOnly) fields",
    )
  }
  if !input.is_object() || input.is_dynamic_map() {
    return Err(
      "WebMCP client tool '\{name}' input schema must be a fixed object",
    )
  }
  if self.active_names.contains(name) || self.declared_form_names.contains(name) {
    return Err(
      "duplicate WebMCP tool name '\{name}' in document (already registered)",
    )
  }
  if !self.host.is_available() {
    return Err("WebMCP modelContext is unavailable in this environment")
  }
  let descriptor = ToolDescriptor::new(
    name~,
    description~,
    input_schema=input.json_schema(),
    read_only~,
    idempotent~,
    destructive~,
  )
  let execute = fn(
    raw_args : Json,
    on_done : (Result[Json, @spec.Fault]) -> Unit,
  ) {
    match input.decode(raw_args) {
      Err(errs) => on_done(Err(@spec.Fault::validation(errs)))
      Ok(decoded) =>
        match run(decoded) {
          Ok(out_val) => on_done(Ok(output.encode(out_val)))
          Err(fault) => on_done(Err(fault))
        }
    }
  }
  let reg_id = self.next_reg_id
  self.next_reg_id += 1
  let disposed_flag : Ref[Bool] = { val: false, }
  let on_async_error = fn(err_msg : String) {
    if !disposed_flag.val {
      disposed_flag.val = true
      if self.active_names.get(name) == Some(reg_id) {
        self.active_names.remove(name)
      }
      self.handles.remove(reg_id)
      on_register_error(err_msg)
    }
  }
  match self.host.register(descriptor, execute, on_async_error) {
    Err(err) => Err(err)
    Ok(host_dispose) => {
      if disposed_flag.val {
        host_dispose()
        return Err("WebMCP registration rejected")
      }
      self.active_names[name] = reg_id
      let handle : ToolHandle = {
        disposed: disposed_flag,
        dispose_fn: fn() {
          if self.active_names.get(name) == Some(reg_id) {
            self.active_names.remove(name)
          }
          self.handles.remove(reg_id)
          host_dispose()
        },
      }
      self.handles[reg_id] = handle
      Ok(handle)
    }
  }
}
