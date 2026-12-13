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
