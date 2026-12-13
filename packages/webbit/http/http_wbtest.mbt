///|
test "SseEvent sanitizes single-line fields, normalizes CR/CRLF data, and clamps negative retry" {
  let ev = SseEvent::new(
    "line1\r\nline2\rline3\nline4",
    event="prog\r\nress",
    id="7\u{0}\ndata: injected",
    retry_ms=-5,
  )
  assert_eq(
    @utf8.decode_lossy(ev.encode()),
    "id: 7data: injected\nevent: progress\ndata: line1\ndata: line2\ndata: line3\ndata: line4\n\n",
  )
  let normal = SseEvent::new("ok", event="ping", id="1", retry_ms=2000)
  assert_eq(
    @utf8.decode_lossy(normal.encode()),
    "id: 1\nevent: ping\nretry: 2000\ndata: ok\n\n",
  )
  assert_eq(@utf8.decode_lossy(sse_heartbeat()), ": keep-alive\n\n")
}

///|
test "segment router prefers static segments and decodes percent-encoded segments strictly" {
  let static_pat = @spec.parse_route_path("/issues/export").unwrap()
  let param_pat = @spec.parse_route_path("/issues/{id}").unwrap()
  let actual = match split_and_decode_request_path("/issues/export") {
    Some(Ok(segs)) => segs
    _ => abort("expected valid request path")
  }
  match
    (
      @spec.match_segments(static_pat, actual),
      @spec.match_segments(param_pat, actual),
    ) {
    (Some((_, s_score)), Some((params, p_score))) => {
      assert_true(s_score > p_score)
      assert_eq(params.get("id"), Some("export"))
    }
    _ => abort("expected both patterns to match")
  }

  match split_and_decode_request_path("/issues/ISS%2D1%2Fsub") {
    Some(Ok(segs)) => assert_eq(segs, ["issues", "ISS-1/sub"])
    _ => abort("expected percent-decoded single segment")
  }
  assert_true(split_and_decode_request_path("/issues/") is None)
  assert_true(split_and_decode_request_path("/issues/%2") is Some(Err(_)))
  assert_true(split_and_decode_request_path("/issues/%FF") is Some(Err(_)))
}

///|
test "merge_http_input coerces query scalars/arrays and rejects path/body conflicts and duplicate JSON keys" {
  let schema_json : Json = @schema.object(b => {
    let id = b.req("id", @schema.string(min_len=1), (
      x : (String, Int32, Array[String]),
    ) => x.0)
    let limit = b.req("limit", @schema.int(min=1), x => x.1)
    let tags = b.req("tags", @schema.array(@schema.string()), x => x.2)
    r => (r.get(id), r.get(limit), r.get(tags))
  }).json_schema()

  let req_ok = HttpRequest::new(Get, "/issues/ISS-1", query=[
    ("limit", "10"),
    ("tags", "mcp"),
    ("tags", "http"),
  ])
  let path_params : Map[String, String] = Map([("id", "ISS-1")])
  match merge_http_input(req_ok, path_params, schema_json) {
    Ok(Object(m)) => {
      assert_eq(m.get("id"), Some(Json::string("ISS-1")))
      assert_eq(m.get("limit"), Some(Json::number(10.0)))
      assert_eq(
        m.get("tags"),
        Some(Json::array([Json::string("mcp"), Json::string("http")])),
      )
    }
    _ => abort("expected merged object")
  }

  let req_conflict = HttpRequest::json(
    Patch,
    "/issues/ISS-1",
    Json::object(Map([("id", Json::string("ISS-2"))])),
  )
  match merge_http_input(req_conflict, path_params, schema_json) {
    Err(f) => {
      assert_eq(f.code, "input.duplicate_conflict")
      assert_eq(f.pointer, Some("/id"))
    }
    Ok(_) => abort("expected conflict 422")
  }

  let req_dup_json = HttpRequest::new(
    Post,
    "/issues",
    headers=[("content-type", "application/json")],
    body=@utf8.encode("{\"id\":\"1\",\"id\":\"2\"}"),
  )
  match merge_http_input(req_dup_json, Map([]), schema_json) {
    Err(f) => assert_eq(f.code, "input.invalid_json")
    Ok(_) => abort("expected duplicate JSON key rejection")
  }

  let req_plain = HttpRequest::new(
    Post,
    "/issues",
    headers=[("content-type", "text/plain")],
    body=@utf8.encode("{\"id\":\"1\"}"),
  )
  match merge_http_input(req_plain, Map([]), schema_json) {
    Err(f) => assert_eq(f.code, "http.unsupported_content_type")
    Ok(_) => abort("expected text/plain rejection on unsafe POST")
  }

  let req_dup_ct = HttpRequest::new(
    Post,
    "/issues",
    headers=[
      ("content-type", "application/json"),
      ("content-type", "text/plain"),
    ],
    body=@utf8.encode("{\"id\":\"1\"}"),
  )
  assert_true(merge_http_input(req_dup_ct, Map([]), schema_json) is Err(_))

  let req_bad_ct = HttpRequest::new(
    Post,
    "/issues",
    headers=[("content-type", "+json")],
    body=@utf8.encode("{\"id\":\"1\"}"),
  )
  assert_true(merge_http_input(req_bad_ct, Map([]), schema_json) is Err(_))

  let nullable_int_schema : Json = @schema.object(b => {
    let n = b.opt("n", @schema.nullable(@schema.int()), (x : Int32??) => x)
    r => r.get(n)
  }).json_schema()
  let req_null_int = HttpRequest::new(Get, "/q", query=[("n", "42")])
  match merge_http_input(req_null_int, Map([]), nullable_int_schema) {
    Ok(Object(m)) => assert_eq(m.get("n"), Some(Json::number(42.0)))
    _ => abort("expected nullable(int) query coercion")
  }
  let req_hex = HttpRequest::new(Get, "/q", query=[("n", "0x10")])
  match merge_http_input(req_hex, Map([]), nullable_int_schema) {
    Err(f) => assert_eq(f.code, "input.invalid")
    Ok(_) => abort("expected non-decimal hex string to fail integer coercion")
  }
}

///|
test "enforce_cookie_csrf allows GET and blocks unsafe methods without trusted Origin and CSRF token" {
  let get_req = HttpRequest::new(Get, "/issues")
  assert_true(enforce_cookie_csrf(get_req, ["https://app.example.com"]) is None)

  let bad_origin = HttpRequest::new(Post, "/issues", headers=[
    ("origin", "https://evil.example.com"),
    ("x-csrf-token", "tok"),
  ])
  match enforce_cookie_csrf(bad_origin, ["https://app.example.com"]) {
    Some(f) => assert_eq(f.code, "auth.csrf_failed")
    None => abort("expected CSRF rejection for untrusted origin")
  }

  let good = HttpRequest::new(Post, "/issues", headers=[
    ("origin", "https://app.example.com"),
    ("x-csrf-token", "csrf-123"),
  ])
  assert_true(enforce_cookie_csrf(good, ["https://app.example.com"]) is None)
}

///|
test "query conversion errors cannot displace the conflict pointer" {
  let schema : @schema.Schema[(Array[String], Int32)] = @schema.object(b => {
    let tags = b.req("tags", @schema.array(@schema.string()), a => a.0)
    let limit = b.req("limit", @schema.int(), a => a.1)
    r => (r.get(tags), r.get(limit))
  })
  for
    query in [
      [("tags", "open"), ("limit", "abc")],
      [("limit", "abc"), ("tags", "open")],
    ] {
    let req = HttpRequest::json(Post, "/items", { "tags": ["closed"] }, query~)
    guard merge_http_input(req, Map([]), schema.json_schema()) is Err(f) else {
      fail("expected a conflict")
    }
    assert_eq((f.code, f.pointer), ("input.duplicate_conflict", Some("/tags")))
    assert_eq(f.field_errors.map(e => (e.code, e.pointer)), [
      ("input.duplicate_conflict", "/tags"),
      ("type.expected_integer", "/limit"),
    ])
  }
}
