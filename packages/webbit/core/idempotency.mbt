///|
/// Typed replay scope avoiding string-delimiter injection.
#derive(Debug)
pub struct ReplayScope {
  tenant : String
  subject : String
  op_name : String
  key : String
  priv mut acquiring : Bool
}

///|
// The per-invocation signal must never affect lookup in a store's key map.
fn ReplayScope::identity(
  self : ReplayScope,
) -> (String, String, String, String) {
  (self.tenant, self.subject, self.op_name, self.key)
}

///|
pub impl Eq for ReplayScope with fn equal(self, other) {
  self.identity() == other.identity()
}

///|
pub impl Hash for ReplayScope with fn hash_combine(self, hasher) {
  Hash::hash_combine(self.identity(), hasher)
}

///|
/// True during the kernel's begin call on this exact instance. Check the
/// original pending claim's scope, never the scope of an incoming retry.
pub fn ReplayScope::is_acquiring(self : ReplayScope) -> Bool {
  self.acquiring
}

///|
/// Construct a typed `ReplayScope` isolating replays by `(tenant, subject, op_name, key)`.
pub fn ReplayScope::new(
  tenant~ : String,
  subject~ : String,
  op_name~ : String,
  key~ : String,
) -> ReplayScope {
  { tenant, subject, op_name, key, acquiring: false, }
}

///|
/// Store-owned lease granted by `IdempotencyStore::begin` for an in-flight execution.
/// External stores construct leases via `ReplayLease::new` using their own token
/// (e.g. UUID or database lock row id).
#derive(Debug)
pub struct ReplayLease {
  scope : ReplayScope
  token : String
  priv mut active : Bool
}

///|
pub impl Eq for ReplayLease with fn equal(self, other) {
  self.scope == other.scope && self.token == other.token
}

///|
/// True only while the local kernel owns this exact lease, including settlement.
/// A false result is not proof of rollback and never permits reclaiming the key.
pub fn ReplayLease::is_active(self : ReplayLease) -> Bool {
  self.active
}

///|
/// Construct a `ReplayLease` owned by an `IdempotencyStore` with an opaque lock `token`.
pub fn ReplayLease::new(scope~ : ReplayScope, token~ : String) -> ReplayLease {
  { scope, token, active: false, }
}

///|
async fn ReplayLease::release(
  self : ReplayLease,
  store : &IdempotencyStore,
) -> @spec.Fault? noraise + nocancel {
  store.abort(self) catch {
    _ =>
      return Some(
        @spec.Fault::internal(
          "could not confirm release of the replay claim",
          code="idempotency.release_failed",
          hint="Stop automatic retries and check the original claim before proceeding.",
        ),
      )
  }
  None
}

///|
/// Terminal outcome of a handler that returned normally. A contract violation
/// never stores the invalid data or masquerades as a business JSON value.
#derive(Debug, Eq)
pub(all) enum ReplayOutcome {
  Succeeded(Json)
  OutputContractViolation
}

///|
/// Pair a canonical input digest with the terminal outcome for that request.
#derive(Debug, Eq)
pub struct StoredReplay {
  digest_sha256 : String
  outcome : ReplayOutcome
}

///|
/// Construct a replay record. Stores must isolate mutable JSON on write and read.
pub fn StoredReplay::new(
  digest_sha256~ : String,
  outcome~ : ReplayOutcome,
) -> StoredReplay {
  { digest_sha256, outcome, }
}

///|
/// Atomic outcome returned by `IdempotencyStore::begin`.
#derive(Debug, Eq)
pub(all) enum BeginReplay {
  Claimed(ReplayLease)
  Replay(StoredReplay)
  InFlight
  Uncertain
  DigestMismatch
}

///|
/// Atomic lease-based core trait for cross-transport idempotency storage.
/// Contract:
/// - `ttl_ms` governs completed result retention, separate from live in-flight
///   claim ownership.
/// - Return InFlight only with evidence of a live owner. Return Uncertain
///   for a matching digest when neither a live owner nor a terminal outcome
///   can be confirmed. Never expire a pending claim based on replay TTL.
///   Local stores can retain the original lease and check
///   lease.scope.is_acquiring() || lease.is_active().
/// - Live claims MUST remain exclusive through `complete`/`abort` so a slow
///   running mutation can never be executed twice by an overlapping retry.
///   Distributed stores reclaiming abandoned claims after worker crash MUST
///   fence the business write (or prove the prior worker cannot commit) first.
/// - `complete` and `abort` are `nocancel` and MUST verify `lease.token`.
///   Only acknowledge completion after storing the matching digest and result.
/// - Store both outcome tags. Snapshot successful JSON on write and read.
///   A replay is historical and must not be revalidated against a new schema.
/// - Core does NOT call `abort` if `complete` fails after the handler already
///   committed, preserving at-most-once semantics.
pub(open) trait IdempotencyStore {
  /// A stable token shared by all handles to one replay namespace. Required
  /// only when two different Apps both enable replay on the same Router.
  fn replay_namespace(Self) -> Ref[Unit]? = _
  async fn begin(Self, ReplayScope, String, Int32) -> BeginReplay
  async fn complete(Self, ReplayLease, StoredReplay) -> Unit nocancel
  async fn abort(Self, ReplayLease) -> Unit nocancel
}

///|
impl IdempotencyStore with fn replay_namespace(_) {
  None
}

///|
fn ReplayOutcome::snapshot(self : ReplayOutcome) -> ReplayOutcome {
  match self {
    Succeeded(value) => Succeeded(value.transform(Replacer((_, v) => Some(v))))
    OutputContractViolation => OutputContractViolation
  }
}

///|
priv enum MemorySlot {
  Pending(String, ReplayLease, Int64)
  Done(String, ReplayOutcome, Int64?)
}

///|
/// Zero-dependency atomic in-memory `IdempotencyStore` with deep-cloned
/// immutable replay snapshots, exclusive in-flight ownership through
/// `complete`/`abort`, and monotonic `ttl_ms` expiry for completed results.
/// Requires an explicit `now_ms` clock.
pub struct MemoryIdempotencyStore {
  priv space : Ref[Unit]
  priv slots : Map[ReplayScope, MemorySlot]
  priv now_ms : () -> Int64
  priv mut next_token : Int64
}

///|
/// Create a `MemoryIdempotencyStore` driven by an explicit monotonic millisecond clock `now_ms`.
pub fn MemoryIdempotencyStore::new(
  now_ms~ : () -> Int64,
) -> MemoryIdempotencyStore {
  { space: { val: (), }, slots: Map([]), now_ms, next_token: 1L, }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn replay_namespace(
  self,
) {
  Some(self.space)
}

///|
fn MemoryIdempotencyStore::sweep_expired(
  self : MemoryIdempotencyStore,
  now : Int64,
) -> Unit {
  let expired : Array[ReplayScope] = []
  for scope, slot in self.slots {
    if slot is Done(_, _, Some(expires_at)) && now >= expires_at {
      expired.push(scope)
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
    Some(Done(stored_digest, outcome, _)) =>
      if stored_digest == digest_sha256 {
        Replay({ digest_sha256: stored_digest, outcome: outcome.snapshot(), })
      } else {
        DigestMismatch
      }
    Some(Pending(digest, lease, _)) =>
      if digest != digest_sha256 {
        DigestMismatch
      } else if lease.scope.is_acquiring() || lease.is_active() {
        InFlight
      } else {
        Uncertain
      }
    None => {
      let token = self.next_token.to_string()
      self.next_token += 1L
      let ttl = if ttl_ms > 0 { ttl_ms.to_int64() } else { 0L }
      let lease = ReplayLease::new(scope~, token~)
      self.slots[scope] = Pending(digest_sha256, lease, ttl)
      Claimed(lease)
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
    Some(Pending(digest, owner, ttl)) if owner == lease &&
      digest == stored.digest_sha256 => {
      let now = (self.now_ms)()
      let expires_at = if ttl > 0L { Some(now + ttl) } else { None }
      self.slots[lease.scope] = Done(
        stored.digest_sha256,
        stored.outcome.snapshot(),
        expires_at,
      )
    }
    _ => raise InvalidSettlement
  }
}

///|
priv suberror InvalidSettlement

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn abort(self, lease) {
  match self.slots.get(lease.scope) {
    Some(Pending(_, owner, _)) if owner == lease =>
      self.slots.remove(lease.scope)
    _ => ()
  }
}
