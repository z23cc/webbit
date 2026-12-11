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
/// Store-owned lease granted by `IdempotencyStore::begin` for an in-flight execution.
/// External stores construct leases via `ReplayLease::new` using their own token
/// (e.g. UUID or database lock row id).
#derive(Debug, Eq)
pub struct ReplayLease {
  scope : ReplayScope
  token : String
}

///|
pub fn ReplayLease::new(scope~ : ReplayScope, token~ : String) -> ReplayLease {
  { scope, token, }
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
/// Contract:
/// - `begin` MUST bound both in-flight lease duration and completed result
///   retention by `ttl_ms` so an abandoned lease recovers after `ttl_ms`.
/// - `complete` and `abort` are `nocancel` and MUST verify `lease.token` so a
///   stale completion after lease expiry cannot overwrite a newer claim.
/// - Core does NOT call `abort` if `complete` fails after the handler already
///   committed, preserving at-most-once semantics until lease expiry or
///   store-side reconciliation.
pub(open) trait IdempotencyStore {
  async fn begin(Self, ReplayScope, String, Int32) -> BeginReplay
  async fn complete(Self, ReplayLease, StoredReplay) -> Unit nocancel
  async fn abort(Self, ReplayLease) -> Unit nocancel
}

///|
fn clone_json(value : Json) -> Json {
  match value {
    Null => Json::null()
    True => Json::boolean(true)
    False => Json::boolean(false)
    Number(n, repr~) =>
      match repr {
        Some(r) => Json::number(n, repr=r)
        None => Json::number(n)
      }
    String(s) => Json::string(s)
    Array(items) => Json::array(items.map(clone_json))
    Object(entries) => {
      let out : Map[String, Json] = Map([])
      for k, v in entries {
        out[k] = clone_json(v)
      }
      Json::object(out)
    }
  }
}

///|
priv enum MemorySlot {
  Running(String, String, Int64, Int64?)
  Done(String, Json, Int64?)
}

///|
/// Zero-dependency atomic in-memory `IdempotencyStore` with deep-cloned
/// immutable replay snapshots and monotonic TTL expiry for both in-flight
/// leases and completed results. Requires an explicit `now_ms` clock.
pub struct MemoryIdempotencyStore {
  priv slots : Map[ReplayScope, MemorySlot]
  priv now_ms : () -> Int64
  priv mut next_token : Int64
}

///|
pub fn MemoryIdempotencyStore::new(
  now_ms~ : () -> Int64,
) -> MemoryIdempotencyStore {
  { slots: Map([]), now_ms, next_token: 1L, }
}

///|
fn MemoryIdempotencyStore::sweep_expired(
  self : MemoryIdempotencyStore,
  now : Int64,
) -> Unit {
  let expired : Array[ReplayScope] = []
  for scope, slot in self.slots {
    match slot {
      Done(_, _, Some(expires_at)) if now >= expires_at => expired.push(scope)
      Running(_, _, _, Some(expires_at)) if now >= expires_at =>
        expired.push(scope)
      _ => ()
    }
  }
  for scope in expired {
    self.slots.remove(scope)
  }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn begin(
  self,
  scope,
  digest_sha256,
  ttl_ms,
) {
  let now = (self.now_ms)()
  self.sweep_expired(now)
  match self.slots.get(scope) {
    Some(Done(stored_digest, output_snapshot, _)) =>
      if stored_digest == digest_sha256 {
        Replay({
          digest_sha256: stored_digest,
          output: clone_json(output_snapshot),
        })
      } else {
        DigestMismatch
      }
    Some(Running(in_flight_digest, _, _, _)) =>
      if in_flight_digest == digest_sha256 {
        InFlight
      } else {
        DigestMismatch
      }
    None => {
      let token = self.next_token.to_string()
      self.next_token += 1L
      let ttl = if ttl_ms > 0 { ttl_ms.to_int64() } else { 0L }
      let expires_at = if ttl > 0L { Some(now + ttl) } else { None }
      self.slots[scope] = Running(digest_sha256, token, ttl, expires_at)
      Claimed(ReplayLease::new(scope~, token~))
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
    Some(Running(_, token, ttl, _)) if token == lease.token => {
      let now = (self.now_ms)()
      let expires_at = if ttl > 0L { Some(now + ttl) } else { None }
      self.slots[lease.scope] = Done(
        stored.digest_sha256,
        clone_json(stored.output),
        expires_at,
      )
    }
    _ => ()
  }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn abort(self, lease) {
  match self.slots.get(lease.scope) {
    Some(Running(_, token, _, _)) if token == lease.token =>
      self.slots.remove(lease.scope)
    _ => ()
  }
}
