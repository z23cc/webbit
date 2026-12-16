///|
fn catalog_fault_app(
  effect~ : @wb.Effect,
  policy~ : @wb.Policy[Unit, Unit] = @wb.Policy::public_unit(),
  replay~ : @wb.ReplayPolicy = Optional,
  run~ : async (Unit, Int32) -> Int32 raise @wb.PolicyError = (_, value) =>
    value,
  authorize? : async (Unit, Int32) -> Unit raise @wb.PolicyError,
  reconcile~ : Bool = false,
) -> @wb.App[Unit] {
  let app = @wb.App::new()
  let spec = @wb.OpSpec::new(
    name="catalog_probe",
    summary="Probe kernel faults",
    effect~,
    replay~,
    reconcile_ops=if reconcile { ["catalog_lookup"] } else { [] },
    input=@wb.int(min=1),
    output=@wb.int(min=1),
    input_samples=[1],
    output_samples=[1],
  )
  app.add(@wb.bind(spec, policy, run, authorize?))
  let lookup : @wb.OpSpec[Unit, Int32, @wb.PolicyError] = @wb.OpSpec::new(
    name="catalog_lookup",
    summary="Look up the write result",
    effect=ReadOnly,
    input=@wb.empty_object(),
    output=@wb.int(),
    input_samples=[()],
    output_samples=[1],
  )
  if reconcile {
    app.add(@wb.bind(lookup, @wb.Policy::public_unit(), (_, _) => 1))
  }
  app
}

///|
fn assert_ir_runtime_fault(
  app : @wb.App[Unit],
  result : Result[Json, @wb.Fault],
  code : String,
  category : @wb.FaultCategory,
  category_label : String,
  principal? : @wb.Principal,
  compare_hint~ : Bool = true,
) -> Unit raise {
  guard result is Err(fault) else { fail("expected runtime fault \{code}") }
  assert_eq(fault.code, code)
  assert_eq(fault.category, category)
  let ir = @wb.render_contract_ir(app, @wb.DiscoveryConfig::new(), principal?)
  guard ir is { "operations": Array(operations), .. } else {
    fail("expected operations in the contract IR")
  }
  for op in operations {
    if op is { "name": "catalog_probe", "fault_catalog": Array(catalog), .. } {
      let matches = catalog.filter(entry => {
        entry is { "code": String(entry_code), .. } && entry_code == code
      })
      assert_eq(matches.length(), 1, msg="catalog entry count for \{code}")
      guard matches[0] is Object(entry) && fault.to_json() is Object(runtime) else {
        fail("expected fault objects")
      }
      assert_eq(entry.get("source"), Some(Json::string("standard")))
      assert_eq(entry.get("category"), Some(Json::string(category_label)))
      assert_eq(entry.get("http_status"), runtime.get("status"))
      for field in ["code", "retryable", "write_outcome"] {
        assert_eq(entry.get(field), runtime.get(field), msg="\{code}.\{field}")
      }
      for field in ["retry_after_ms", "hint", "suggested_ops"] {
        if field != "hint" || compare_hint {
          let fallback = if field == "suggested_ops" {
            Json::array([])
          } else {
            Json::null()
          }
          assert_eq(
            entry.get(field),
            Some(runtime.get(field).unwrap_or(fallback)),
            msg="\{code}.\{field}",
          )
        }
      }
      return
    }
  }
  fail("expected catalog_probe in the contract IR")
}

///|
priv suberror CatalogStoreFailure

///|
priv enum CatalogStore {
  Pending
  UncertainClaim
  Full
  FailBegin
  FailComplete
  FailAbort
  FailAbandon
}

///|
impl @wb.IdempotencyStore for CatalogStore with fn begin(self, scope, _, _) {
  match self {
    Pending => InFlight
    UncertainClaim => Uncertain
    Full => CapacityExhausted
    FailBegin => raise CatalogStoreFailure
    FailComplete | FailAbort | FailAbandon =>
      Claimed(@wb.ReplayLease::new(scope~, token="catalog-probe"))
  }
}

///|
impl @wb.IdempotencyStore for CatalogStore with fn complete(self, _, _) {
  assert_true(self is FailComplete)
  raise CatalogStoreFailure
}

///|
impl @wb.IdempotencyStore for CatalogStore with fn abort(self, _) {
  assert_true(self is FailAbort)
  raise CatalogStoreFailure
}

///|
impl @wb.IdempotencyStore for CatalogStore with fn abandon(self, _) {
  assert_true(self is FailAbandon)
  raise CatalogStoreFailure
}

///|
priv suberror UnknownWriteFault

///|
impl @wb.IntoFault for UnknownWriteFault with fn fault(_) {
  @wb.Fault::outcome_unknown(
    code="catalog.uncertain",
    message="write outcome could not be confirmed",
    hint="Reconcile before retrying.",
  )
}

///|
async test "Contract IR includes the kernel fault returned when releasing a replay claim fails" {
  let app = catalog_fault_app(effect=Mutating, run=(_, _) => {
    raise @wb.PolicyError::Forbidden("handler refused the write")
  })
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_stdio_launcher(subject="catalog-tester")
  let result = app.invoke(
    "catalog_probe",
    (),
    Some(principal),
    Json::number(1),
    deps=@wb.RuntimeDeps::new(idempotency=CatalogStore::FailAbort),
    req=@wb.RequestMeta::new(replay_key="failed-release"),
  )
  assert_ir_runtime_fault(
    app,
    result,
    "idempotency.release_failed",
    Internal,
    "internal",
    principal~,
  )
}

///|
async test "Contract IR matches runtime validation, access, and missing-key faults" {
  let app = catalog_fault_app(
    effect=Mutating,
    replay=Required,
    policy=@wb.Policy::authenticated(scopes=["catalog:write"], grant=(_, _) => {
      ()
    }),
  )
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_stdio_launcher(subject="catalog-tester", scopes=[
    "catalog:write",
  ])
  let no_scope = @wb.Principal::from_stdio_launcher(subject="catalog-tester")
  let key = @wb.RequestMeta::new(replay_key="catalog-key")
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), Some(principal), Json::number(0), req=key),
    "input.invalid",
    Validation,
    "validation",
    principal~,
  )
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), None, Json::number(1)),
    "auth.unauthorized",
    Unauthorized,
    "unauthorized",
    principal~,
  )
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), Some(no_scope), Json::number(1)),
    "auth.forbidden",
    Forbidden,
    "forbidden",
    principal~,
    compare_hint=false,
  )
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), Some(principal), Json::number(1)),
    "idempotency.key_required",
    Validation,
    "validation",
    principal~,
  )
}

///|
async test "Contract IR carries the auth faults a Public operation can still return" {
  // `access: Public` does not mean "cannot reject". A `public_with` grant and a
  // per-record `authorize` both raise `PolicyError`, which the kernel maps to
  // these two codes, so a catalog keyed off `access` alone leaves a generated
  // client unable to narrow on a fault it really receives.
  let grant_rejects = catalog_fault_app(
    effect=ReadOnly,
    policy=@wb.Policy::public_with((_, principal) => {
      if principal is None {
        raise Unauthenticated("this public read still wants a caller")
      }
    }),
  )
  assert_eq(grant_rejects.verify(strict=true), [])
  assert_ir_runtime_fault(
    grant_rejects,
    grant_rejects.invoke("catalog_probe", (), None, Json::number(1)),
    "auth.unauthorized",
    Unauthorized,
    "unauthorized",
    compare_hint=false,
  )

  let authorize_rejects = catalog_fault_app(effect=ReadOnly, authorize=(_, _) => {
    raise Forbidden("not your record")
  })
  assert_eq(authorize_rejects.verify(strict=true), [])
  assert_ir_runtime_fault(
    authorize_rejects,
    authorize_rejects.invoke("catalog_probe", (), None, Json::number(1)),
    "auth.forbidden",
    Forbidden,
    "forbidden",
    compare_hint=false,
  )

  // A plain `public_unit` operation still publishes neither code, so the fix
  // does not widen every public read's union.
  let plain = catalog_fault_app(effect=ReadOnly)
  let ir = @wb.render_contract_ir(plain, @wb.DiscoveryConfig::new())
  guard ir is { "operations": Array(operations), .. } else {
    fail("expected operations in the contract IR")
  }
  for op in operations {
    if op is { "name": "catalog_probe", "fault_catalog": Array(catalog), .. } {
      let codes = catalog.filter(entry => {
        entry is { "code": String(code), .. } &&
        (code == "auth.unauthorized" || code == "auth.forbidden")
      })
      assert_eq(codes.length(), 0, msg="public_unit must publish no auth code")
    }
  }
}

///|
async test "Contract IR matches runtime faults before replay claim acquisition" {
  let app = catalog_fault_app(effect=Mutating)
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_stdio_launcher(subject="catalog-tester")
  let key = @wb.RequestMeta::new(replay_key="catalog-key")
  let input = Json::number(1)
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), None, input, req=key),
    "idempotency.auth_required",
    Unauthorized,
    "unauthorized",
  )
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), Some(principal), input, req=key),
    "idempotency.store_not_configured",
    Internal,
    "internal",
  )

  let deps = @wb.RuntimeDeps::new(
    idempotency=@wb.MemoryIdempotencyStore::new(now_ms=() => 0),
  )
  assert_eq(
    app.invoke("catalog_probe", (), Some(principal), input, deps~, req=key),
    Ok(input),
  )
  assert_ir_runtime_fault(
    app,
    app.invoke(
      "catalog_probe",
      (),
      Some(principal),
      Json::number(2),
      deps~,
      req=key,
    ),
    "idempotency.digest_mismatch",
    Conflict,
    "conflict",
  )
}

///|
async test "Contract IR matches runtime claim and settlement faults" {
  let app = catalog_fault_app(effect=Mutating, reconcile=true)
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_stdio_launcher(subject="catalog-tester")
  let key = @wb.RequestMeta::new(replay_key="catalog-key")
  let cases : Array[(CatalogStore, String, @wb.FaultCategory, String)] = [
    (Pending, "idempotency.in_flight", Conflict, "conflict"),
    (UncertainClaim, "idempotency.outcome_unknown", Conflict, "conflict"),
    (Full, "idempotency.capacity_exhausted", Transient, "transient"),
    (FailBegin, "idempotency.store_unavailable", Transient, "transient"),
    (FailComplete, "idempotency.settle_failed", Internal, "internal"),
  ]
  for (store, code, category, label) in cases {
    let deps = @wb.RuntimeDeps::new(idempotency=store)
    assert_ir_runtime_fault(
      app,
      app.invoke(
        "catalog_probe",
        (),
        Some(principal),
        Json::number(1),
        deps~,
        req=key,
      ),
      code,
      category,
      label,
    )
  }
}

///|
async test "Contract IR matches effect-specific output contract faults" {
  for
    (effect, outcome) in [
      (@wb.Effect::ReadOnly, @wb.WriteOutcome::Known),
      (Mutating, Unknown),
    ] {
    let app = catalog_fault_app(effect~, run=(_, _) => 0)
    assert_eq(app.verify(strict=true), [])
    let result = app.invoke("catalog_probe", (), None, Json::number(1))
    guard result is Err(fault) else {
      fail("expected an output contract fault")
    }
    assert_eq(fault.write_outcome, outcome)
    assert_ir_runtime_fault(
      app,
      result,
      "internal.output_contract",
      Internal,
      "internal",
    )
  }
}

///|
async test "Contract IR matches the runtime fault for an invalid replay policy" {
  let app = catalog_fault_app(effect=Mutating, replay=Required)
  assert_true(
    app
    .verify(strict=true)
    .any(issue => issue.code == "verify.invalid_replay_policy"),
  )
  assert_ir_runtime_fault(
    app,
    app.invoke("catalog_probe", (), None, Json::number(1)),
    "internal.invalid_replay_policy",
    Internal,
    "internal",
  )
}

///|
async test "idempotency.abandon_failed reaches TraceEvent.cause_code only and stays out of the catalog" {
  let app : @wb.App[Unit] = @wb.App::new()
  let spec : @wb.OpSpec[Int32, Int32, UnknownWriteFault] = @wb.OpSpec::new(
    name="catalog_probe",
    summary="Probe abandon failure",
    effect=Mutating,
    input=@wb.int(min=1),
    output=@wb.int(min=1),
    input_samples=[1],
    output_samples=[1],
    error_samples=[UnknownWriteFault],
  )
  app.add(
    @wb.bind(spec, @wb.Policy::public_unit(), (_, _) => raise UnknownWriteFault),
  )
  assert_eq(app.verify(strict=true), [])
  let principal = @wb.Principal::from_stdio_launcher(subject="catalog-tester")
  let trace = @wb.MemoryTraceSink::new()
  let deps = @wb.RuntimeDeps::new(idempotency=CatalogStore::FailAbandon, trace~)
  let result = app.invoke(
    "catalog_probe",
    (),
    Some(principal),
    Json::number(1),
    deps~,
    req=@wb.RequestMeta::new(replay_key="failed-abandon"),
  )
  // The caller receives the handler's uncertain fault, never `abandon_failed`.
  guard result is Err(fault) else {
    fail("expected handler's uncertain write fault")
  }
  assert_eq(fault.code, "catalog.uncertain")
  assert_eq(fault.write_outcome, Unknown)

  // `abandon_failed` appears solely in `TraceEvent.cause_code`.
  assert_eq(trace.events.length(), 1)
  let event = trace.events[0]
  assert_false(event.succeeded)
  assert_false(event.replayed)
  assert_eq(event.fault_code, Some("catalog.uncertain"))
  assert_eq(event.cause_code, Some("idempotency.abandon_failed"))

  // Neither the standard catalog nor the rendered Contract IR publishes it.
  assert_false(
    app.all_ops()[0]
    .standard_fault_catalog()
    .any(entry => entry.code == "idempotency.abandon_failed"),
  )
  let ir = @wb.render_contract_ir(app, @wb.DiscoveryConfig::new(), principal~)
  guard ir is { "operations": [{ "fault_catalog": Array(catalog), .. }], .. } else {
    fail("expected catalog_probe fault_catalog in the contract IR")
  }
  assert_false(
    catalog.any(entry => entry is { "code": "idempotency.abandon_failed", .. }),
  )
}
