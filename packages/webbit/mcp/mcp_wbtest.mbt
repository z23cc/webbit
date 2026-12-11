///|
test "is_loopback_origin strictly accepts loopback origins and rejects lookalikes" {
  assert_true(is_loopback_origin("http://localhost"))
  assert_true(is_loopback_origin("http://localhost:3000"))
  assert_true(is_loopback_origin("https://127.0.0.1:8443"))
  assert_true(is_loopback_origin("http://[::1]:5173"))
  assert_true(!is_loopback_origin("http://localhost.evil.com"))
  assert_true(!is_loopback_origin("http://localhost:abc"))
  assert_true(!is_loopback_origin("http://127.0.0.1@evil.com"))
  assert_true(!is_loopback_origin("https://evil.example.com"))
  assert_true(!is_loopback_origin("null"))
}

///|
test "StdioFrameBuffer splits chunked frames, handles CRLF, reports oversized lines without dropping subsequent frames" {
  let fb = StdioFrameBuffer::new(max_frame_bytes=16)
  assert_eq(fb.push(b"{\"a\":1}\r\n\n{\"b\":"), [Ok("{\"a\":1}")])
  assert_eq(fb.push(b"2}\n"), [Ok("{\"b\":2}")])

  assert_eq(fb.push(b"01234567890123456789\n{\"ok\":true}\n"), [
    Err(FrameTooLarge(max_bytes=16)),
    Ok("{\"ok\":true}"),
  ])

  assert_eq(fb.push(b"{\"eof\":1}"), [])
  assert_eq(fb.finish(), Ok(Some("{\"eof\":1}")))
  assert_eq(fb.finish(), Ok(None))
}

///|
test "peek_stdio_line classifies cancel notifications, protects initialize, and InFlightRegistry cancels safely" {
  assert_eq(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":42}}",
    ),
    CancelNotification(Int(42L)),
  )
  assert_eq(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"method\":\"tools/call\",\"params\":{}}",
    ),
    CancellableRequest(Str("req-1")),
  )
  assert_eq(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    ),
    Other,
  )

  let reg = InFlightRegistry::new()
  let mut cancelled = false
  reg.register(Str("req-1"), () => cancelled = true)
  assert_eq(reg.len(), 1)
  assert_true(!reg.cancel(Str("unknown")))
  assert_true(reg.cancel(Str("req-1")))
  assert_true(cancelled)
  assert_eq(reg.len(), 0)
  assert_true(!reg.cancel(Str("req-1")))
}
