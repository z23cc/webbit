///|
test "M20 transient faults can disable retry metadata while preserving defaults" {
  let default_fault = @spec.Fault::transient(
    code="test.transient",
    message="Unavailable",
  )
  assert_eq(default_fault.http_status(), 503)
  assert_true(default_fault.retryable)
  assert_eq(default_fault.retry_after_ms, Some(500))
  assert_eq(default_fault.hint, Some("Temporary failure; retry with backoff."))

  let fault = @spec.Fault::transient(
    code="test.transient",
    message="Unavailable",
    retryable=false,
    retry_after_ms=1234,
  )
  assert_eq(fault.http_status(), 503)
  assert_false(fault.retryable)
  assert_eq(fault.retry_after_ms, None)
  assert_eq(fault.hint, None)
}
