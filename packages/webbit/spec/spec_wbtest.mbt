///|
test "Fault writes the outcome marker alongside the existing problem details" {
  for (outcome, marker) in [(Known, "known"), (Unknown, "unknown")] {
    let fault = Fault::make(
      code="inventory.reservation",
      category=Conflict,
      message="Reservation conflict",
      pointer="/item",
      retryable=false,
      retry_after_ms=250,
      field_errors=[
        {
          pointer: "/item",
          code: "item.unavailable",
          message: "Item unavailable",
        },
      ],
      hint="Check stock.",
      suggested_ops=["read_stock", "read_reservation"],
      write_outcome=outcome,
    )
    let raw = fault.to_json()
    assert_eq(raw, {
      "type": "urn:webbit:fault:inventory.reservation",
      "title": "inventory.reservation",
      "status": 409,
      "detail": "Reservation conflict",
      "code": "inventory.reservation",
      "message": "Reservation conflict",
      "retryable": false,
      "pointer": "/item",
      "retry_after_ms": 250,
      "hint": "Check stock.",
      "suggested_ops": ["read_stock", "read_reservation"],
      "field_errors": [
        {
          "pointer": "/item",
          "code": "item.unavailable",
          "message": "Item unavailable",
        },
      ],
      "write_outcome": Json::string(marker),
    })
    assert_eq(Fault::from_json(@json.parse(raw.stringify())), Some(fault))
  }
}

///|
test "Fault infers the outcome for missing or invalid legacy markers" {
  for
    (code, status, expected) in [
      ("idempotency.outcome_unknown", 409, Unknown),
      ("idempotency.settle_failed", 500, Unknown),
      ("http.handler_timeout", 504, Unknown),
      ("revision_conflict", 409, Known),
      ("http.request_timeout", 408, Known),
    ] {
    for marker in ([None, Some(1), Some("maybe")] : Array[Json?]) {
      let fields = Map([
        ("code", Json::string(code)),
        ("status", Json::number(status.to_double())),
      ])
      if marker is Some(value) {
        fields["write_outcome"] = value
      }
      guard Fault::from_json(Json::object(fields)) is Some(fault) else {
        fail("legacy fault should decode")
      }
      assert_eq(
        fault.write_outcome,
        expected,
        msg=Json::object(fields).stringify(),
      )
    }
  }
  guard Fault::from_json({
      "code": "idempotency.settle_failed",
      "status": 500,
      "write_outcome": "known",
    })
    is Some(explicit) else {
    fail("explicit marker should decode")
  }
  assert_eq(explicit.write_outcome, Known)
}

///|
test "Fault distinguishes a custom uncertain write from an ordinary conflict" {
  let code = "payments.capture_timeout"
  let message = "Capture timed out"
  let hint = "Check the payment status."
  let uncertain = Fault::outcome_unknown(
    code~,
    category=Conflict,
    message~,
    hint~,
  )
  let conflict = Fault::conflict(code~, message~, hint~)
  for
    (fault, marker, expected) in [
      (uncertain, "unknown", Unknown),
      (conflict, "known", Known),
    ] {
    let raw = fault.to_json()
    guard raw is Object(fields) && Fault::from_json(raw) is Some(parsed) else {
      fail("capture fault should survive serialization")
    }
    assert_eq(fields.get("write_outcome"), Some(Json::string(marker)))
    assert_eq(
      (parsed.code, parsed.category, parsed.write_outcome),
      (code, Conflict, expected),
    )
  }
}

///|
test "an unresolved write is never inferred to be retryable" {
  // A trimmed legacy problem carries neither marker, so both are inferred and
  // must agree: `Unknown` outranks the category's usual retry advice.
  for
    (code, status, outcome, retryable) in [
      ("http.handler_timeout", 504, Unknown, false),
      ("idempotency.outcome_unknown", 409, Unknown, false),
      ("http.transient", 503, Known, true),
      ("http.rate_limited", 429, Known, true),
      ("revision_conflict", 409, Known, false),
    ] {
    guard Fault::from_json(
        Json::object(
          Map([
            ("code", Json::string(code)),
            ("status", Json::number(status.to_double())),
          ]),
        ),
      )
      is Some(fault) else {
      fail("legacy fault \{code} should decode")
    }
    assert_eq(
      (fault.write_outcome, fault.retryable),
      (outcome, retryable),
      msg=code,
    )
  }

  // An explicit `retryable` still wins: only the inference is constrained.
  guard Fault::from_json({
      "code": "http.handler_timeout",
      "status": 504,
      "retryable": true,
    })
    is Some(explicit) else {
    fail("explicit retryable should decode")
  }
  assert_eq((explicit.write_outcome, explicit.retryable), (Unknown, true))
}
