///|
/// Version of the `Contract IR` envelope emitted by `render_contract_ir`.
/// Bumped only when a consumer that understands the previous shape would
/// misread the new one.
pub let contract_ir_version : Int32 = 1

///|
/// Order two operation names by code point, which agrees with what `<` compares
/// in a generated client for every ASCII or BMP name an operation can carry.
/// `String::compare` is shortlex (shorter strings first), so sorting with it
/// would put `tasks_get` before `tasks_create` and no consumer re-sorting the
/// array could reproduce the IR's order.
fn compare_op_names(a : String, b : String) -> Int32 {
  let xs = a.to_array()
  let ys = b.to_array()
  let shared = if xs.length() < ys.length() { xs.length() } else { ys.length() }
  for i = 0; i < shared; i = i + 1 {
    let x = xs[i].to_int()
    let y = ys[i].to_int()
    if x != y {
      return if x < y { -1 } else { 1 }
    }
  }
  if xs.length() == ys.length() {
    0
  } else if xs.length() < ys.length() {
    -1
  } else {
    1
  }
}

///|
fn effect_ir_label(effect : @spec.Effect) -> String {
  match effect {
    ReadOnly => "read_only"
    Mutating => "mutating"
    Destructive => "destructive"
  }
}

///|
fn replay_ir_label(replay : @spec.ReplayPolicy) -> String {
  match replay {
    Optional => "optional"
    Required => "required"
  }
}

///|
fn fault_category_ir_label(category : @spec.FaultCategory) -> String {
  match category {
    Validation => "validation"
    Unauthorized => "unauthorized"
    Forbidden => "forbidden"
    NotFound => "not_found"
    MethodNotAllowed => "method_not_allowed"
    Conflict => "conflict"
    RateLimited => "rate_limited"
    Transient => "transient"
    Internal => "internal"
  }
}

///|
fn write_outcome_ir_label(outcome : @spec.WriteOutcome) -> String {
  match outcome {
    Known => "known"
    Unknown => "unknown"
  }
}

///|
fn optional_string_json(value : String?) -> Json {
  match value {
    Some(s) => Json::string(s)
    None => Json::null()
  }
}

///|
fn string_array_json(values : Array[String]) -> Json {
  Json::array(values.map(v => Json::string(v)))
}

///|
/// Describe one fault an operation can return. `source` separates codes the
/// operation declared through `error_samples` from the codes the kernel itself
/// can raise for any operation of this shape.
fn fault_ir_json(fault : @spec.Fault, source : String) -> Json {
  let out : Map[String, Json] = Map([])
  out["code"] = Json::string(fault.code)
  out["category"] = Json::string(fault_category_ir_label(fault.category))
  out["http_status"] = Json::number(fault.http_status().to_double())
  out["message"] = Json::string(fault.message)
  out["pointer"] = optional_string_json(fault.pointer)
  out["retryable"] = Json::boolean(fault.retryable)
  out["retry_after_ms"] = match fault.retry_after_ms {
    Some(ms) => Json::number(ms.to_double())
    None => Json::null()
  }
  out["write_outcome"] = Json::string(
    write_outcome_ir_label(fault.write_outcome),
  )
  out["hint"] = optional_string_json(fault.hint)
  out["suggested_ops"] = string_array_json(fault.suggested_ops)
  out["source"] = Json::string(source)
  Json::object(out)
}

///|
/// Reproduce the kernel faults `bind` itself can return for an operation of
/// this shape, built through the same `Fault` constructors the runtime uses so
/// each entry's category, status, retryability and settlement marker are
/// derived rather than restated. The codes and hints are still transcribed from
/// `core/op.mbt`, so the invoke-path tests in `testkit` are what keeps the two
/// from drifting.
fn standard_fault_catalog(op : @core.OpMeta) -> Array[@spec.Fault] {
  let out : Array[@spec.Fault] = []
  out.push(@spec.Fault::validation([]))
  if op.access is Authenticated(_) {
    out.push(
      @spec.Fault::unauthorized("authentication required for '\{op.name}'"),
    )
    out.push(@spec.Fault::forbidden("missing a required scope"))
  }
  if op.effect == ReadOnly {
    out.push(
      @spec.Fault::internal(
        "operation '\{op.name}' violated its output contract",
        code="internal.output_contract",
        hint="Report this output contract violation to the application owner.",
      ),
    )
    return out
  }
  out.push(
    @spec.Fault::outcome_unknown(
      code="internal.output_contract",
      message="operation '\{op.name}' violated its output contract",
      category=Internal,
      hint="The write may have taken effect. Check the current state before proceeding. Do not retry with a new key.",
    ),
  )
  if op.replay == Required {
    out.push(
      @spec.Fault::validation(
        [],
        code="idempotency.key_required",
        message="this write requires a non-empty idempotency key",
        hint="Choose one key before submitting this write. Reuse it with unchanged arguments for retries.",
      ),
    )
  }
  out.push(
    @spec.Fault::unauthorized(
      "idempotent replay requires an authenticated principal",
      code="idempotency.auth_required",
    ),
  )
  out.push(
    @spec.Fault::internal(
      "replay_key supplied but no IdempotencyStore is configured",
      code="idempotency.store_not_configured",
      hint="Replay is unavailable on this host. Stop and contact the service operator. Do not remove the key to retry.",
    ),
  )
  out.push(
    @spec.Fault::transient(
      code="idempotency.store_unavailable",
      message="could not confirm replay claim",
      hint="Retry with the same idempotency key and unchanged arguments.",
    ),
  )
  out.push(
    @spec.Fault::conflict(
      code="idempotency.digest_mismatch",
      message="replay key reused with different arguments",
      retryable=false,
      hint="For a retry, restore the original arguments and keep the key. Use a fresh key only for a separate write.",
    ),
  )
  out.push(
    @spec.Fault::conflict(
      code="idempotency.in_flight",
      message="an identical request with this replay key is currently in progress",
      retryable=true,
      retry_after_ms=1000,
      hint="Wait briefly and retry with the same idempotency key.",
    ),
  )
  out.push(
    @spec.Fault::transient(
      code="idempotency.capacity_exhausted",
      message="the replay capacity limit prevents claiming a new key",
      retryable=false,
      hint="The handler did not run. Keep the original key and unchanged arguments. Stop automatic retries until capacity is available.",
    ),
  )
  out.push(
    @spec.Fault::outcome_unknown(
      message="the previous write has no confirmed result",
      suggested_ops=op.reconcile_ops.copy(),
    ),
  )
  out.push(
    @spec.Fault::outcome_unknown(
      code="idempotency.settle_failed",
      message="could not confirm idempotency settlement",
      category=Internal,
      hint="The write may have taken effect. Stop automatic retries and check the current state.",
      suggested_ops=op.reconcile_ops.copy(),
    ),
  )
  out
}

///|
/// Merge declared and kernel faults into one catalog keyed by code. A declared
/// fault always wins, so an application that documents its own wording for a
/// standard code keeps it.
fn fault_catalog_ir_json(op : @core.OpMeta) -> Json {
  let entries : Array[Json] = []
  let seen : Set[String] = Set([])
  for fault in op.fault_catalog {
    if seen.insert_and_check(fault.code) {
      entries.push(fault_ir_json(fault, "declared"))
    }
  }
  for fault in standard_fault_catalog(op) {
    if seen.insert_and_check(fault.code) {
      entries.push(fault_ir_json(fault, "standard"))
    }
  }
  Json::array(entries)
}

///|
fn access_ir_json(access : @spec.Access) -> Json {
  let out : Map[String, Json] = Map([])
  match access {
    Public => {
      out["kind"] = Json::string("public")
      out["scopes"] = Json::array([])
    }
    Authenticated(scopes) => {
      out["kind"] = Json::string("authenticated")
      out["scopes"] = string_array_json(scopes)
    }
  }
  Json::object(out)
}

///|
fn http_ir_json(bind : @spec.HttpBind) -> Json {
  let out : Map[String, Json] = Map([])
  out["verb"] = Json::string(verb_to_string(bind.verb))
  out["path"] = Json::string(bind.path)
  out["success_status"] = Json::number(bind.success_status.to_double())
  out["path_params"] = string_array_json(extract_template_params(bind.path))
  Json::object(out)
}

///|
fn operation_ir_json(op : @core.OpMeta, replay_contract : Json) -> Json {
  let out : Map[String, Json] = Map([])
  out["name"] = Json::string(op.name)
  out["toolset"] = Json::string(op.toolset)
  out["summary"] = Json::string(op.summary)
  out["effect"] = Json::string(effect_ir_label(op.effect))
  out["idempotent"] = Json::boolean(op.idempotent)
  out["replay"] = Json::string(replay_ir_label(op.replay))
  out["reconcile_ops"] = string_array_json(op.reconcile_ops)
  out["revision_pointer"] = optional_string_json(op.revision_pointer)
  out["access"] = access_ir_json(op.access)
  out["http"] = match op.http {
    Some(bind) => http_ir_json(bind)
    None => Json::null()
  }
  out["mcp"] = match op.mcp {
    Some(bind) => {
      let m : Map[String, Json] = Map([])
      m["tool_name"] = Json::string(bind.resolved_name(op.name))
      m["title"] = optional_string_json(bind.title)
      Json::object(m)
    }
    None => Json::null()
  }
  out["webmcp"] = match op.webmcp {
    Some(bind) => {
      let m : Map[String, Json] = Map([])
      m["tool_name"] = Json::string(bind.resolved_name(op.name))
      m["title"] = optional_string_json(bind.title)
      m["auto_submit"] = Json::boolean(bind.auto_submit)
      Json::object(m)
    }
    None => Json::null()
  }
  // Unsplit roots: a generator needs `required`, `enum`, bounds, defaults and
  // every `writeOnly` marker in one place, which the OpenAPI projection splits
  // across `parameters`, `requestBody` and query descriptions.
  out["input_schema"] = clone_json(op.input_schema)
  out["output_schema"] = clone_json(op.output_schema)
  out["fault_catalog"] = fault_catalog_ir_json(op)
  out["replay_contract"] = replay_contract
  Json::object(out)
}

///|
/// Render the versioned `Contract IR` for every operation this caller can see,
/// including operations bound only to MCP, strictly filtered by `Access` exactly
/// as `App::discover` filters it.
///
/// Unlike `/openapi.json`, the IR keeps each operation's root `input_schema`
/// whole and carries `reconcile_ops`, `revision_pointer` and a merged
/// `fault_catalog`, so a cross-language code generator can reproduce the whole
/// write contract without re-deriving it from transport projections.
///
/// `replay_contract` is the only host-dependent member: it mirrors
/// `OpMeta::replay_info` for the supplied `deps` and `principal`. Everything a
/// type generator consumes (`effect`, `replay`, schemas, fault codes) is static.
///
/// Cross-field `Schema::refine` predicates are deliberately absent: they stay on
/// the server and report through RFC 6901 `field_errors`.
pub fn[Env] render_contract_ir(
  app : @core.App[Env],
  config : DiscoveryConfig,
  principal? : @core.Principal,
  deps~ : @core.RuntimeDeps = @core.RuntimeDeps::default(),
) -> Json {
  let doc : Map[String, Json] = Map([])
  doc["ir_version"] = Json::number(contract_ir_version.to_double())

  let service : Map[String, Json] = Map([])
  service["title"] = Json::string(config.title)
  service["version"] = Json::string(config.version)
  service["description"] = Json::string(config.description)
  service["server_url"] = optional_string_json(config.server_url)
  doc["service"] = Json::object(service)

  let ops = app.discover(principal?)
  ops.sort_by((a, b) => compare_op_names(a.name, b.name))
  doc["operations"] = Json::array(
    ops.map(op => {
      let replay_contract = match
        op.replay_info(deps, principal, "Idempotency-Key") {
        Some(info) => info.to_json()
        None => Json::null()
      }
      operation_ir_json(op, replay_contract)
    }),
  )
  Json::object(doc)
}
