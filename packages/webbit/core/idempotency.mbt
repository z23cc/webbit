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
async fn ReplayLease::abandon_claim(
  self : ReplayLease,
  store : &IdempotencyStore,
) -> @spec.Fault? noraise + nocancel {
  store.abandon(self) catch {
    _ =>
      return Some(
        @spec.Fault::internal(
          "could not clean up abandoned replay lease",
          code="idempotency.abandon_failed",
          hint="Stop automatic retries. Reconcile the original subject and idempotency key with application state before proceeding.",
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
/// Atomic outcome returned by `IdempotencyStore::begin`. `CapacityExhausted`
/// rejects a key with no record. Existing keys keep their own outcome.
#derive(Debug, Eq)
pub(all) enum BeginReplay {
  Claimed(ReplayLease)
  Replay(StoredReplay)
  InFlight
  Uncertain
  DigestMismatch
  CapacityExhausted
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
/// - `complete`, `abort`, and `abandon` are `nocancel` and MUST verify
///   `lease.token`. Only acknowledge completion after storing the matching
///   digest and result.
/// - Store both outcome tags. Snapshot successful JSON on write and read.
///   Return the original JSON. The kernel rejects receipts it cannot
///   decode with the current output schema without re-running the write.
/// - After a required handler starts (or any keyed write returns a `Fault` with
///   `write_outcome == Unknown`), cancellation or uncertain failure clears
///   `lease.active` and invokes `abandon(lease)` instead of `abort(lease)`.
///   The default `abandon` is a no-op that leaves the claim `Uncertain` for
///   reconciliation. A store holding a local connection or write lock MUST
///   reclaim that handle in `abandon`, and MAY release the key ONLY when its
///   own transaction atomically covered all side effects of the operation and
///   physically rolled back.
/// - Core does NOT call `abort` or `abandon` after entering `complete`,
///   preserving at-most-once semantics.
pub(open) trait IdempotencyStore {
  /// A stable token shared by all handles to one replay namespace. Required
  /// only when two different Apps both enable replay on the same Router.
  fn replay_namespace(Self) -> Ref[Unit]? = _
  async fn begin(Self, ReplayScope, String, Int32) -> BeginReplay
  async fn complete(Self, ReplayLease, StoredReplay) -> Unit nocancel
  async fn abort(Self, ReplayLease) -> Unit nocancel
  /// Reclaim local handles after cancellation or an `Unknown` write outcome
  /// without releasing the replay claim by default.
  async fn abandon(Self, ReplayLease) -> Unit nocancel = _
}

///|
impl IdempotencyStore with fn replay_namespace(_) {
  None
}

///|
impl IdempotencyStore with fn abandon(_, _) {
  ()
}

///|
fn ReplayOutcome::snapshot(self : ReplayOutcome) -> ReplayOutcome {
  match self {
    Succeeded(value) => Succeeded(value.transform(Replacer((_, v) => Some(v))))
    OutputContractViolation => OutputContractViolation
  }
}

///|
/// `generation` is unique per claim, so an expiry entry can never remove a
/// newer record that reuses the same scope.
priv enum MemorySlot {
  Pending(
    digest~ : String,
    lease~ : ReplayLease,
    ttl~ : Int64,
    generation~ : Int64,
  )
  Done(digest~ : String, outcome~ : ReplayOutcome, generation~ : Int64)
}

///|
#derive(Eq)
priv struct ExpiryEntry {
  expires_at : Int64
  scope : ReplayScope
  generation : Int64
}

///|
// PriorityQueue serves the greatest item first. Earlier deadlines take
// priority, with a unique generation to distinguish ties.
impl Compare for ExpiryEntry with fn compare(self, other) {
  if self.expires_at == other.expires_at {
    Compare::compare(other.generation, self.generation)
  } else {
    Compare::compare(other.expires_at, self.expires_at)
  }
}

///|
/// A process-local handle for reconciling one unresolved claim. Only the
/// original store can apply it, and only while that claim is still uncertain.
pub struct UncertainReplay {
  scope : ReplayScope
  digest_sha256 : String
  priv lease : ReplayLease
}

///|
fn ReplayLease::has_owner(self : ReplayLease) -> Bool {
  self.scope.is_acquiring() || self.is_active()
}

///|
/// Zero-dependency atomic in-memory `IdempotencyStore` with deep-cloned
/// immutable replay snapshots, exclusive in-flight ownership through
/// `complete`/`abort`, and monotonic `ttl_ms` expiry for completed results.
/// Holds at most `capacity` records, counting pending claims. When full,
/// only new keys are rejected. Nothing live or unexpired is evicted.
/// Requires an explicit `now_ms` clock.
pub struct MemoryIdempotencyStore {
  priv space : Ref[Unit]
  priv slots : Map[ReplayScope, MemorySlot]
  priv expiry : @priority_queue.PriorityQueue[ExpiryEntry]
  priv capacity : Int32
  priv tenant_limit : (Int32, Map[String, Int32])?
  priv now_ms : () -> Int64
  priv mut next_generation : Int64
}

///|
/// Create a `MemoryIdempotencyStore` driven by an explicit monotonic
/// millisecond clock `now_ms`, retaining at most `capacity` keys
/// across all tenants. Set `per_tenant_capacity` to also cap each tenant's
/// share of this pool. Nonpositive limits become one.
pub fn MemoryIdempotencyStore::new(
  now_ms~ : () -> Int64,
  capacity~ : Int32 = 8192,
  per_tenant_capacity? : Int32,
) -> MemoryIdempotencyStore {
  {
    space: { val: (), },
    slots: Map([]),
    expiry: @priority_queue.PriorityQueue([]),
    capacity: if capacity > 0 {
      capacity
    } else {
      1
    },
    tenant_limit: per_tenant_capacity.map(limit => {
      (if limit > 0 { limit } else { 1 }, Map([]))
    }),
    now_ms,
    next_generation: 1L,
  }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn replay_namespace(
  self,
) {
  Some(self.space)
}

///|
fn MemoryIdempotencyStore::reserve_slot(
  self : MemoryIdempotencyStore,
  tenant : String,
) -> Bool {
  guard self.slots.length() < self.capacity else { return false }
  if self.tenant_limit is Some((limit, counts)) {
    let used = counts.get(tenant).unwrap_or(0)
    guard used < limit else { return false }
    counts[tenant] = used + 1
  }
  true
}

///|
fn MemoryIdempotencyStore::remove_slot(
  self : MemoryIdempotencyStore,
  scope : ReplayScope,
) -> Unit {
  self.slots.remove(scope)
  if self.tenant_limit is Some((_, counts)) {
    let used = counts[scope.tenant]
    if used == 1 {
      counts.remove(scope.tenant)
    } else {
      counts[scope.tenant] = used - 1
    }
  }
}

///|
// Done records leave the map only here, so every heap entry matches one
// live record and the heap never outgrows `capacity`.
fn MemoryIdempotencyStore::release_expired(
  self : MemoryIdempotencyStore,
  now : Int64,
) -> Unit {
  while self.expiry.peek() is Some(top) && now >= top.expires_at {
    ignore(self.expiry.pop())
    if self.slots.get(top.scope) is Some(Done(generation~, ..)) &&
      generation == top.generation {
      self.remove_slot(top.scope)
    }
  }
}

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn begin(
  self,
  scope,
  digest_sha256,
  ttl_ms,
) {
  self.release_expired((self.now_ms)())
  match self.slots.get(scope) {
    Some(Done(digest~, outcome~, ..)) =>
      if digest == digest_sha256 {
        Replay({ digest_sha256: digest, outcome: outcome.snapshot(), })
      } else {
        DigestMismatch
      }
    Some(Pending(digest~, lease~, ..)) =>
      if digest != digest_sha256 {
        DigestMismatch
      } else if lease.has_owner() {
        InFlight
      } else {
        Uncertain
      }
    None => {
      guard self.reserve_slot(scope.tenant) else { return CapacityExhausted }
      let generation = self.next_generation
      self.next_generation += 1L
      let lease = ReplayLease::new(scope~, token=generation.to_string())
      self.slots[scope] = Pending(
        digest=digest_sha256,
        lease~,
        ttl=if ttl_ms > 0 { ttl_ms.to_int64() } else { 0L },
        generation~,
      )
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
  if !self.settle(lease, stored) {
    raise InvalidSettlement
  }
}

///|
fn MemoryIdempotencyStore::settle(
  self : MemoryIdempotencyStore,
  lease : ReplayLease,
  stored : StoredReplay,
) -> Bool {
  match self.slots.get(lease.scope) {
    Some(Pending(digest~, lease=owner, ttl~, generation~)) if owner == lease &&
      digest == stored.digest_sha256 => {
      self.slots[lease.scope] = Done(
        digest~,
        outcome=stored.outcome.snapshot(),
        generation~,
      )
      if ttl > 0L {
        self.expiry.push({
          expires_at: (self.now_ms)() + ttl,
          scope: lease.scope,
          generation,
        })
      }
      true
    }
    _ => false
  }
}

///|
priv suberror InvalidSettlement

///|
pub impl IdempotencyStore for MemoryIdempotencyStore with fn abort(self, lease) {
  match self.slots.get(lease.scope) {
    Some(Pending(lease=owner, ..)) if owner == lease =>
      self.remove_slot(lease.scope)
    _ => ()
  }
}

///|
/// List claims without a known outcome or live owner for trusted, in-process
/// reconciliation. This scans all slots. Absence of an owner is not evidence
/// that the business transaction rolled back.
pub fn MemoryIdempotencyStore::uncertain_claims(
  self : MemoryIdempotencyStore,
) -> Array[UncertainReplay] {
  let claims = []
  for scope, slot in self.slots {
    if slot is Pending(lease~, digest~, ..) && !lease.has_owner() {
      claims.push(UncertainReplay::{ scope, digest_sha256: digest, lease, })
    }
  }
  claims
}

///|
fn MemoryIdempotencyStore::still_uncertain(
  self : MemoryIdempotencyStore,
  claim : UncertainReplay,
) -> Bool {
  // Different stores can issue the same token. Check the original object.
  self.slots.get(claim.scope) is Some(Pending(lease~, ..)) &&
  physical_equal(lease, claim.lease) &&
  !lease.has_owner()
}

///|
/// Restore a verified business receipt. A stale handle or mismatched digest
/// returns false without changing the claim. Retention starts at confirmation.
pub fn MemoryIdempotencyStore::confirm_completed(
  self : MemoryIdempotencyStore,
  claim : UncertainReplay,
  stored : StoredReplay,
) -> Bool {
  self.still_uncertain(claim) && self.settle(claim.lease, stored)
}

///|
/// Release only after proving the original write did not and cannot commit.
/// Returns false if this is no longer the same unresolved claim.
pub fn MemoryIdempotencyStore::confirm_aborted(
  self : MemoryIdempotencyStore,
  claim : UncertainReplay,
) -> Bool {
  guard self.still_uncertain(claim) else { return false }
  self.remove_slot(claim.scope)
  true
}
