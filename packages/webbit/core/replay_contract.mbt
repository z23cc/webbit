///|
/// Check required writes on the transports actually served by this host.
/// A standalone MCP server receives its principal from the caller or launcher.
pub fn[Env] App::verify_replay(
  self : App[Env],
  deps : RuntimeDeps,
  http~ : Bool,
  mcp~ : Bool,
  has_identity~ : Bool,
) -> Array[VerifyIssue] {
  let issues : Array[VerifyIssue] = []
  for op in self.ops {
    let meta = op.meta
    guard meta.replay == Required &&
      ((http && meta.http is Some(_)) || (mcp && meta.mcp is Some(_))) else {
      continue
    }
    if deps.idempotency is None {
      issues.push({
        op_name: meta.name,
        code: "verify.replay_store_required",
        message: "configure an IdempotencyStore on the host serving this write",
      })
    }
    if !has_identity {
      issues.push({
        op_name: meta.name,
        code: "verify.replay_auth_required",
        message: "configure an authenticator to establish a replay identity",
      })
    }
  }
  issues
}

///|
/// Effective replay instructions for the current caller and transport.
pub struct ReplayInfo {
  required : Bool
  available : Bool
  guidance : String
  priv key : String
  priv ttl_ms : Int32
}

///|
/// Reads have no replay contract. An anonymous caller or an unconfigured
/// host cannot use keyed replay even when unkeyed writes are permitted.
pub fn OpMeta::replay_info(
  self : OpMeta,
  deps : RuntimeDeps,
  principal : Principal?,
  key : String,
) -> ReplayInfo? {
  guard self.effect != ReadOnly else { return None }
  let required = self.replay == Required
  let available = deps.idempotency is Some(_) && principal is Some(_)
  let ttl_ms = deps.replay_ttl_ms
  let guidance = if deps.idempotency is None {
    "Keyed replay unavailable on this host."
  } else if principal is None {
    "Keyed replay requires an authenticated identity."
  } else {
    let mode = if required { "Required" } else { "Optional" }
    let retention = if ttl_ms > 0 {
      "TTL \{ttl_ms} ms"
    } else {
      "no TTL expiry"
    }
    "\{mode} replay key at \{key}. Set a unique nonblank string on first use. Keep the same authenticated identity, key and arguments while retained in the same store (\{retention}). Stop on idempotency.outcome_unknown."
  }
  Some({ required, available, guidance, key, ttl_ms, })
}

///|
/// Machine-readable instructions. Omit duplicate text when the transport
/// already exposes guidance in a human-readable description.
pub fn ReplayInfo::to_json(
  self : ReplayInfo,
  include_guidance~ : Bool = true,
) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["required"] = Json::boolean(self.required)
  fields["available"] = Json::boolean(self.available)
  if include_guidance {
    fields["guidance"] = Json::string(self.guidance)
  }
  if self.available {
    fields["key"] = Json::string(self.key)
    fields["scope"] = Json::array(
      ["tenant", "subject", "operation"].map(s => Json::string(s)),
    )
    fields["ttl_ms"] = if self.ttl_ms > 0 {
      Json::number(self.ttl_ms.to_double())
    } else {
      Json::null()
    }
  }
  Json::object(fields)
}

///|
/// Every fault `bind` itself can hand back for an operation of this shape, on
/// top of the ones the operation declares through `error_samples`.
///
/// This lives beside the code that raises them on purpose. It is built through
/// the same `Fault` constructors, so each entry's category, status,
/// retryability and settlement marker are derived rather than restated, but the
/// codes and hints are still transcribed from `op.mbt` and `idempotency.mbt`.
/// Keeping all three in one package is what makes a new kernel fault and its
/// catalog entry a single-file change.
///
/// Trace-only codes are deliberately absent: `idempotency.abandon_failed`
/// reaches `TraceEvent.cause_code` but never a caller, so publishing it would
/// widen every client's fault union with a code it can never receive.
pub fn OpMeta::standard_fault_catalog(self : OpMeta) -> Array[@spec.Fault] {
  let out : Array[@spec.Fault] = []
  out.push(@spec.Fault::validation([]))
  // `PolicyError` has exactly these two variants (see `auth.mbt`), so a binding
  // that can reject a caller can return exactly these two codes. A `Public`
  // operation reaches them through `public_with` or a per-record `authorize`.
  if self.access is Authenticated(_) || self.can_raise_auth_fault {
    out.push(
      @spec.Fault::unauthorized("authentication required for '\{self.name}'"),
    )
    out.push(@spec.Fault::forbidden("missing a required scope"))
  }
  // `App::verify` reports this shape as `verify.invalid_replay_policy`, so a
  // verified app can never return the code. Publish it only for the shape that
  // still can, instead of widening every write's union with a dead code.
  if self.replay == Required &&
    (self.effect == ReadOnly || self.access is Public) {
    out.push(
      @spec.Fault::internal(
        "invalid replay policy for '\{self.name}'",
        code="internal.invalid_replay_policy",
        hint="The operation must be an authenticated write. Contact the service operator.",
      ),
    )
  }
  if self.effect == ReadOnly {
    out.push(
      @spec.Fault::internal(
        "operation '\{self.name}' violated its output contract",
        code="internal.output_contract",
        hint="Report this output contract violation to the application owner.",
      ),
    )
    return out
  }
  out.push(
    @spec.Fault::outcome_unknown(
      code="internal.output_contract",
      message="operation '\{self.name}' violated its output contract",
      category=Internal,
      hint="The write may have taken effect. Check the current state before proceeding. Do not retry with a new key.",
    ),
  )
  if self.replay == Required {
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
      suggested_ops=self.reconcile_ops.copy(),
    ),
  )
  out.push(
    @spec.Fault::internal(
      "could not confirm release of the replay claim",
      code="idempotency.release_failed",
      hint="Stop automatic retries and check the original claim before proceeding.",
    ),
  )
  out.push(
    @spec.Fault::outcome_unknown(
      code="idempotency.settle_failed",
      message="could not confirm idempotency settlement",
      category=Internal,
      hint="The write may have taken effect. Stop automatic retries and check the current state.",
      suggested_ops=self.reconcile_ops.copy(),
    ),
  )
  out
}
