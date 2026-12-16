///|
fn catalog_spec(
  name~ : String,
  effect~ : @spec.Effect,
  replay~ : @spec.ReplayPolicy,
) -> @spec.OpSpec[String, Int32, PolicyError] {
  let input : @schema.Schema[String] = @schema.object(b => {
    let id = b.req("id", @schema.string(), value => value)
    r => r.get(id)
  })
  @spec.OpSpec::new(
    name~,
    summary="Catalog probe",
    effect~,
    replay~,
    input~,
    output=@schema.int(),
    input_samples=["probe"],
    output_samples=[1],
  )
}

///|
fn catalog_codes(
  effect~ : @spec.Effect,
  replay~ : @spec.ReplayPolicy,
  public~ : Bool,
) -> Array[String] {
  let app : App[Unit] = App::new()
  let spec = catalog_spec(name="probe", effect~, replay~)
  if public {
    app.add(bind(spec, Policy::public_unit(), (_, value) => value.length()))
  } else {
    app.add(
      bind(spec, Policy::require_scopes(["probe:write"]), (_, value) => {
        value.length()
      }),
    )
  }
  app.all_ops()[0].standard_fault_catalog().map(f => f.code)
}

///|
test "a read advertises no keyed-write fault, and every write advertises all of them" {
  let read_codes = catalog_codes(effect=ReadOnly, replay=Optional, public=false)
  assert_eq(read_codes, [
    "input.invalid", "auth.unauthorized", "auth.forbidden", "internal.output_contract",
  ])

  // Every fault `bind` can hand back on the keyed-write path. A kernel fault
  // added to `op.mbt` or `idempotency.mbt` without a catalog entry fails here.
  let write_codes = catalog_codes(
    effect=Mutating,
    replay=Required,
    public=false,
  )
  assert_eq(write_codes, [
    "input.invalid", "auth.unauthorized", "auth.forbidden", "internal.output_contract",
    "idempotency.key_required", "idempotency.auth_required", "idempotency.store_not_configured",
    "idempotency.store_unavailable", "idempotency.digest_mismatch", "idempotency.in_flight",
    "idempotency.capacity_exhausted", "idempotency.outcome_unknown", "idempotency.release_failed",
    "idempotency.settle_failed",
  ])

  // An unkeyed write still reaches every claim fault once a caller supplies a
  // key, so only `key_required` is absent.
  let optional_codes = catalog_codes(
    effect=Destructive,
    replay=Optional,
    public=true,
  )
  assert_false(optional_codes.contains("idempotency.key_required"))
  assert_true(optional_codes.contains("idempotency.release_failed"))
  assert_false(optional_codes.contains("auth.unauthorized"))
}

///|
test "a dead replay policy is published only for the shape that can still return it" {
  // `App::verify` rejects this shape, so a verified app never returns the code.
  let unverifiable = catalog_codes(
    effect=Mutating,
    replay=Required,
    public=true,
  )
  assert_true(unverifiable.contains("internal.invalid_replay_policy"))
  let sound = catalog_codes(effect=Mutating, replay=Required, public=false)
  assert_false(sound.contains("internal.invalid_replay_policy"))
}

///|
test "the catalog never publishes a code a caller cannot receive" {
  // `abandon_failed` reaches `TraceEvent.cause_code` only.
  for effect in [@spec.Effect::ReadOnly, Mutating, Destructive] {
    for public in [true, false] {
      for replay in [@spec.ReplayPolicy::Optional, Required] {
        let codes = catalog_codes(effect~, replay~, public~)
        assert_false(codes.contains("idempotency.abandon_failed"))
      }
    }
  }
}
