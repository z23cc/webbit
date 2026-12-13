///|
test "M20 reconciliation rejects foreign, live and stale claims" {
  m20_run_store_test(() => {
    let store = MemoryIdempotencyStore::new(capacity=1, now_ms=() => 0L)
    let foreign = MemoryIdempotencyStore::new(capacity=1, now_ms=() => 0L)
    let replay_store = store as &IdempotencyStore
    let key = m20_scope("job")
    let lease = m20_claim(replay_store, "job", 20)
    let foreign_store = foreign as &IdempotencyStore
    let remote = m20_claim(foreign_store, "job", 20)
    assert_eq(lease.scope, remote.scope)
    assert_eq(lease.token, remote.token)
    guard store.uncertain_claims() is [claim] else {
      fail("expected the uncertain claim")
    }
    assert_eq(claim.scope, key)
    assert_eq(claim.digest_sha256, "digest")

    assert_false(foreign.confirm_aborted(claim))
    assert_false(foreign.confirm_completed(claim, m20_replay()))
    assert_eq(foreign_store.begin(key, "digest", 20), Uncertain)

    let wrong = StoredReplay::new(
      digest_sha256="other",
      outcome=Succeeded("wrong"),
    )
    assert_false(store.confirm_completed(claim, wrong))
    assert_eq(replay_store.begin(key, "digest", 20), Uncertain)

    lease.scope.acquiring = true
    assert_eq(store.uncertain_claims().length(), 0)
    assert_false(store.confirm_aborted(claim))
    assert_false(store.confirm_completed(claim, m20_replay()))
    lease.scope.acquiring = false
    lease.active = true
    assert_eq(store.uncertain_claims().length(), 0)
    assert_false(store.confirm_aborted(claim))
    assert_false(store.confirm_completed(claim, m20_replay()))
    lease.active = false

    assert_true(store.confirm_aborted(claim))
    assert_eq(store.uncertain_claims().length(), 0)
    let replacement = m20_claim(replay_store, "job", 20)
    assert_false(store.confirm_aborted(claim))
    assert_false(store.confirm_completed(claim, m20_replay()))
    assert_eq(replay_store.begin(key, "digest", 20), Uncertain)
    replay_store.complete(replacement, m20_replay())
    assert_eq(replay_store.begin(key, "digest", 20), Replay(m20_replay()))
  })
}

///|
test "M20 confirmation snapshots the result and starts the replay TTL" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store = MemoryIdempotencyStore::new(capacity=1, now_ms=() => now.val)
    let replay_store = store as &IdempotencyStore
    let key = m20_scope("job")
    ignore(m20_claim(replay_store, "job", 20))
    now.val = 100
    guard store.uncertain_claims() is [claim] else {
      fail("expected an uncertain claim past the replay TTL")
    }
    let items : Array[Json] = ["saved"]
    let saved = StoredReplay::new(
      digest_sha256="digest",
      outcome=Succeeded({ "items": Json::array(items) }),
    )
    let expected = StoredReplay::new(
      digest_sha256="digest",
      outcome=Succeeded({ "items": ["saved"] }),
    )
    assert_true(store.confirm_completed(claim, saved))
    items.push("input mutation")
    assert_eq(store.uncertain_claims().length(), 0)
    assert_false(store.confirm_aborted(claim))
    assert_false(store.confirm_completed(claim, m20_replay()))

    now.val = 119
    let replay = replay_store.begin(key, "digest", 20)
    assert_eq(replay, Replay(expected))
    guard replay
      is Replay({ outcome: Succeeded({ "items": Array(snapshot), .. }), .. }) else {
      fail("expected the replayed items")
    }
    snapshot.push("replay mutation")
    assert_eq(replay_store.begin(key, "digest", 20), Replay(expected))

    now.val = 120
    ignore(m20_claim(replay_store, "job", 20))
  })
}

///|
test "M20 tenant capacity preserves replay and recovers after abort and expiry" {
  m20_run_store_test(() => {
    for per_tenant_capacity in [1, 0, -1] {
      let now = Ref(0L)
      let store : &IdempotencyStore = MemoryIdempotencyStore::new(
        capacity=2,
        per_tenant_capacity~,
        now_ms=() => now.val,
      )
      let a = ReplayScope::new(
        tenant="tenant-a",
        subject="writer",
        op_name="write",
        key="one",
      )
      let a_next = ReplayScope::new(
        tenant="tenant-a",
        subject="other",
        op_name="write",
        key="two",
      )
      let b = ReplayScope::new(
        tenant="tenant-b",
        subject="writer",
        op_name="write",
        key="one",
      )
      let b_next = ReplayScope::new(
        tenant="tenant-b",
        subject="writer",
        op_name="write",
        key="two",
      )
      let c = ReplayScope::new(
        tenant="tenant-c",
        subject="writer",
        op_name="write",
        key="one",
      )
      guard store.begin(a, "digest", 20) is Claimed(a_lease) else {
        fail("expected the tenant-a claim")
      }
      store.complete(a_lease, m20_replay())
      assert_eq(store.begin(a_next, "digest", 20), CapacityExhausted)
      assert_eq(store.begin(a, "digest", 20), Replay(m20_replay()))
      guard store.begin(b, "digest", 20) is Claimed(b_lease) else {
        fail("expected the tenant-b claim")
      }
      assert_eq(store.begin(c, "digest", 20), CapacityExhausted)
      store.abort(b_lease)
      assert_true(store.begin(b_next, "digest", 20) is Claimed(_))
      now.val = 20
      assert_true(store.begin(a_next, "digest", 20) is Claimed(_))
    }
  })
}
