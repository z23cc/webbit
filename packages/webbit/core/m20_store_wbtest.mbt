///|
fn m20_run_inline(work : async () -> Unit noraise) -> Unit = "%async.run"

///|
// The in-memory store never suspends. Run these calls without an event loop
// so the dependency-free core exercises them on all supported targets.
fn m20_run_store_test(work : async () -> Unit) -> Unit raise {
  let result : Ref[Result[Unit, Error]?] = Ref(None)
  m20_run_inline(() => {
    result.val = Some(
      try work() catch {
        err => Err(err)
      } noraise {
        _ => Ok(())
      },
    )
  })
  match result.val {
    Some(Ok(_)) => ()
    Some(Err(err)) => raise err
    None => fail("the in-memory store unexpectedly suspended")
  }
}

///|
fn m20_scope(key : String) -> ReplayScope {
  ReplayScope::new(tenant="tenant", subject="writer", op_name="write", key~)
}

///|
fn m20_replay() -> StoredReplay {
  StoredReplay::new(digest_sha256="digest", outcome=Succeeded("saved"))
}

///|
async fn m20_claim(
  store : &IdempotencyStore,
  key : String,
  ttl : Int32,
) -> ReplayLease {
  guard store.begin(m20_scope(key), "digest", ttl) is Claimed(lease) else {
    fail("expected a claim for \{key}")
  }
  lease
}

///|
test "M20 an expired record frees capacity at its deadline" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=1, now_ms=() => {
      now.val
    })
    let lease = m20_claim(store, "first", 50)
    store.complete(lease, m20_replay())
    now.val = 49
    assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
    now.val = 50
    ignore(m20_claim(store, "next", 50))
  })
}

///|
test "M20 abort immediately frees capacity" {
  m20_run_store_test(() => {
    let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=1, now_ms=() => {
      0L
    })
    let pending = m20_claim(store, "pending", 50)
    assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
    store.abort(pending)
    ignore(m20_claim(store, "next", 50))
  })
}

///|
test "M20 replay TTL starts at completion" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=1, now_ms=() => {
      now.val
    })
    let lease = m20_claim(store, "job", 50)
    now.val = 100
    store.complete(lease, m20_replay())
    now.val = 120
    assert_eq(store.begin(m20_scope("job"), "digest", 50), Replay(m20_replay()))
    now.val = 150
    ignore(m20_claim(store, "job", 50))
  })
}

///|
test "M20 a later completion with a short TTL expires before the long TTL" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=2, now_ms=() => {
      now.val
    })
    let long = m20_claim(store, "long", 100)
    store.complete(long, m20_replay())
    now.val = 10
    let short = m20_claim(store, "short", 20)
    store.complete(short, m20_replay())
    assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)

    now.val = 31
    assert_eq(
      store.begin(m20_scope("long"), "digest", 50),
      Replay(m20_replay()),
    )
    ignore(m20_claim(store, "short", 50))
    assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
  })
}

///|
test "M20 zero and negative TTL records retain capacity indefinitely" {
  m20_run_store_test(() => {
    for ttl in [0, -1] {
      let now = Ref(0L)
      let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=1, now_ms=() => {
        now.val
      })
      let lease = m20_claim(store, "held", ttl)
      store.complete(lease, m20_replay())
      now.val = 9_000_000_000L
      assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
      assert_eq(
        store.begin(m20_scope("held"), "digest", 50),
        Replay(m20_replay()),
      )
    }
  })
}

///|
test "M20 zero and negative capacity each admit exactly one key" {
  m20_run_store_test(() => {
    for capacity in [0, -1] {
      let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity~, now_ms=() => {
        0L
      })
      ignore(m20_claim(store, "first", 50))
      assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
    }
  })
}

///|
test "M20 an expired key gets a fresh lease that rejects stale settlement" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=1, now_ms=() => {
      now.val
    })
    let old = m20_claim(store, "job", 20)
    store.complete(old, m20_replay())
    now.val = 20
    let fresh = m20_claim(store, "job", 50)
    assert_true(fresh.token != old.token)

    let rejected = try store.complete(old, m20_replay()) catch {
      _ => true
    } noraise {
      _ => false
    }
    assert_true(rejected)
    store.abort(old)
    assert_eq(store.begin(m20_scope("job"), "digest", 50), Uncertain)
    store.complete(fresh, m20_replay())
    assert_eq(store.begin(m20_scope("job"), "digest", 50), Replay(m20_replay()))
  })
}

///|
test "M20 a full store preserves active, uncertain, mismatched, and completed keys" {
  m20_run_store_test(() => {
    let store : &IdempotencyStore = MemoryIdempotencyStore::new(capacity=1, now_ms=() => {
      0L
    })
    let owner = m20_scope("held")
    owner.acquiring = true
    guard store.begin(owner, "digest", 50) is Claimed(lease) else {
      fail("expected the initial claim")
    }
    let retry = m20_scope("held")
    assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
    assert_eq(store.begin(retry, "digest", 50), InFlight)

    owner.acquiring = false
    lease.active = true
    assert_eq(store.begin(retry, "digest", 50), InFlight)
    assert_eq(store.begin(retry, "other", 50), DigestMismatch)

    lease.active = false
    assert_eq(store.begin(retry, "digest", 50), Uncertain)
    assert_eq(store.begin(retry, "other", 50), DigestMismatch)
    let saved = StoredReplay::new(
      digest_sha256="digest",
      outcome=Succeeded("saved"),
    )
    store.complete(lease, saved)
    assert_eq(store.begin(m20_scope("next"), "digest", 50), CapacityExhausted)
    assert_eq(store.begin(retry, "digest", 50), Replay(saved))
    assert_eq(store.begin(retry, "other", 50), DigestMismatch)
  })
}

///|
fn m20_assert_bounded(store : MemoryIdempotencyStore) -> Unit raise {
  assert_true(store.expiry.length() <= store.capacity)
  assert_true(store.slots.length() <= store.capacity)
}

///|
test "M20 repeated claims, completions, expirations and aborts keep storage bounded" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store = MemoryIdempotencyStore::new(capacity=3, now_ms=() => now.val)
    let replay_store = store as &IdempotencyStore
    let saved = StoredReplay::new(
      digest_sha256="digest",
      outcome=Succeeded("saved"),
    )
    for round in 0..<256 {
      now.val = round.to_int64() * 10L
      for ttl in [3, 1, 2] {
        let scope = m20_scope("\{round}-\{ttl}")
        guard replay_store.begin(scope, "digest", ttl) is Claimed(lease) else {
          fail("expected capacity after expiry or abort")
        }
        m20_assert_bounded(store)
        if (round + ttl) % 4 == 0 {
          replay_store.abort(lease)
          m20_assert_bounded(store)
          guard replay_store.begin(scope, "digest", ttl) is Claimed(replacement) else {
            fail("expected to reclaim after abort")
          }
          m20_assert_bounded(store)
          replay_store.complete(replacement, saved)
        } else {
          replay_store.complete(lease, saved)
        }
        m20_assert_bounded(store)
      }
      assert_eq(store.expiry.length(), store.capacity)
      assert_eq(store.slots.length(), store.capacity)
    }
  })
}

///|
test "M20 a stale expiry entry cannot delete a newer completed generation" {
  m20_run_store_test(() => {
    let now = Ref(0L)
    let store = MemoryIdempotencyStore::new(capacity=2, now_ms=() => now.val)
    let replay_store = store as &IdempotencyStore
    let scope = m20_scope("job")
    let old_value = StoredReplay::new(
      digest_sha256="digest",
      outcome=Succeeded("old"),
    )
    let new_value = StoredReplay::new(
      digest_sha256="digest",
      outcome=Succeeded("new"),
    )
    guard replay_store.begin(scope, "digest", 20) is Claimed(old) else {
      fail("expected the initial claim")
    }
    replay_store.complete(old, old_value)
    let stale = store.expiry.peek().unwrap()

    now.val = 20
    guard replay_store.begin(scope, "digest", 100) is Claimed(fresh) else {
      fail("expected a new claim after expiry")
    }
    replay_store.complete(fresh, new_value)
    // Reinsert the expired entry to exercise the generation check directly.
    store.expiry.push(stale)
    assert_eq(store.expiry.length(), 2)
    assert_eq(replay_store.begin(scope, "digest", 100), Replay(new_value))
    assert_eq(store.expiry.length(), 1)

    now.val = 120
    assert_true(replay_store.begin(scope, "digest", 100) is Claimed(_))
  })
}
