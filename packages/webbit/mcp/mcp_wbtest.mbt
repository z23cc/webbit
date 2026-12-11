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
test "parse_rpc_id preserves exact 64-bit integers beyond 2^53 and rejects fractions" {
  let id_2p53 = @json.parse("9007199254740992")
  let id_2p53p1 = @json.parse("9007199254740993")
  let id_sci = @json.parse("1e2")
  let id_frac = @json.parse("1.5")
  let id_null = @json.parse("null")

  assert_eq(parse_rpc_id(id_2p53), Some(Int(9007199254740992L)))
  assert_eq(parse_rpc_id(id_2p53p1), Some(Int(9007199254740993L)))
  assert_eq(parse_rpc_id(id_sci), Some(Int(100L)))
  assert_eq(parse_rpc_id(id_frac), None)
  assert_eq(parse_rpc_id(id_null), None)
  assert_eq(Int(9007199254740993L).to_json().stringify(), "9007199254740993")
}

///|
test "jsonrpc_err omits id when id is None" {
  let err_wire = jsonrpc_err(None, -32700, "Parse error").stringify()
  assert_true(!err_wire.contains("\"id\""))
}

///|
test "StdioFrameBuffer handles CRLF without counting CR, strips BOM, and never drops valid frames after oversized" {
  let fb = StdioFrameBuffer::new(max_frame_bytes=8)
  assert_eq(fb.push(b"12345678\r\n"), [Ok("12345678")])
  assert_eq(fb.push(b"\xEF\xBB\xBF{\"a\"}\n"), [Ok("{\"a\"}")])
  assert_eq(fb.push(b"01234567890123456789\n{\"b\":2}\n"), [
    Err(FrameTooLarge(max_bytes=8)),
    Ok("{\"b\":2}"),
  ])
  assert_eq(fb.push(b"{\"e\":1}"), [])
  assert_eq(fb.finish(), Ok(Some("{\"e\":1}")))
  assert_eq(fb.finish(), Ok(None))
}

///|
test "peek_stdio_line classifies cancel notifications, protects initialize, and ignores id-bearing notifications" {
  assert_eq(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":9007199254740992}}",
    ),
    CancelNotification(Int(9007199254740992L)),
  )
  assert_true(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"method\":\"tools/call\",\"params\":{}}",
    )
    is CancellableRequest(Str("req-1"), _),
  )
  assert_true(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    )
    is Other(Some(_)),
  )
  assert_true(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1}}",
    )
    is Other(Some(_)),
  )
  assert_true(
    peek_stdio_line(
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":7,\"_meta\":false}}",
    )
    is Other(Some(_)),
  )
}

///|
test "InFlightRegistry enforces duplicate-ID rejection, holds capacity until complete after cancel, and checks ticket generation" {
  let reg = InFlightRegistry::new(max_in_flight=2)
  let mut c1_count = 0
  let mut c2_count = 0
  let t1 = match reg.try_admit(Str("a")) {
    Admitted(t) => t
    _ => abort("expected admission 1")
  }
  reg.attach_cancel(t1, () => c1_count += 1)
  assert_eq(reg.try_admit(Str("a")), DuplicateId)
  let t2 = match reg.try_admit(Str("b"), cancel_fn=() => c2_count += 1) {
    Admitted(t) => t
    _ => abort("expected admission 2")
  }
  assert_eq(reg.try_admit(Str("c")), AtCapacity(limit=2))
  assert_eq(reg.len(), 2)

  assert_true(reg.cancel(Str("a")))
  assert_eq(c1_count, 1)
  assert_true(!reg.cancel(Str("a")))
  assert_eq(c1_count, 1)
  assert_eq(reg.len(), 2)
  assert_eq(reg.try_admit(Str("c")), AtCapacity(limit=2))

  reg.complete(t1)
  assert_eq(reg.len(), 1)

  let mut c1_reused = false
  let t1_new = match reg.try_admit(Str("a")) {
    Admitted(t) => t
    _ => abort("expected re-admission of 'a' after complete")
  }
  reg.complete(t1)
  assert_eq(reg.len(), 2)
  assert_true(reg.cancel(Str("a")))
  reg.attach_cancel(t1_new, () => c1_reused = true)
  assert_true(c1_reused)
  reg.complete(t1_new)
  reg.complete(t2)
  assert_eq(c2_count, 0)
  assert_eq(reg.len(), 0)
}

///|
test "McpServer::verify flags invalid threshold, origins, unimplemented versions, and keeps supported_versions immutable" {
  let app : @core.App[Unit] = @core.App::new()
  let cfg_empty = McpConfig::new(supported_versions=[])
  assert_eq(cfg_empty.supported_versions(), default_supported_versions())

  let caller_vers = ["2025-03-26"]
  let cfg_march = McpConfig::new(supported_versions=caller_vers)
  caller_vers.push("2025-03-26")
  assert_eq(cfg_march.supported_versions(), default_supported_versions())
  let returned = cfg_march.supported_versions()
  returned.push("2025-03-26")
  assert_eq(cfg_march.supported_versions(), default_supported_versions())

  let bad_srv = McpServer::new(
    app,
    config=McpConfig::new(
      exposure=Progressive(threshold=-1),
      allowed_origins=["example.com"],
      supported_versions=["2025-03-26"],
      max_stdio_frame_bytes=0,
      max_stdio_in_flight=0,
    ),
  )
  let codes = bad_srv.verify().map(i => i.code)
  assert_true(codes.contains("verify.invalid_mcp_threshold"))
  assert_true(codes.contains("verify.invalid_mcp_origin"))
  assert_true(codes.contains("verify.invalid_mcp_stdio_limit"))
  assert_true(codes.contains("verify.unsupported_mcp_version"))
}
