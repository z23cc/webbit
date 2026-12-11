///|
test "SseEvent encodes multi-line data frames and heartbeat cleanly" {
  let ev = SseEvent::new(
    "line1\nline2",
    event="progress",
    id="7",
    retry_ms=2000,
  )
  assert_eq(
    @utf8.decode_lossy(ev.encode()),
    "id: 7\nevent: progress\nretry: 2000\ndata: line1\ndata: line2\n\n",
  )
  assert_eq(@utf8.decode_lossy(sse_heartbeat()), ": keep-alive\n\n")
}

///|
test "segment router prefers static segments over parameter segments" {
  let static_pat = compile_path_segments("/issues/export")
  let param_pat = compile_path_segments("/issues/{id}")
  let actual = split_request_path("/issues/export")
  match
    (match_segments(static_pat, actual), match_segments(param_pat, actual)) {
    (Some((_, s_score)), Some((params, p_score))) => {
      assert_true(s_score > p_score)
      assert_eq(params.get("id"), Some("export"))
    }
    _ => abort("expected both patterns to match")
  }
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
