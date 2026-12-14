///|
#derive(Eq)
priv struct ConformanceInput {
  item : String
  mode : String
}

///|
#derive(Eq)
priv struct ConformanceOutput {
  item : String
  writes : Int32
}

///|
priv suberror ConformanceError {
  BusinessRejected
  RemoteUncertain
}

///|
impl @spec.IntoFault for ConformanceError with fn fault(self) {
  match self {
    BusinessRejected =>
      @spec.Fault::conflict(
        code="conformance.rejected",
        message="rejected before commit",
        hint="Retry after fixing input.",
      )
    RemoteUncertain =>
      @spec.Fault::outcome_unknown(
        code="conformance.remote_uncertain",
        message="remote call timed out after possible commit",
      )
  }
}

///|
fn describe_begin(claim : @core.BeginReplay) -> String {
  match claim {
    Claimed(_) => "Claimed"
    Replay(_) => "Replay"
    InFlight => "InFlight"
    Uncertain => "Uncertain"
    DigestMismatch => "DigestMismatch"
    CapacityExhausted => "CapacityExhausted"
  }
}

///|
fn describe_call(res : Result[ConformanceOutput, @spec.Fault]) -> String {
  match res {
    Ok(out) => "Ok(item=\{out.item}, writes=\{out.writes})"
    Err(f) => "Err(\{f.code})"
  }
}

///|
fn conformance_spec(
  name : String,
  replay : @spec.ReplayPolicy,
) -> @spec.OpSpec[ConformanceInput, ConformanceOutput, ConformanceError] {
  @spec.OpSpec::new(
    name~,
    toolset="conformance",
    summary="Store conformance write",
    effect=Mutating,
    idempotent=false,
    replay~,
    input=@schema.record(item => mode => ConformanceInput::{ item, mode, }, b => {
      b
      .req("item", @schema.string(min_len=1), v => v.item)
      .req("mode", @schema.string(min_len=1), v => v.mode)
    }),
    output=@schema.record(
      item => writes => ConformanceOutput::{ item, writes, },
      b => {
        b
        .req("item", @schema.string(min_len=1), v => v.item)
        .req("writes", @schema.int(min=1), v => v.writes)
      },
    ),
    input_samples=[{ item: "alpha", mode: "ok", }],
    output_samples=[{ item: "alpha", writes: 1, }],
    error_samples=[BusinessRejected, RemoteUncertain],
  )
}

///|
/// Verify that an `IdempotencyStore` implementation honors the core replay,
/// lease-token, scope isolation, `abort`, `abandon`, `OutcomeUnknown`, and TTL
/// contracts.
///
/// Set `releases_on_local_rollback=true` ONLY for single-database stores whose
/// own transaction atomically covers all side effects and physically rolls back
/// inside `abandon`. Pass `advance_ms` with `ttl_ms > 0` to verify that
/// completed results expire after `ttl_ms` while unresolved claims never expire.
pub async fn check_idempotency_store_conformance(
  store : &@core.IdempotencyStore,
  ttl_ms~ : Int32 = 5_000,
  advance_ms? : (Int64) -> Unit,
  releases_on_local_rollback~ : Bool = false,
) -> ConformanceFailure? {
  // 1. Direct begin -> complete -> replay + digest mismatch + JSON snapshot isolation
  let s1 = @core.ReplayScope::new(
    tenant="t-a",
    subject="alice",
    op_name="conformance_direct",
    key="k-direct-1",
  )
  let digest1 = "sha256:direct-1"
  let lease1 = match
    (store.begin(s1, digest1, ttl_ms) catch {
      _ =>
        return Some(
          TransportError("store.begin failed on fresh scope k-direct-1"),
        )
    }) {
    Claimed(l) => l
    other =>
      return Some(
        SecurityViolation(
          "expected Claimed for k-direct-1, got \{describe_begin(other)}",
        ),
      )
  }

  // Bogus lease token must not complete, abort, or abandon a live claim.
  let bogus = @core.ReplayLease::new(scope=s1, token="bogus-token-never-valid")
  let bogus_ok : Json = { "ok": "tampered" }
  let bogus_completed = try {
    store.complete(
      bogus,
      @core.StoredReplay::new(
        digest_sha256=digest1,
        outcome=Succeeded(bogus_ok),
      ),
    )
    true
  } catch {
    _ => false
  }
  if bogus_completed {
    return Some(
      SecurityViolation("store.complete accepted a bogus lease token"),
    )
  }
  // abort/abandon with a bogus token may raise or no-op, but MUST NOT release
  // or corrupt the live claim held by lease1.
  store.abort(bogus) catch {
    _ => ()
  }
  store.abandon(bogus) catch {
    _ => ()
  }

  let original : Json = { "nested": { "count": 1 } }
  store.complete(
    lease1,
    @core.StoredReplay::new(digest_sha256=digest1, outcome=Succeeded(original)),
  ) catch {
    _ =>
      return Some(
        TransportError("store.complete failed with valid lease k-direct-1"),
      )
  }
  // Mutating the JSON object passed to complete must not corrupt stored replay.
  if original is Object(m) {
    m["nested"] = { "count": 999 }
  }
  match
    (store.begin(s1, digest1, ttl_ms) catch {
      _ => return Some(TransportError("store.begin failed on replay lookup"))
    }) {
    Replay(stored) =>
      match stored.outcome {
        Succeeded(val) => {
          let expected : Json = { "nested": { "count": 1 } }
          if val != expected {
            return Some(
              OutputMismatch(
                "stored replay JSON was not isolated from post-complete mutation",
              ),
            )
          }
          if val is Object(m) {
            m["nested"] = { "count": 777 }
          }
        }
        OutputContractViolation =>
          return Some(
            OutputMismatch(
              "expected Succeeded replay, got OutputContractViolation",
            ),
          )
      }
    other =>
      return Some(
        OutputMismatch(
          "expected Replay for k-direct-1, got \{describe_begin(other)}",
        ),
      )
  }
  // Mutating the JSON returned by the first replay must not corrupt the second.
  match
    (store.begin(s1, digest1, ttl_ms) catch {
      _ => return Some(TransportError("store.begin failed on second replay"))
    }) {
    Replay(stored) =>
      if stored.outcome != Succeeded({ "nested": { "count": 1 } }) {
        return Some(
          OutputMismatch(
            "stored replay JSON was not isolated from post-read mutation",
          ),
        )
      }
    other =>
      return Some(
        OutputMismatch(
          "expected second Replay for k-direct-1, got \{describe_begin(other)}",
        ),
      )
  }
  // Changed digest under same scope must return DigestMismatch.
  match
    (store.begin(s1, "sha256:different", ttl_ms) catch {
      _ =>
        return Some(
          TransportError("store.begin failed on digest mismatch check"),
        )
    }) {
    DigestMismatch => ()
    other =>
      return Some(
        SecurityViolation(
          "expected DigestMismatch for changed digest, got \{describe_begin(other)}",
        ),
      )
  }

  // 2. Scope isolation across tenant, subject, op_name, and key
  for
    isolated in [
      @core.ReplayScope::new(
        tenant="t-b",
        subject="alice",
        op_name="conformance_direct",
        key="k-direct-1",
      ),
      @core.ReplayScope::new(
        tenant="t-a",
        subject="bob",
        op_name="conformance_direct",
        key="k-direct-1",
      ),
      @core.ReplayScope::new(
        tenant="t-a",
        subject="alice",
        op_name="conformance_other",
        key="k-direct-1",
      ),
    ] {
    match
      (store.begin(isolated, digest1, ttl_ms) catch {
        _ =>
          return Some(
            TransportError(
              "store.begin failed on isolated scope \{isolated.tenant}/\{isolated.subject}/\{isolated.op_name}",
            ),
          )
      }) {
      Claimed(lease) =>
        store.abort(lease) catch {
          _ =>
            return Some(TransportError("store.abort failed on isolated scope"))
        }
      other =>
        return Some(
          SecurityViolation(
            "scope isolation violated for \{isolated.tenant}/\{isolated.subject}/\{isolated.op_name}: got \{describe_begin(other)}",
          ),
        )
    }
  }

  // 3. OutputContractViolation outcome must be persisted and replayed cleanly
  let s_ocv = @core.ReplayScope::new(
    tenant="t-a",
    subject="alice",
    op_name="conformance_direct",
    key="k-ocv-1",
  )
  match
    (store.begin(s_ocv, "sha256:ocv", ttl_ms) catch {
      _ => return Some(TransportError("store.begin failed for k-ocv-1"))
    }) {
    Claimed(lease) =>
      store.complete(
        lease,
        @core.StoredReplay::new(
          digest_sha256="sha256:ocv",
          outcome=OutputContractViolation,
        ),
      ) catch {
        _ => return Some(TransportError("store.complete failed for k-ocv-1"))
      }
    other =>
      return Some(
        SecurityViolation(
          "expected Claimed for k-ocv-1, got \{describe_begin(other)}",
        ),
      )
  }
  match
    (store.begin(s_ocv, "sha256:ocv", ttl_ms) catch {
      _ => return Some(TransportError("store.begin failed replaying k-ocv-1"))
    }) {
    Replay(stored) =>
      if stored.outcome != OutputContractViolation {
        return Some(
          OutputMismatch("expected OutputContractViolation replay for k-ocv-1"),
        )
      }
    other =>
      return Some(
        OutputMismatch(
          "expected Replay(OutputContractViolation), got \{describe_begin(other)}",
        ),
      )
  }

  // 4. Kernel-driven App::call verification: abort on business error,
  //    abandon on Fault::outcome_unknown (both Required & Optional), and
  //    unblocked follow-up write on another key.
  let writes : Ref[Int32] = { val: 0, }
  let req_spec = conformance_spec("conformance_req", Required)
  let opt_spec = conformance_spec("conformance_opt", Optional)
  let app : @core.App[Unit] = @core.App::new()
  let policy : @core.Policy[Unit, @core.Principal] = @core.Policy::require_scopes([
      "write",
    ],
  )
  let handler : async (@core.Principal, ConformanceInput) -> ConformanceOutput raise ConformanceError = (
    _,
    input,
  ) => {
    if input.mode == "reject" {
      raise BusinessRejected
    }
    writes.val += 1
    if input.mode == "unknown" {
      raise RemoteUncertain
    }
    { item: input.item, writes: writes.val, }
  }
  app.add(@core.bind(req_spec, policy, handler))
  app.add(@core.bind(opt_spec, policy, handler))

  let trace = @core.MemoryTraceSink::new()
  let deps = @core.RuntimeDeps::new(
    idempotency=store,
    trace=trace as &@core.TraceSink,
    replay_ttl_ms=ttl_ms,
  )
  let principal = @core.Principal::from_bearer(
    @core.Identity::new(subject="alice", tenant="t-a", scopes=["write"]),
  )

  // 4a. Business error releases key cleanly so retry with same key succeeds.
  let rej = app.call(
    req_spec,
    (),
    { item: "alpha", mode: "reject", },
    principal~,
    deps~,
    req=@core.RequestMeta::new(replay_key="k-app-abort"),
  )
  if !(rej is Err(f) && f.code == "conformance.rejected") {
    return Some(
      FaultMismatch("expected conformance.rejected, got \{describe_call(rej)}"),
    )
  }
  let ok_after_abort = app.call(
    req_spec,
    (),
    { item: "alpha", mode: "ok", },
    principal~,
    deps~,
    req=@core.RequestMeta::new(replay_key="k-app-abort"),
  )
  if !(ok_after_abort is Ok(out) && out.writes == 1) {
    return Some(
      OutputMismatch(
        "expected retry after abort to succeed with writes=1, got \{describe_call(ok_after_abort)}",
      ),
    )
  }

  // 4b. OutcomeUnknown on Required AND keyed Optional invokes abandon, never abort.
  for pair in [(req_spec, "k-app-unk-req"), (opt_spec, "k-app-unk-opt")] {
    let (spec, key) = pair
    let before_writes = writes.val
    let unk = app.call(
      spec,
      (),
      { item: "alpha", mode: "unknown", },
      principal~,
      deps~,
      req=@core.RequestMeta::new(replay_key=key),
    )
    if !(unk is Err(f) && f.code == "conformance.remote_uncertain") {
      return Some(
        FaultMismatch(
          "expected conformance.remote_uncertain for \{key}, got \{describe_call(unk)}",
        ),
      )
    }
    let retry_unk = app.call(
      spec,
      (),
      { item: "alpha", mode: "unknown", },
      principal~,
      deps~,
      req=@core.RequestMeta::new(replay_key=key),
    )
    if releases_on_local_rollback {
      if !(retry_unk is Err(f) && f.code == "conformance.remote_uncertain") {
        return Some(
          FaultMismatch(
            "releases_on_local_rollback store should allow re-claim after abandon for \{key}, got \{describe_call(retry_unk)}",
          ),
        )
      }
    } else {
      if !(retry_unk is Err(f) && f.code == "idempotency.outcome_unknown") {
        return Some(
          SecurityViolation(
            "expected idempotency.outcome_unknown after OutcomeUnknown for \{key}, got \{describe_call(retry_unk)}",
          ),
        )
      }
      if writes.val != before_writes + 1 {
        return Some(
          MutationCountMismatch(expected=before_writes + 1, actual=writes.val),
        )
      }
    }
    // Unrelated key must succeed immediately (proving no leaked lock).
    let other_ok = app.call(
      req_spec,
      (),
      { item: "beta", mode: "ok", },
      principal~,
      deps~,
      req=@core.RequestMeta::new(replay_key="\{key}-other"),
    )
    if !(other_ok is Ok(_)) {
      return Some(
        SecurityViolation(
          "unrelated write failed after abandon of \{key}: \{describe_call(other_ok)}",
        ),
      )
    }
  }

  // 5. Optional TTL check: completed results expire, unresolved claims NEVER expire.
  if advance_ms is Some(advance) && ttl_ms > 0 {
    advance(ttl_ms.to_int64() + 1L)
    match
      (store.begin(s1, digest1, ttl_ms) catch {
        _ =>
          return Some(
            TransportError("store.begin failed after TTL expiry for k-direct-1"),
          )
      }) {
      Claimed(lease) =>
        store.abort(lease) catch {
          _ =>
            return Some(TransportError("store.abort failed after TTL re-claim"))
        }
      other =>
        return Some(
          SecurityViolation(
            "expected expired completed key k-direct-1 to re-claim, got \{describe_begin(other)}",
          ),
        )
    }
    if !releases_on_local_rollback {
      let retry_after_ttl = app.call(
        req_spec,
        (),
        { item: "alpha", mode: "unknown", },
        principal~,
        deps~,
        req=@core.RequestMeta::new(replay_key="k-app-unk-req"),
      )
      if !(retry_after_ttl is Err(f) && f.code == "idempotency.outcome_unknown") {
        return Some(
          SecurityViolation(
            "unresolved claim expired after replay TTL: got \{describe_call(retry_after_ttl)}",
          ),
        )
      }
    }
  }

  // 6. TraceEvent must record tenant automatically.
  if trace.events.is_empty() || trace.events[0].tenant != Some("t-a") {
    return Some(TraceMismatch("expected TraceEvent.tenant == Some(\"t-a\")"))
  }

  None
}
