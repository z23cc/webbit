///|
fn write_outcome_payload(code : String, marker? : Json) -> Json {
  let fields : Map[String, Json] = Map([
    ("code", Json::string(code)),
    ("status", Json::number(409.0)),
    ("retryable", Json::boolean(false)),
  ])
  if marker is Some(value) {
    fields["write_outcome"] = value
  }
  Json::object(fields)
}

///|
test "FaultView copies the write outcome from a Fault" {
  assert_eq(
    FaultView::from_fault(@spec.Fault::validation([])).write_outcome,
    Known,
  )
  let fault = @spec.Fault::outcome_unknown(code="custom.unresolved")
  assert_eq(FaultView::from_fault(fault).write_outcome, Unknown)
}

///|
test "FaultView honors explicit write outcomes and rejects malformed markers" {
  let known = write_outcome_payload(
    "idempotency.outcome_unknown",
    marker=Json::string("known"),
  )
  let unknown = write_outcome_payload(
    "custom.unresolved",
    marker=Json::string("unknown"),
  )
  assert_eq(FaultView::from_json(known).unwrap().write_outcome, Known)
  assert_eq(FaultView::from_json(unknown).unwrap().write_outcome, Unknown)
  for marker in [Json::string("pending"), Json::boolean(false), Json::null()] {
    assert_eq(
      FaultView::from_json(
        write_outcome_payload("idempotency.outcome_unknown", marker~),
      ),
      None,
    )
  }
}

///|
test "FaultView infers a missing write outcome from the fault code" {
  for
    code in [
      "idempotency.outcome_unknown", "idempotency.settle_failed", "http.handler_timeout",
    ] {
    assert_eq(
      FaultView::from_json(write_outcome_payload(code)).unwrap().write_outcome,
      Unknown,
    )
  }
  assert_eq(
    FaultView::from_json(write_outcome_payload("revision_conflict")).unwrap().write_outcome,
    Known,
  )
}
