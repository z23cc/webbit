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
  stable_token : Ref[Unit]?
}

///|
impl @core.IdempotencyStore for F7IdentifiedStore with fn replay_namespace(self) {
  match self.stable_token {
    Some(token) => Some(token)
    None => Some(Ref(()))
  }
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
    stable_token: Some(Ref(())),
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
  let host_store : F7IdentifiedStore = {
    inner: first,
    stable_token: Some(token),
  }
  let shared : F7IdentifiedStore = { inner: first, stable_token: Some(token), }
  let independent : F7IdentifiedStore = {
    inner: second,
    stable_token: Some(Ref(())),
  }
  assert_eq(f7_verify_stores(host, target, host_store, independent), [])
  assert_eq(f7_verify_stores(host, target, host_store, shared), [
    "verify.shared_replay_store",
  ])
}

///|
test "F7 cross-App replay rejects a namespace token that changes between reads" {
  let host : @core.App[Unit] = @core.App::new()
  let target = @core.App::new()
  let backing = @core.MemoryIdempotencyStore::new(now_ms=() => 0L)
  let unstable : F7IdentifiedStore = { inner: backing, stable_token: None, }
  let stable : F7IdentifiedStore = {
    inner: @core.MemoryIdempotencyStore::new(now_ms=() => 0L),
    stable_token: Some(Ref(())),
  }
  let host_store = unstable as &@core.IdempotencyStore
  let target_store = unstable as &@core.IdempotencyStore
  let deps = @core.RuntimeDeps::new(idempotency=host_store)
  let shared_deps = f7_mounted(
    host,
    target,
    deps~,
    config=@mcp.McpConfig::new(deps~),
  )
  let actual = [
    f7_verify_stores(host, target, host_store, target_store),
    shared_deps.verify(strict=true).map(issue => issue.code),
    f7_verify_stores(host, target, unstable, stable),
    f7_verify_stores(host, target, stable, unstable),
  ]
  let expected = ["verify.unverified_replay_store"]
  assert_eq(actual, [expected, expected, expected, expected])
}
