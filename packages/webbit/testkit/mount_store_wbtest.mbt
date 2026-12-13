///|
priv struct F7OpaqueStore {
  inner : &@core.IdempotencyStore
}

///|
impl @core.IdempotencyStore for F7OpaqueStore with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  self.inner.begin(scope, digest, ttl)
}

///|
impl @core.IdempotencyStore for F7OpaqueStore with fn complete(
  self,
  lease,
  record,
) {
  self.inner.complete(lease, record)
}

///|
impl @core.IdempotencyStore for F7OpaqueStore with fn abort(self, lease) {
  self.inner.abort(lease)
}

///|
priv struct F7IdentifiedStore {
  inner : &@core.IdempotencyStore
  token : Ref[Unit]
}

///|
impl @core.IdempotencyStore for F7IdentifiedStore with fn replay_namespace(self) {
  Some(self.token)
}

///|
impl @core.IdempotencyStore for F7IdentifiedStore with fn begin(
  self,
  scope,
  digest,
  ttl,
) {
  self.inner.begin(scope, digest, ttl)
}

///|
impl @core.IdempotencyStore for F7IdentifiedStore with fn complete(
  self,
  lease,
  record,
) {
  self.inner.complete(lease, record)
}

///|
impl @core.IdempotencyStore for F7IdentifiedStore with fn abort(self, lease) {
  self.inner.abort(lease)
}

///|
fn f7_verify_stores(
  host : @core.App[Unit],
  target : @core.App[Unit],
  host_store : &@core.IdempotencyStore,
  target_store : &@core.IdempotencyStore,
) -> Array[String] {
  f7_mounted(
    host,
    target,
    deps=@core.RuntimeDeps::new(idempotency=host_store),
    config=@mcp.McpConfig::new(
      deps=@core.RuntimeDeps::new(idempotency=target_store),
    ),
  )
  .verify(strict=true)
  .map(issue => issue.code)
}

///|
test "F7 cross-App replay requires a namespace from both stores" {
  let host : @core.App[Unit] = @core.App::new()
  let target = @core.App::new()
  let first = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let second = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let without_id : F7OpaqueStore = { inner: first, }
  let identified : F7IdentifiedStore = {
    inner: second as &@core.IdempotencyStore,
    token: { val: (), },
  }
  let expected = ["verify.unverified_replay_store"]
  assert_eq(f7_verify_stores(host, host, without_id, identified), [])
  assert_eq(f7_verify_stores(host, target, without_id, identified), expected)
  assert_eq(f7_verify_stores(host, target, identified, without_id), expected)
}

///|
test "F7 custom stores on separate Apps require independent replay namespaces" {
  let host : @core.App[Unit] = @core.App::new()
  let target = @core.App::new()
  let first = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let second = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let token : Ref[Unit] = { val: (), }
  let host_store : F7IdentifiedStore = { inner: first, token, }
  let shared : F7IdentifiedStore = { inner: first, token, }
  let independent : F7IdentifiedStore = { inner: second, token: { val: (), }, }
  assert_eq(f7_verify_stores(host, target, host_store, independent), [])
  assert_eq(f7_verify_stores(host, target, host_store, shared), [
    "verify.shared_replay_store",
  ])
}
