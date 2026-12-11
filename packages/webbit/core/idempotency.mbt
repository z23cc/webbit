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
