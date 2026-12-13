///|
priv struct WrappedReplayStore {
  inner : &@wb.IdempotencyStore
}

///|
impl @wb.IdempotencyStore for WrappedReplayStore with fn replay_namespace(self) {
  self.inner.replay_namespace()
}

///|
impl @wb.IdempotencyStore for WrappedReplayStore with fn begin(
  self,
  scope,
  digest,
  ttl_ms,
) {
  self.inner.begin(scope, digest, ttl_ms)
}

///|
impl @wb.IdempotencyStore for WrappedReplayStore with fn complete(
  self,
  lease,
  stored,
) {
  self.inner.complete(lease, stored)
}

///|
impl @wb.IdempotencyStore for WrappedReplayStore with fn abort(self, lease) {
  self.inner.abort(lease)
}

///|
fn replay_status(result : @wb.BeginReplay) -> String {
  match result {
    Claimed(_) => "claimed"
    Replay(_) => "replay"
    InFlight => "in flight"
    Uncertain => "uncertain"
    DigestMismatch => "digest mismatch"
    CapacityExhausted => "capacity exhausted"
  }
}

///|
async test "consumer custom replay store through root facade" {
  let inner = @wb.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let wrapper = WrappedReplayStore::{ inner: inner as &@wb.IdempotencyStore, }
  let store = wrapper as &@wb.IdempotencyStore
  let scope = @wb.ReplayScope::new(
    tenant="fixture",
    subject="consumer",
    op_name="catalog_get_book",
    key="request",
  )
  guard! store.begin(scope, "digest", 1000) is Claimed(lease)
  store.abort(lease)
  guard! store.begin(scope, "digest", 1000) is Claimed(next_lease)
  let stored = @wb.StoredReplay::new(
    digest_sha256="digest",
    outcome=OutputContractViolation,
  )
  store.complete(next_lease, stored)
  let result = store.begin(scope, "digest", 1000)
  assert_eq(replay_status(result), "replay")
  assert_true(result is Replay(receipt) && receipt == stored)
}
