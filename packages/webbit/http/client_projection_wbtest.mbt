///|
priv struct ProjectionInput {
  id : String
  tags : Array[String]
  note : String
}

///|
fn projection_spec(
  http? : @spec.HttpBind,
) -> @spec.OpSpec[ProjectionInput, Unit, Unit] {
  @spec.OpSpec::new(
    name="items",
    summary="Work with items",
    effect=ReadOnly,
    input=@schema.record(
      id => tags => note => ProjectionInput::{ id, tags, note, },
      b => {
        b
        .req("id", @schema.string(), v => v.id)
        .req("tags", @schema.array(@schema.string()), v => v.tags)
        .req("note", @schema.string(), v => v.note)
      },
    ),
    output=@schema.empty_object(),
    http?,
  )
}

///|
test "typed HTTP projection partitions path, query and JSON by verb" {
  let raw = "a/?#&=% 雪"
  let encoded = "a%2F%3F%23%26%3D%25%20%E9%9B%AA"
  let input : ProjectionInput = { id: raw, tags: [raw, "second"], note: "", }
  let path = "/api/items/\{encoded}"
  for verb in [@spec.HttpMethod::Post, Put, Patch] {
    let spec = projection_spec(http=@spec.HttpBind::new(verb, "/items/{id}"))
    assert_eq(
      build_op_http_request(spec, input, base_path="/api"),
      Ok(
        (
          verb,
          path,
          Some({ "tags": [Json::string(raw), "second"], "note": "" }),
        ),
      ),
    )
  }
  for verb in [@spec.HttpMethod::Get, Head, Delete] {
    let spec = projection_spec(http=@spec.HttpBind::new(verb, "/items/{id}"))
    assert_eq(
      build_op_http_request(spec, input, base_path="/api"),
      Ok((verb, "\{path}?tags=\{encoded}&tags=second&note=", None)),
    )
  }
}

///|
test "typed HTTP projection rejects empty, dot, missing and non-scalar path parameters" {
  let http = @spec.HttpBind::new(Get, "/items/{id}")
  let spec = projection_spec(http~)
  let input : ProjectionInput = { id: "item", tags: ["tag"], note: "", }
  for id in ["", ".", ".."] {
    let response = build_op_http_request(spec, { ..input, id, })
    assert_projection_field_error(response, "/id", "browser.invalid_path_param")
  }
  let missing : @spec.OpSpec[Unit, Unit, Unit] = @spec.OpSpec::new(
    name="missing_id",
    summary="Missing route parameter",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http~,
  )
  assert_projection_field_error(
    build_op_http_request(missing, ()),
    "/id",
    "field.required",
  )
  let non_scalar : @spec.OpSpec[Array[String], Unit, Unit] = @spec.OpSpec::new(
    name="array_id",
    summary="Array route parameter",
    effect=ReadOnly,
    input=@schema.object(b => {
      let id = b.req("id", @schema.array(@schema.string()), v => v)
      r => r.get(id)
    }),
    output=@schema.empty_object(),
    http~,
  )
  assert_projection_field_error(
    build_op_http_request(non_scalar, ["item"]),
    "/id",
    "browser.non_scalar_path_param",
  )
  for base_path in ["//host", "/api/../v1", "/api/%2e", "/api?x=1", "/api/"] {
    let result = build_op_http_request(spec, input, base_path~)
    assert_true(
      result is Err({ code: "browser.unsafe_base_path", .. }),
      msg=base_path,
    )
  }
  assert_true(
    build_op_http_request(projection_spec(), input)
    is Err({ code: "browser.missing_http_bind", .. }),
  )
}

///|
fn assert_projection_field_error(
  result : Result[(@spec.HttpMethod, String, Json?), @spec.Fault],
  pointer : String,
  code : String,
) -> Unit raise {
  guard result is Err({ field_errors: [field], .. }) else {
    fail("expected a single projection field error")
  }
  assert_eq((field.pointer, field.code), (pointer, code))
}

///|
test "strict query projection rejects loss and retains field diagnostics" {
  let bind = @spec.HttpBind::new(Get, "/items")
  let policy = StrictRejectNullAndEmptyArray
  for
    (value, code, pointer, message) in (
      [
        (
          Json::null(),
          "browser.unrepresentable_query_param",
          "/tags",
          "query field 'tags' cannot be represented losslessly by omission",
        ),
        (
          [],
          "browser.unrepresentable_empty_array",
          "/tags",
          "query field 'tags' cannot be represented losslessly by omission",
        ),
        (
          ["first", "second", {}],
          "browser.unrepresentable_query_param",
          "/tags/2",
          "query field 'tags' requires finite scalar values",
        ),
      ] : Array[(Json, String, String, String)]) {
    let result = project_http_request(bind, Map([("tags", value)]), policy)
    guard result is Err(fault) else { fail("lossy query input should fail") }
    assert_eq((fault.code, fault.message), (code, message))
    assert_eq(fault.field_errors, [{ pointer, code, message, }])
  }
  assert_eq(
    project_http_request(
      bind,
      Map([("tags", ["first", "", "third"]), ("note", "")]),
      policy,
    ),
    Ok((Get, "/items?tags=first&tags=&tags=third&note=", None)),
  )
}

///|
test "schema query policy permits omissions that decode to frozen defaults" {
  let tags_schema : @schema.Schema[Array[String]] = @schema.object(b => {
    let tags = b.req_default("tags", @schema.array(@schema.string()), [], v => v)
    r => r.get(tags)
  })
  let note_schema : @schema.Schema[String?] = @schema.object(b => {
    let note = b.req_default("note", @schema.nullable(@schema.string()), None, v =>
      v)
    r => r.get(note)
  })
  let bind = @spec.HttpBind::new(Get, "/items")
  for
    (input, policy, code) in [
      (
        tags_schema.encode([]),
        SchemaPairs((f, x) => tags_schema.query_pairs(f, x)),
        "browser.unrepresentable_empty_array",
      ),
      (
        note_schema.encode(None),
        SchemaPairs((f, x) => note_schema.query_pairs(f, x)),
        "browser.unrepresentable_query_param",
      ),
    ] {
    guard input is Object(fields) else { fail("expected encoded fields") }
    assert_eq(
      project_http_request(bind, fields, policy),
      Ok((Get, "/items", None)),
    )
    let strict = project_http_request(
      bind,
      fields,
      StrictRejectNullAndEmptyArray,
    )
    guard strict is Err(fault) else {
      fail("strict policy should reject omission")
    }
    assert_eq(fault.code, code)
  }
  assert_eq(tags_schema.decode({}), Ok([]))
  assert_eq(note_schema.decode({}), Ok(None))
}

///|
test "projected query round trips through the HTTP input merger" {
  let bind = @spec.HttpBind::new(Get, "/items/{id}")
  let spec = projection_spec(http=bind)
  let input : ProjectionInput = {
    id: "part/雪",
    tags: ["a&b", "", "a=b"],
    note: "",
  }
  guard spec.input.encode(input) is Object(fields) else {
    fail("expected input fields")
  }
  let policy = SchemaPairs((f, x) => spec.input.query_pairs(f, x))
  guard project_http_request(bind, fields, policy) is Ok((Get, url, None)) else {
    fail("expected projected GET")
  }
  guard url.split("?").map(s => s.to_owned()).collect() is [path, query] else {
    fail("expected a path and a query")
  }
  guard decode_form_pairs(@utf8.encode(query)) is Ok(pairs) else {
    fail("projected query should decode")
  }
  assert_eq(pairs, [
    ("tags", "a&b"),
    ("tags", ""),
    ("tags", "a=b"),
    ("note", ""),
  ])
  let schema_json = spec.input.json_schema()
  let (query_fields, errors) = @schema.coerce_query_pairs(pairs, schema_json)
  assert_eq(errors, [])
  assert_eq(Json::object(query_fields), {
    "tags": ["a&b", "", "a=b"],
    "note": "",
  })
  guard split_and_decode_request_path(path) is Some(Ok(["items", id])) else {
    fail("projected path should contain exactly one id segment")
  }
  let req = HttpRequest::new(Get, path, query=pairs)
  assert_eq(
    merge_http_input(req, Map([("id", id)]), schema_json),
    Ok(Json::object(fields)),
  )
  for id in [".", ".."] {
    fields["id"] = Json::string(id)
    assert_projection_field_error(
      project_http_request(bind, fields, policy),
      "/id",
      "browser.invalid_path_param",
    )
  }
}

///|
test "HTTP fault parser decodes valid problem JSON and infers older write outcomes" {
  let problem : Json = {
    "code": "payments.capture_timeout",
    "status": 409,
    "message": "Capture timed out",
    "write_outcome": "unknown",
  }
  guard @spec.Fault::from_json(problem) is Some(expected) else {
    fail("valid problem JSON should decode")
  }
  assert_eq(parse_fault_json(502, Some(problem)), expected)
  assert_eq(expected.write_outcome, Unknown)
  let legacy = parse_fault_json(
    500,
    Some({ "code": "idempotency.settle_failed" }),
  )
  assert_eq(
    (legacy.code, legacy.http_status(), legacy.write_outcome),
    ("idempotency.settle_failed", 500, Unknown),
  )
}

///|
test "HTTP fault parser falls back for absent bodies and invalid problem JSON" {
  for
    (status, category, code, canonical, retryable) in [
      (404, @spec.FaultCategory::NotFound, "http.not_found", 404, false),
      (409, Conflict, "http.conflict", 409, false),
      (429, RateLimited, "http.rate_limited", 429, true),
      (502, Transient, "http.transient", 503, true),
      (500, Internal, "internal.error", 500, false),
    ] {
    for
      raw in (
        [None, Some("proxy failure"), Some({ "status": 500 })] : Array[Json?]) {
      let fault = parse_fault_json(status, raw)
      assert_eq(
        (fault.category, fault.code, fault.http_status(), fault.retryable),
        (category, code, canonical, retryable),
        msg=status.to_string(),
      )
      assert_eq(fault.write_outcome, Known)
      assert_true(fault.message.contains("HTTP \{status}"))
    }
  }
}
