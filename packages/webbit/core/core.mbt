///|
/// Trusted transport credential mode stamped exclusively by framework ingress.
#derive(Debug, Eq)
pub(all) enum CredentialMode {
  BearerToken
  SessionCookieCsrfVerified
  StdioLauncher
}

///|
/// Identity returned by a user-implemented `Authenticator` before the framework
/// stamps `CredentialMode` and enforces transport security gates.
#derive(Debug, Eq)
pub struct Identity {
  subject : String
  tenant : String
  scopes : Array[String]
}

///|
pub fn Identity::new(
  subject~ : String,
  tenant~ : String = "default",
  scopes~ : Array[String] = [],
) -> Identity {
  { subject, tenant, scopes, }
}

///|
/// Credential source reported by an `Authenticator`.
#derive(Debug, Eq)
pub(all) enum AuthVia {
  Bearer
  Cookie
}

///|
/// Checked authorization failure raised by `Policy::grant` or returned by `Authenticator`.
#derive(Debug, Eq)
pub(all) suberror PolicyError {
  Unauthenticated(String)
  Forbidden(String)
}

///|
pub impl @spec.IntoFault for PolicyError with fn fault(self) {
  match self {
    Unauthenticated(msg) => @spec.Fault::unauthorized(msg)
    Forbidden(msg) => @spec.Fault::forbidden(msg)
  }
}

///|
/// Single unambiguous result from `Authenticator::authenticate`.
#derive(Debug, Eq)
pub(all) enum AuthResult {
  Anonymous
  Authenticated(Identity, via~ : AuthVia)
  Invalid(PolicyError)
}

///|
/// Read-only request view passed to `Authenticator::authenticate`.
pub struct AuthInput {
  verb : @spec.HttpMethod
  path : String
  priv headers : Array[(String, String)]
}

///|
pub fn AuthInput::new(
  verb : @spec.HttpMethod,
  path : String,
  headers : Array[(String, String)],
) -> AuthInput {
  let normalized = headers.map(pair => (pair.0.to_lower(), pair.1))
  { verb, path, headers: normalized, }
}

///|
pub fn AuthInput::header(self : AuthInput, name : String) -> String? {
  let key = name.to_lower()
  for pair in self.headers {
    if pair.0 == key {
      return Some(pair.1)
    }
  }
  None
}

///|
pub fn AuthInput::headers_all(self : AuthInput, name : String) -> Array[String] {
  let key = name.to_lower()
  let out : Array[String] = []
  for pair in self.headers {
    if pair.0 == key {
      out.push(pair.1)
    }
  }
  out
}

///|
/// Core ingress authentication trait shared by HTTP and MCP Streamable HTTP.
pub(open) trait Authenticator {
  async fn authenticate(Self, AuthInput) -> AuthResult
}

///|
/// Verified caller identity stamped by framework ingress (read-only outside core).
#derive(Debug, Eq)
pub struct Principal {
  subject : String
  tenant : String
  scopes : Array[String]
  credential_mode : CredentialMode
}

///|
pub fn Principal::from_bearer(identity : Identity) -> Principal {
  {
    subject: identity.subject,
    tenant: identity.tenant,
    scopes: identity.scopes,
    credential_mode: BearerToken,
  }
}

///|
pub fn Principal::from_cookie_csrf_verified(identity : Identity) -> Principal {
  {
    subject: identity.subject,
    tenant: identity.tenant,
    scopes: identity.scopes,
    credential_mode: SessionCookieCsrfVerified,
  }
}

///|
pub fn Principal::from_stdio_launcher(
  subject~ : String,
  tenant~ : String = "default",
  scopes~ : Array[String] = [],
) -> Principal {
  { subject, tenant, scopes, credential_mode: StdioLauncher, }
}

///|
/// Explicit authorization boundary: `access` drives both runtime gating and
/// discovery filtering; `grant_fn` builds the handler's typed capability `C`.
pub struct Policy[Env, C] {
  access : @spec.Access
  priv grant_fn : async (Env, Principal?) -> C raise PolicyError
}

///|
/// Public policy allowing anonymous and authenticated callers with `Unit` capability.
pub fn[Env] Policy::public_unit() -> Policy[Env, Unit] {
  { access: Public, grant_fn: (_, _) => (), }
}

///|
/// Public policy allowing anonymous callers while constructing a typed capability `C`.
pub fn[Env, C] Policy::public_with(
  grant : async (Env, Principal?) -> C raise PolicyError,
) -> Policy[Env, C] {
  { access: Public, grant_fn: grant, }
}

///|
/// Authenticated policy checking required `scopes` pre-decode and constructing `C`.
pub fn[Env, C] Policy::authenticated(
  scopes~ : Array[String] = [],
  grant~ : async (Env, Principal) -> C raise PolicyError,
) -> Policy[Env, C] {
  {
    access: Authenticated(scopes),
    grant_fn: (env, principal_opt) => {
      match principal_opt {
        None => raise Unauthenticated("authentication required")
        Some(p) => grant(env, p)
      }
    },
  }
}

///|
/// Stock scope-only policy that yields the verified `Principal` directly.
pub fn[Env] Policy::require_scopes(
  scopes : Array[String],
) -> Policy[Env, Principal] {
  Policy::authenticated(scopes~, grant=(_, p) => p)
}

///|
/// Typed replay scope avoiding string-delimiter injection.
#derive(Debug, Eq, Hash)
pub struct ReplayScope {
  tenant : String
  subject : String
  op_name : String
  key : String
}

///|
pub fn ReplayScope::new(
  tenant~ : String,
  subject~ : String,
  op_name~ : String,
  key~ : String,
) -> ReplayScope {
  { tenant, subject, op_name, key, }
}

///|
/// Opaque lease granted by `IdempotencyStore::begin` for an in-flight execution.
#derive(Debug, Eq)
pub struct ReplayLease {
  scope : ReplayScope
  priv token : Int64
}

///|
/// Stored replay output keyed by SHA-256 canonical input fingerprint (no raw secrets).
#derive(Debug, Eq)
pub struct StoredReplay {
  digest_sha256 : String
  output : Json
}

///|
pub fn StoredReplay::new(
  digest_sha256~ : String,
  output~ : Json,
) -> StoredReplay {
  { digest_sha256, output, }
}

///|
#derive(Debug, Eq)
pub(all) enum BeginReplay {
  Claimed(ReplayLease)
  Replay(StoredReplay)
  InFlight
  DigestMismatch
}

///|
/// Atomic lease-based core trait for cross-transport idempotency storage.
pub(open) trait IdempotencyStore {
  async fn begin(Self, ReplayScope, String, Int32) -> BeginReplay
  async fn complete(Self, ReplayLease, StoredReplay) -> Unit
  async fn abort(Self, ReplayLease) -> Unit nocancel
}

///|
priv enum MemorySlot {
  Running(String, Int64)
  Done(StoredReplay)
}

///|
/// Zero-dependency atomic in-memory `IdempotencyStore` for deterministic tests.
pub struct MemoryIdempotencyStore {
  priv slots : Map[ReplayScope, MemorySlot]
  priv mut next_token : Int64
}

///|
pub fn MemoryIdempotencyStore::new() -> MemoryIdempotencyStore {
  { slots: Map([]), next_token: 1L, }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn begin(
  self,
  scope,
  digest_sha256,
  _ttl_ms,
) {
  match self.slots.get(scope) {
    Some(Done(stored)) =>
      if stored.digest_sha256 == digest_sha256 {
        Replay(stored)
      } else {
        DigestMismatch
      }
    Some(Running(in_flight_digest, _)) =>
      if in_flight_digest == digest_sha256 {
        InFlight
      } else {
        DigestMismatch
      }
    None => {
      let token = self.next_token
      self.next_token += 1L
      self.slots[scope] = Running(digest_sha256, token)
      Claimed({ scope, token, })
    }
  }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn complete(
  self,
  lease,
  stored,
) {
  match self.slots.get(lease.scope) {
    Some(Running(_, token)) if token == lease.token =>
      self.slots[lease.scope] = Done(stored)
    _ => ()
  }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn abort(self, lease) {
  match self.slots.get(lease.scope) {
    Some(Running(_, token)) if token == lease.token =>
      self.slots.remove(lease.scope)
    _ => ()
  }
}

///|
/// Machine-readable execution trace emitted for every invocation (redacted).
#derive(Debug, Eq)
pub struct TraceEvent {
  op_name : String
  subject : String?
  redacted_input : Json?
  succeeded : Bool
  replayed : Bool
  fault_code : String?
}

///|
pub(open) trait TraceSink {
  fn emit(Self, TraceEvent) -> Unit
}

///|
pub struct MemoryTraceSink {
  events : Array[TraceEvent]
}

///|
pub fn MemoryTraceSink::new() -> MemoryTraceSink {
  { events: [], }
}

///|
pub impl TraceSink for MemoryTraceSink with fn emit(self, event) {
  self.events.push(event)
}

///|
#derive(Debug, Eq)
pub struct VerifyIssue {
  op_name : String
  code : String
  message : String
}

///|
/// Read-only public metadata view for discovery, OpenAPI, MCP, and `/llms.txt`.
#derive(Debug, Eq)
pub struct OpMeta {
  name : String
  toolset : String
  summary : String
  access : @spec.Access
  effect : @spec.Effect
  idempotent : Bool
  input_schema : Json
  output_schema : Json
  http : @spec.HttpBind?
  mcp : @spec.McpBind?
  fault_catalog : Array[@spec.Fault]
}

///|
/// Server-scoped runtime infrastructure wired once per server / harness.
pub struct RuntimeDeps {
  idempotency : &IdempotencyStore?
  trace : &TraceSink?
  replay_ttl_ms : Int32
}

///|
pub fn RuntimeDeps::default() -> RuntimeDeps {
  { idempotency: None, trace: None, replay_ttl_ms: 86_400_000, }
}

///|
pub fn RuntimeDeps::new(
  idempotency? : &IdempotencyStore,
  trace? : &TraceSink,
  replay_ttl_ms~ : Int32 = 86_400_000,
) -> RuntimeDeps {
  { idempotency, trace, replay_ttl_ms, }
}

///|
/// Per-request metadata carried into `App::invoke`.
#derive(Debug, Eq)
pub struct RequestMeta {
  replay_key : String?
}

///|
pub fn RequestMeta::default() -> RequestMeta {
  { replay_key: None, }
}

///|
pub fn RequestMeta::new(replay_key? : String) -> RequestMeta {
  { replay_key, }
}

///|
/// Opaque, type-erased operation stored in `App[Env]`.
pub struct Op[Env] {
  meta : OpMeta
  priv call_erased : async (Env, Principal?, Json, RuntimeDeps, RequestMeta) -> Result[
    Json,
    @spec.Fault,
  ]
  priv self_check : (Bool, Array[String]) -> Array[VerifyIssue]
}

///|
pub fn[Env] Op::meta(self : Op[Env]) -> OpMeta {
  self.meta
}

///|
fn emit_trace(sink : &TraceSink?, event : TraceEvent) -> Unit {
  if sink is Some(s) {
    s.emit(event)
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
/// Canonical bounded generic constructor tying `OpSpec[I, O, E]`, `Policy[Env, C]`,
/// and narrow handler `async (C, I) -> O raise E` into an erased `Op[Env]`.
pub fn[Env, C, I : Eq, O : Eq, E : Error + @spec.IntoFault] bind(
  spec : @spec.OpSpec[I, O, E],
  policy : Policy[Env, C],
  run : async (C, I) -> O raise E,
) -> Op[Env] {
  let fault_catalog = spec.error_samples.map(e => @spec.IntoFault::fault(e))
  let meta : OpMeta = {
    name: spec.name,
    toolset: spec.toolset,
    summary: spec.summary,
    access: policy.access,
    effect: spec.effect,
    idempotent: spec.idempotent,
    input_schema: spec.input.json_schema(),
    output_schema: spec.output.json_schema(),
    http: spec.http,
    mcp: spec.mcp,
    fault_catalog,
  }
  let self_check = fn(
    strict : Bool,
    all_op_names : Array[String],
  ) -> Array[VerifyIssue] {
    let issues : Array[VerifyIssue] = []
    if (spec.http is Some(_) || spec.mcp is Some(_)) && !spec.input.is_object() {
      issues.push({
        op_name: spec.name,
        code: "verify.non_object_input",
        message: "HTTP and MCP bound operations must declare an object root input schema",
      })
    }
    if spec.http is Some(http) {
      for param in extract_path_params(http.path) {
        if !spec.input.has_scalar_property(param) {
          issues.push({
            op_name: spec.name,
            code: "verify.unbound_path_param",
            message: "path parameter '{\{param}}' must exist as a scalar top-level field in input schema",
          })
        }
      }
    }
    if strict && spec.input_samples.length() == 0 {
      issues.push({
        op_name: spec.name,
        code: "verify.missing_input_sample",
        message: "strict verification requires at least one input sample",
      })
    }
    if strict && spec.output_samples.length() == 0 {
      issues.push({
        op_name: spec.name,
        code: "verify.missing_output_sample",
        message: "strict verification requires at least one output sample",
      })
    }
    for sample in spec.input_samples {
      let encoded = spec.input.encode(sample)
      match spec.input.decode(encoded) {
        Ok(decoded) =>
          if decoded != sample {
            issues.push({
              op_name: spec.name,
              code: "verify.input_roundtrip_mismatch",
              message: "input sample did not round-trip identically",
            })
          }
        Err(_) =>
          issues.push({
            op_name: spec.name,
            code: "verify.input_roundtrip_failed",
            message: "encoded input sample failed schema decoding",
          })
      }
    }
    for sample in spec.output_samples {
      let encoded = spec.output.encode(sample)
      match spec.output.decode(encoded) {
        Ok(decoded) =>
          if decoded != sample {
            issues.push({
              op_name: spec.name,
              code: "verify.output_roundtrip_mismatch",
              message: "output sample did not round-trip identically",
            })
          }
        Err(_) =>
          issues.push({
            op_name: spec.name,
            code: "verify.output_roundtrip_failed",
            message: "encoded output sample failed schema decoding",
          })
      }
    }
    let seen_codes : Array[String] = []
    for f in fault_catalog {
      if f.code.trim().to_owned() == "" {
        issues.push({
          op_name: spec.name,
          code: "verify.empty_fault_code",
          message: "fault sample has an empty code",
        })
      } else if seen_codes.contains(f.code) {
        issues.push({
          op_name: spec.name,
          code: "verify.duplicate_fault_code",
          message: "duplicate fault code '\{f.code}' in error samples",
        })
      } else {
        seen_codes.push(f.code)
      }
      if f.hint is None {
        issues.push({
          op_name: spec.name,
          code: "verify.missing_fault_hint",
          message: "fault '\{f.code}' should provide a remediation hint",
        })
      }
      for suggested in f.suggested_ops {
        if !all_op_names.contains(suggested) {
          issues.push({
            op_name: spec.name,
            code: "verify.unknown_suggested_op",
            message: "fault '\{f.code}' suggests unregistered op '\{suggested}'",
          })
        }
      }
    }
    issues
  }
  let call_erased : async (Env, Principal?, Json, RuntimeDeps, RequestMeta) -> Result[
    Json,
    @spec.Fault,
  ] = async fn(env, principal_opt, raw_json, deps, req) {
    let subject_opt = match principal_opt {
      Some(p) => Some(p.subject)
      None => None
    }
    match policy.access {
      Public => ()
      Authenticated(req_scopes) =>
        match principal_opt {
          None => {
            let fault = @spec.Fault::unauthorized(
              "authentication required for '\{spec.name}'",
            )
            emit_trace(deps.trace, {
              op_name: spec.name,
              subject: None,
              redacted_input: None,
              succeeded: false,
              replayed: false,
              fault_code: Some(fault.code),
            })
            return Err(fault)
          }
          Some(p) =>
            for req_scope in req_scopes {
              if !p.scopes.contains(req_scope) {
                let fault = @spec.Fault::forbidden(
                  "missing scope '\{req_scope}'",
                  required_scope=req_scope,
                )
                emit_trace(deps.trace, {
                  op_name: spec.name,
                  subject: Some(p.subject),
                  redacted_input: None,
                  succeeded: false,
                  replayed: false,
                  fault_code: Some(fault.code),
                })
                return Err(fault)
              }
            }
        }
    }

    let cap = (policy.grant_fn)(env, principal_opt) catch {
      e => {
        let fault = @spec.IntoFault::fault(e)
        emit_trace(deps.trace, {
          op_name: spec.name,
          subject: subject_opt,
          redacted_input: None,
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        return Err(fault)
      }
    }

    let input = match spec.input.decode(raw_json) {
      Err(field_errors) => {
        let fault = @spec.Fault::validation(field_errors)
        emit_trace(deps.trace, {
          op_name: spec.name,
          subject: subject_opt,
          redacted_input: None,
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        return Err(fault)
      }
      Ok(v) => v
    }
    let redacted_in = spec.input.redact(input)

    let active_lease : (ReplayLease, String, &IdempotencyStore)? = match
      req.replay_key {
      None => None
      Some(key) =>
        match deps.idempotency {
          None => {
            let fault = @spec.Fault::internal(
              "replay_key supplied but no IdempotencyStore is configured",
              code="idempotency.store_not_configured",
              hint="Configure RuntimeDeps with an IdempotencyStore before accepting replay keys.",
            )
            emit_trace(deps.trace, {
              op_name: spec.name,
              subject: subject_opt,
              redacted_input: Some(redacted_in),
              succeeded: false,
              replayed: false,
              fault_code: Some(fault.code),
            })
            return Err(fault)
          }
          Some(store) => {
            let (tenant, subject) = match principal_opt {
              Some(p) => (p.tenant, p.subject)
              None => ("anonymous", "anonymous")
            }
            let scope = ReplayScope::new(
              tenant~,
              subject~,
              op_name=spec.name,
              key~,
            )
            let digest_sha256 = canonical_json_sha256(spec.input.encode(input))
            match store.begin(scope, digest_sha256, deps.replay_ttl_ms) {
              Replay(stored) => {
                emit_trace(deps.trace, {
                  op_name: spec.name,
                  subject: subject_opt,
                  redacted_input: Some(redacted_in),
                  succeeded: true,
                  replayed: true,
                  fault_code: None,
                })
                return Ok(stored.output)
              }
              DigestMismatch => {
                let fault = @spec.Fault::conflict(
                  code="idempotency.digest_mismatch",
                  message="replay key reused with different arguments",
                  retryable=false,
                  hint="Generate a fresh idempotency key for different arguments.",
                )
                emit_trace(deps.trace, {
                  op_name: spec.name,
                  subject: subject_opt,
                  redacted_input: Some(redacted_in),
                  succeeded: false,
                  replayed: false,
                  fault_code: Some(fault.code),
                })
                return Err(fault)
              }
              InFlight => {
                let fault = @spec.Fault::conflict(
                  code="idempotency.in_flight",
                  message="an identical request with this replay key is currently in progress",
                  retryable=true,
                  retry_after_ms=1000,
                  hint="Wait briefly and retry with the same idempotency key.",
                )
                emit_trace(deps.trace, {
                  op_name: spec.name,
                  subject: subject_opt,
                  redacted_input: Some(redacted_in),
                  succeeded: false,
                  replayed: false,
                  fault_code: Some(fault.code),
                })
                return Err(fault)
              }
              Claimed(lease) => Some((lease, digest_sha256, store))
            }
          }
        }
    }

    let mut lease_settled = false
    defer (if !lease_settled && active_lease is Some((lease, _, store)) {
      store.abort(lease)
    })

    let outcome : Result[O, @spec.Fault] = try run(cap, input) catch {
      e => Err(@spec.IntoFault::fault(e))
    } noraise {
      out => Ok(out)
    }

    match outcome {
      Err(fault) => {
        if active_lease is Some((lease, _, store)) {
          store.abort(lease)
          lease_settled = true
        }
        emit_trace(deps.trace, {
          op_name: spec.name,
          subject: subject_opt,
          redacted_input: Some(redacted_in),
          succeeded: false,
          replayed: false,
          fault_code: Some(fault.code),
        })
        Err(fault)
      }
      Ok(out) => {
        let encoded = spec.output.encode(out)
        if active_lease is Some((lease, digest_sha256, store)) {
          store.complete(lease, { digest_sha256, output: encoded, })
          lease_settled = true
        }
        emit_trace(deps.trace, {
          op_name: spec.name,
          subject: subject_opt,
          redacted_input: Some(redacted_in),
          succeeded: true,
          replayed: false,
          fault_code: None,
        })
        Ok(encoded)
      }
    }
  }
  { meta, call_erased, self_check, }
}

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
/// Core Sans-IO application registry and dispatcher.
pub struct App[Env] {
  priv ops : Array[Op[Env]]
  priv raw_routes : Array[RawRouteDecl]
}

///|
pub fn[Env] App::new() -> App[Env] {
  { ops: [], raw_routes: [], }
}

///|
pub fn[Env] App::add(self : App[Env], op : Op[Env]) -> Unit {
  self.ops.push(op)
}

///|
pub fn[Env] App::register_raw_decl(
  self : App[Env],
  decl : RawRouteDecl,
) -> Unit {
  self.raw_routes.push(decl)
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
  let seen_names : Array[String] = []
  let seen_mcp_names : Array[String] = []
  let seen_http_routes : Array[(@spec.HttpMethod, String)] = []
  let all_op_names = self.ops.map(op => op.meta.name)

  for op in self.ops {
    let m = op.meta
    if m.name.trim().to_owned() == "" {
      issues.push({
        op_name: m.name,
        code: "verify.empty_name",
        message: "op name must not be empty",
      })
    } else if seen_names.contains(m.name) {
      issues.push({
        op_name: m.name,
        code: "verify.duplicate_name",
        message: "duplicate op name '\{m.name}'",
      })
    } else {
      seen_names.push(m.name)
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
      } else if seen_http_routes.contains((http.verb, norm)) {
        issues.push({
          op_name: m.name,
          code: "verify.duplicate_http_route",
          message: "duplicate HTTP route for '\{http.path}'",
        })
      } else {
        seen_http_routes.push((http.verb, norm))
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
      } else if seen_mcp_names.contains(tool_name) {
        issues.push({
          op_name: m.name,
          code: "verify.duplicate_mcp_tool_name",
          message: "duplicate MCP tool name '\{tool_name}'",
        })
      } else {
        seen_mcp_names.push(tool_name)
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
    } else if seen_http_routes.contains((route.verb, norm)) {
      issues.push({
        op_name: route.path,
        code: "verify.duplicate_http_route",
        message: "RawRoute duplicates HTTP route '\{route.path}'",
      })
    } else {
      seen_http_routes.push((route.verb, norm))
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
  let out : Array[String] = []
  for op in self.ops {
    let m = op.meta
    if mcp_only && m.mcp is None {
      continue
    }
    if access_allows(m.access, principal) && !out.contains(m.toolset) {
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
/// Invoke a registered operation by internal `op_name`.
pub async fn[Env] App::invoke(
  self : App[Env],
  op_name : String,
  env : Env,
  principal : Principal?,
  raw_json : Json,
  deps~ : RuntimeDeps = RuntimeDeps::default(),
  req~ : RequestMeta = RequestMeta::default(),
) -> Result[Json, @spec.Fault] {
  for op in self.ops {
    if op.meta.name == op_name {
      return (op.call_erased)(env, principal, raw_json, deps, req)
    }
  }
  Err(
    @spec.Fault::not_found(
      code="op.not_found",
      message="unknown operation '\{op_name}'",
      hint="Discover available operations via App::discover or /llms.txt.",
    ),
  )
}

///|
/// Resolve and invoke ONLY operations explicitly exposed via `McpBind`.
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
  for op in self.ops {
    if op.meta.mcp is Some(mcp) && mcp.resolved_name(op.meta.name) == tool_name {
      return Some((op.call_erased)(env, principal, raw_json, deps, req))
    }
  }
  None
}
