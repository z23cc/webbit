///|
test "VirtualClock advances monotonically" {
  let clock = VirtualClock::new(start_ms=5_000L)
  assert_eq(clock.now(), 5_000L)
  clock.advance(250L)
  assert_eq(clock.now(), 5_250L)
  let f = clock.as_fn()
  assert_eq(f(), 5_250L)
}

///|
test "percent_encode_segment preserves unreserved chars and encodes slashes, percent, and spaces" {
  assert_eq(percent_encode_segment("ISS-42_ok.1~"), "ISS-42_ok.1~")
  assert_eq(percent_encode_segment("a/b%c d#e"), "a%2Fb%25c%20d%23e")
}

///|
#derive(Debug, Eq)
struct QueryItem {
  id : String
  tags : Array[String]
  limit : Int32
}

///|
#derive(Debug, Eq)
struct DefaultTagsQuery {
  tags : Array[String]
}

///|
#derive(Debug, Eq)
struct ValueObj {
  value : String
}

///|
test "build_http_request validates path segments, query losslessness, and singleton Idempotency-Key" {
  let get_spec : @spec.OpSpec[QueryItem, Unit, @core.PolicyError] = @spec.OpSpec::new(
    name="items_get",
    toolset="items",
    summary="Get item with filters",
    effect=ReadOnly,
    idempotent=true,
    input=@schema.object(b => {
      let id = b.req("id", @schema.string(min_len=1), s => s.id)
      let tags = b.req("tags", @schema.array(@schema.string()), s => s.tags)
      let limit = b.req("limit", @schema.int(min=1), s => s.limit)
      r => { id: r.get(id), tags: r.get(tags), limit: r.get(limit), }
    }),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/items/{id}"),
  )
  let req = match
    build_http_request(get_spec, { id: "a/b", tags: ["x", "y"], limit: 5, }) {
    Ok(r) => r
    Err(e) => abort(e)
  }
  assert_eq(req.path, "/items/a%2Fb")
  assert_true(req.query.contains(("tags", "x")))
  assert_true(req.query.contains(("tags", "y")))
  assert_true(req.query.contains(("limit", "5")))

  assert_true(
    build_http_request(get_spec, { id: "", tags: ["x"], limit: 5, }) is Err(_),
  )
  assert_true(
    build_http_request(get_spec, { id: "..", tags: ["x"], limit: 5, }) is Err(_),
  )
  assert_true(
    build_http_request(get_spec, { id: "ok", tags: [], limit: 5, }) is Err(_),
  )

  let def_spec : @spec.OpSpec[DefaultTagsQuery, Unit, @core.PolicyError] = @spec.OpSpec::new(
    name="def_tags",
    toolset="items",
    summary="Defaulted tags query",
    effect=ReadOnly,
    idempotent=true,
    input=@schema.object(b => {
      let tags = b.req_default(
        "tags",
        @schema.array(@schema.string()),
        ["default"],
        s => s.tags,
      )
      r => { tags: r.get(tags), }
    }),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/def-tags"),
  )
  assert_true(build_http_request(def_spec, { tags: [], }) is Err(_))

  let post_spec : @spec.OpSpec[QueryItem, Unit, @core.PolicyError] = @spec.OpSpec::new(
    name="items_post",
    toolset="items",
    summary="Update item",
    effect=Mutating,
    input=get_spec.input,
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Post, "/items/{id}"),
  )
  let post_req = match
    build_http_request(
      post_spec,
      { id: "ISS-1", tags: ["z"], limit: 9, },
      headers=[("Idempotency-Key", "rk-1")],
      replay_key="rk-1",
    ) {
    Ok(r) => r
    Err(e) => abort(e)
  }
  assert_eq(post_req.headers_all("idempotency-key"), ["rk-1"])
  assert_true(
    build_http_request(
      post_spec,
      { id: "ISS-1", tags: ["z"], limit: 9, },
      headers=[("Idempotency-Key", "rk-1")],
      replay_key="rk-other",
    )
    is Err(_),
  )
}

///|
test "decode_mcp_rpc_response enforces JSON-RPC correlation and handles non-object and nullable(object) outputs" {
  let str_schema = @schema.string()
  let bad_envelope = "{\"result\":{\"structuredContent\":{\"value\":\"hi\"}}}"
  assert_true(
    decode_mcp_rpc_response(bad_envelope, Str("id-1"), str_schema)
    is DecodeError(_),
  )
  let wrong_id = "{\"jsonrpc\":\"2.0\",\"id\":\"other\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\\\"hi\\\"\"}],\"structuredContent\":{\"value\":\"hi\"},\"isError\":false}}"
  assert_true(
    decode_mcp_rpc_response(wrong_id, Str("id-1"), str_schema) is DecodeError(_),
  )
  let good_str = "{\"jsonrpc\":\"2.0\",\"id\":\"id-1\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\\\"hi\\\"\"}],\"structuredContent\":{\"value\":\"hi\"},\"isError\":false}}"
  assert_eq(
    decode_mcp_rpc_response(good_str, Str("id-1"), str_schema),
    ToolOk("hi"),
  )

  let val_obj_schema : @schema.Schema[ValueObj] = @schema.object(b => {
    let v = b.req("value", @schema.string(), s => s.value)
    r => { value: r.get(v), }
  })
  let nullable_obj = @schema.nullable(val_obj_schema)
  let wire_none = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"null\"}],\"structuredContent\":{\"value\":null},\"isError\":false}}"
  assert_eq(
    decode_mcp_rpc_response(wire_none, Int(1L), nullable_obj),
    ToolOk(None),
  )
  let wire_some = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"value\\\":\\\"ok\\\"}\"}],\"structuredContent\":{\"value\":{\"value\":\"ok\"}},\"isError\":false}}"
  assert_eq(
    decode_mcp_rpc_response(wire_some, Int(1L), nullable_obj),
    ToolOk(Some({ value: "ok", })),
  )
  let unwrapped_some = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"value\\\":\\\"ok\\\"}\"}],\"structuredContent\":{\"value\":\"ok\"},\"isError\":false}}"
  assert_true(
    decode_mcp_rpc_response(unwrapped_some, Int(1L), nullable_obj)
    is DecodeError(_),
  )
}

///|
test "FaultView::from_json round-trips RFC 9457 Fault::to_json and fails closed on malformed fields" {
  let fault = @spec.Fault::conflict(
    code="title_taken",
    message="title already exists",
    pointer="/title",
    retryable=false,
    hint="Choose a unique title.",
    suggested_ops=["issues_list"],
  )
  let fv = FaultView::from_json(fault.to_json()).unwrap()
  assert_eq(fv, FaultView::from_fault(fault))

  let missing_retryable = Json::object(
    Map([("code", Json::string("x")), ("status", Json::number(400.0))]),
  )
  assert_eq(FaultView::from_json(missing_retryable), None)

  let bad_suggested = Json::object(
    Map([
      ("code", Json::string("x")),
      ("status", Json::number(400.0)),
      ("retryable", Json::boolean(false)),
      ("suggested_ops", Json::array([Json::number(1.0)])),
    ]),
  )
  assert_eq(FaultView::from_json(bad_suggested), None)

  let bad_field_errs = Json::object(
    Map([
      ("code", Json::string("x")),
      ("status", Json::number(422.0)),
      ("retryable", Json::boolean(false)),
      (
        "field_errors",
        Json::array([Json::object(Map([("pointer", Json::string("/a"))]))]),
      ),
    ]),
  )
  assert_eq(FaultView::from_json(bad_field_errs), None)

  let bad_status = Json::object(
    Map([
      ("code", Json::string("x")),
      ("status", Json::number(400.5)),
      ("retryable", Json::boolean(false)),
    ]),
  )
  assert_eq(FaultView::from_json(bad_status), None)
}

///|
test "decode_mcp_rpc_response rejects non-bool isError and mismatched _meta.webbit_fault vs text" {
  let str_schema = @schema.string()
  let string_is_error = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"\\\"hi\\\"\"}],\"structuredContent\":{\"value\":\"hi\"},\"isError\":\"true\"}}"
  assert_true(
    decode_mcp_rpc_response(string_is_error, Int(1L), str_schema)
    is DecodeError(_),
  )

  let missing_meta = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"code\\\":\\\"x\\\",\\\"status\\\":400,\\\"retryable\\\":false}\"}],\"isError\":true}}"
  assert_true(
    decode_mcp_rpc_response(missing_meta, Int(1L), str_schema) is DecodeError(_),
  )

  let mismatched_fault = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"code\\\":\\\"a\\\",\\\"status\\\":400,\\\"retryable\\\":false}\"}],\"isError\":true,\"_meta\":{\"webbit_fault\":{\"code\":\"b\",\"status\":400,\"retryable\":false}}}}"
  assert_true(
    decode_mcp_rpc_response(mismatched_fault, Int(1L), str_schema)
    is DecodeError(_),
  )

  let both_result_and_error = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]},\"error\":{\"code\":-32600,\"message\":\"bad\"}}"
  assert_true(
    extract_tools_list_names(both_result_and_error, Int(1L)) is Err(_),
  )
  let wrong_list_id = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[]}}"
  assert_true(extract_tools_list_names(wrong_list_id, Int(1L)) is Err(_))
}

///|
#derive(Debug, Eq)
struct DefaultEmptyTagsQuery {
  tags : Array[String]
  limit : Int32
}

///|
test "build_http_request allows invalid GET input when omitted empty array preserves validation errors" {
  let spec : @spec.OpSpec[DefaultEmptyTagsQuery, Unit, @core.PolicyError] = @spec.OpSpec::new(
    name="list_filtered",
    toolset="items",
    summary="List items",
    effect=ReadOnly,
    idempotent=true,
    input=@schema.object(b => {
      let tags = b.req_default("tags", @schema.array(@schema.string()), [], s => {
        s.tags
      })
      let limit = b.req_default("limit", @schema.int(min=1, max=50), 20, s => {
        s.limit
      })
      r => { tags: r.get(tags), limit: r.get(limit), }
    }),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/filtered"),
  )
  let req = match build_http_request(spec, { tags: [], limit: 0, }) {
    Ok(r) => r
    Err(e) => abort(e)
  }
  assert_eq(req.query, [("limit", "0")])
}
