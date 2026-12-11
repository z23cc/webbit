///|
#derive(Debug, Eq)
pub struct VerifyIssue {
  op_name : String
  code : String
  message : String
}

///|
pub fn VerifyIssue::new(
  op_name~ : String,
  code~ : String,
  message~ : String,
) -> VerifyIssue {
  { op_name, code, message, }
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
  priv self_check : (Bool, Set[String]) -> Array[VerifyIssue]
}

///|
pub fn[Env] Op::meta(self : Op[Env]) -> OpMeta {
  self.meta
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
    all_op_names : Set[String],
  ) -> Array[VerifyIssue] {
    let issues : Array[VerifyIssue] = []
    let push_issue = fn(code : String, message : String) {
      issues.push({ op_name: spec.name, code, message, })
    }
    if (spec.http is Some(_) || spec.mcp is Some(_)) && !spec.input.is_object() {
      push_issue(
        "verify.non_object_input", "HTTP and MCP bound operations must declare an object root input schema",
      )
    }
    if spec.http is Some(http) {
      for param in extract_path_params(http.path) {
        if !spec.input.has_scalar_property(param) {
          push_issue(
            "verify.unbound_path_param",
            "path parameter '{\{param}}' must exist as a scalar top-level field in input schema",
          )
        }
      }
    }
    if strict && spec.input_samples.length() == 0 {
      push_issue(
        "verify.missing_input_sample", "strict verification requires at least one input sample",
      )
    }
    if strict && spec.output_samples.length() == 0 {
      push_issue(
        "verify.missing_output_sample", "strict verification requires at least one output sample",
      )
    }
    for sample in spec.input_samples {
      match spec.input.decode(spec.input.encode(sample)) {
        Ok(decoded) =>
          if decoded != sample {
            push_issue(
              "verify.input_roundtrip_mismatch", "input sample did not round-trip identically",
            )
          }
        Err(_) =>
          push_issue(
            "verify.input_roundtrip_failed", "encoded input sample failed schema decoding",
          )
      }
    }
    for sample in spec.output_samples {
      match spec.output.decode(spec.output.encode(sample)) {
        Ok(decoded) =>
          if decoded != sample {
            push_issue(
              "verify.output_roundtrip_mismatch", "output sample did not round-trip identically",
            )
          }
        Err(_) =>
          push_issue(
            "verify.output_roundtrip_failed", "encoded output sample failed schema decoding",
          )
      }
    }
    let seen_codes : Set[String] = Set([])
    for f in fault_catalog {
      if f.code.trim().to_owned() == "" {
        push_issue("verify.empty_fault_code", "fault sample has an empty code")
      } else if !seen_codes.insert_and_check(f.code) {
        push_issue(
          "verify.duplicate_fault_code",
          "duplicate fault code '\{f.code}' in error samples",
        )
      }
      if f.hint is None {
        push_issue(
          "verify.missing_fault_hint",
          "fault '\{f.code}' should provide a remediation hint",
        )
      }
      for suggested in f.suggested_ops {
        if !all_op_names.contains(suggested) {
          push_issue(
            "verify.unknown_suggested_op",
            "fault '\{f.code}' suggests unregistered op '\{suggested}'",
          )
        }
      }
    }
    issues
  }
  let call_erased : async (Env, Principal?, Json, RuntimeDeps, RequestMeta) -> Result[
    Json,
    @spec.Fault,
  ] = async fn(env, principal_opt, raw_json, deps, req) {
    let subject = match principal_opt {
      Some(p) => Some(p.subject)
      None => None
    }
    let trace_fail = fn(
      redacted_input : Json?,
      fault : @spec.Fault,
    ) -> Result[Json, @spec.Fault] {
      emit_trace(deps.trace, {
        op_name: spec.name,
        subject,
        redacted_input,
        succeeded: false,
        replayed: false,
        fault_code: Some(fault.code),
      })
      Err(fault)
    }
    let trace_ok = fn(
      redacted_input : Json,
      replayed : Bool,
      output : Json,
    ) -> Result[Json, @spec.Fault] {
      emit_trace(deps.trace, {
        op_name: spec.name,
        subject,
        redacted_input: Some(redacted_input),
        succeeded: true,
        replayed,
        fault_code: None,
      })
      Ok(output)
    }

    match policy.access {
      Public => ()
      Authenticated(req_scopes) =>
        match principal_opt {
          None =>
            return trace_fail(
              None,
              @spec.Fault::unauthorized(
                "authentication required for '\{spec.name}'",
              ),
            )
          Some(p) =>
            for req_scope in req_scopes {
              if !p.scopes.contains(req_scope) {
                return trace_fail(
                  None,
                  @spec.Fault::forbidden(
                    "missing scope '\{req_scope}'",
                    required_scope=req_scope,
                  ),
                )
              }
            }
        }
    }

    let cap = (policy.grant_fn)(env, principal_opt) catch {
      e => return trace_fail(None, @spec.IntoFault::fault(e))
    }

    let input = match spec.input.decode(raw_json) {
      Err(field_errors) =>
        return trace_fail(None, @spec.Fault::validation(field_errors))
      Ok(v) => v
    }
    let redacted_in = spec.input.redact(input)

    let active_lease : (ReplayLease, String, &IdempotencyStore)? = match
      req.replay_key {
      None => None
      Some(key) => {
        guard deps.idempotency is Some(store) else {
          return trace_fail(
            Some(redacted_in),
            @spec.Fault::internal(
              "replay_key supplied but no IdempotencyStore is configured",
              code="idempotency.store_not_configured",
              hint="Configure RuntimeDeps with an IdempotencyStore before accepting replay keys.",
            ),
          )
        }
        let (tenant, subject_id) = match principal_opt {
          Some(p) => (p.tenant, p.subject)
          None => ("anonymous", "anonymous")
        }
        let scope = ReplayScope::new(
          tenant~,
          subject=subject_id,
          op_name=spec.name,
          key~,
        )
        let digest_sha256 = canonical_json_sha256(spec.input.encode(input))
        match store.begin(scope, digest_sha256, deps.replay_ttl_ms) {
          Replay(stored) => return trace_ok(redacted_in, true, stored.output)
          DigestMismatch =>
            return trace_fail(
              Some(redacted_in),
              @spec.Fault::conflict(
                code="idempotency.digest_mismatch",
                message="replay key reused with different arguments",
                retryable=false,
                hint="Generate a fresh idempotency key for different arguments.",
              ),
            )
          InFlight =>
            return trace_fail(
              Some(redacted_in),
              @spec.Fault::conflict(
                code="idempotency.in_flight",
                message="an identical request with this replay key is currently in progress",
                retryable=true,
                retry_after_ms=1000,
                hint="Wait briefly and retry with the same idempotency key.",
              ),
            )
          Claimed(lease) => Some((lease, digest_sha256, store))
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
        trace_fail(Some(redacted_in), fault)
      }
      Ok(out) => {
        let encoded = spec.output.encode(out)
        if active_lease is Some((lease, digest_sha256, store)) {
          store.complete(lease, { digest_sha256, output: encoded, })
          lease_settled = true
        }
        trace_ok(redacted_in, false, encoded)
      }
    }
  }
  { meta, call_erased, self_check, }
}
