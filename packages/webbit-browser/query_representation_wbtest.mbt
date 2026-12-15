///|
test "F5 Browser refuses to register a lossy array query even with a nonempty sample" {
  let input : @schema.Schema[Array[String]] = @schema.object(b => {
    let tags = b.req_default(
      "tags",
      @schema.array(@schema.string()),
      ["open"],
      x => x,
      desc="Tags",
    )
    r => r.get(tags)
  })
  let spec : @spec.OpSpec[Array[String], Unit, Unit] = @spec.OpSpec::new(
    name="filter_items",
    summary="Filter items",
    effect=ReadOnly,
    input~,
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/items"),
    webmcp=@spec.WebMcpBind::default(),
    input_samples=[["open"]],
    output_samples=[()],
  )
  let host = FakeModelContextHost::new()
  let fetcher = FakeFetchHost::new(Ok((200, Some({}))))
  let registry = WebMcpRegistry::new(host)
  match registry.register_server_tool(spec, fetcher, csrf_token=() => None) {
    Err(message) => {
      assert_true(message.contains("verify.query_empty_array_unrepresentable"))
      assert_true(message.contains("tags"))
    }
    Ok(_) => fail("lossy array declaration unexpectedly registered")
  }
  assert_eq(registry.active_tool_names(), [])
  assert_eq(host.registered.length(), 0)
}

///|
test "F5 Browser builds GET URLs for lawful null omission and literal array elements" {
  let input : @schema.Schema[Array[String]?] = @schema.object(b => {
    let tags = b.req_default(
      "tags",
      @schema.nullable(@schema.array(@schema.string(), min_items=1)),
      None,
      x => x,
    )
    r => r.get(tags)
  })
  let spec : @spec.OpSpec[Array[String]?, Unit, Unit] = @spec.OpSpec::new(
    name="filter_items",
    summary="Filter items",
    effect=ReadOnly,
    input~,
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/items"),
  )
  assert_eq(build_op_http_request(spec, None), Ok((Get, "/items", None)))
  assert_eq(
    build_op_http_request(spec, Some(["open", "", "null", "[]"])),
    Ok((Get, "/items?tags=open&tags=&tags=null&tags=%5B%5D", None)),
  )
}

///|
test "Browser rebrands the projection kernel's neutral codes without losing diagnostics" {
  let input : @schema.Schema[Array[String]] = @schema.object(b => {
    let tags = b.req("tags", @schema.array(@schema.string()), x => x)
    r => r.get(tags)
  })
  let spec : @spec.OpSpec[Array[String], Unit, Unit] = @spec.OpSpec::new(
    name="filter_items",
    summary="Filter items",
    effect=ReadOnly,
    input~,
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/items"),
  )

  // Rebranded: the kernel reports `http.*`, this module still publishes `browser.*`.
  guard @http.build_op_http_request(spec, []) is Err(neutral) else {
    fail("empty array should not project onto a query string")
  }
  guard build_op_http_request(spec, []) is Err(rebranded) else {
    fail("empty array should not project onto a query string")
  }
  assert_eq(neutral.code, "http.unrepresentable_empty_array")
  assert_eq(rebranded.code, "browser.unrepresentable_empty_array")
  assert_eq(
    rebranded.field_errors.map(fe => (fe.pointer, fe.code, fe.message)),
    [
      (
        "/tags", "browser.unrepresentable_empty_array", "query field 'tags' cannot be represented losslessly by omission",
      ),
    ],
  )
  assert_eq(
    (rebranded.message, rebranded.category, rebranded.retryable),
    (neutral.message, neutral.category, neutral.retryable),
  )
  assert_eq(
    (rebranded.hint, rebranded.pointer),
    (neutral.hint, neutral.pointer),
  )

  // A path parameter fault keeps the default `input.invalid` code and names the
  // offender only in `field_errors`, so the rebrand has to reach that level too.
  let keyed : @spec.OpSpec[String, Unit, Unit] = @spec.OpSpec::new(
    name="read_item",
    summary="Read one item",
    effect=ReadOnly,
    input=@schema.object(b => {
      let id = b.req("id", @schema.string(), x => x)
      r => r.get(id)
    }),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/items/{id}"),
  )
  guard build_op_http_request(keyed, "..") is Err(dotted) else {
    fail("a dot-segment path parameter should fail closed")
  }
  assert_eq(dotted.code, "input.invalid")
  assert_eq(dotted.field_errors.map(fe => (fe.pointer, fe.code)), [
    ("/id", "browser.invalid_path_param"),
  ])

  // Already neutral: `field.required` is shared with the server side and must pass through.
  let missing : @spec.OpSpec[Unit, Unit, Unit] = @spec.OpSpec::new(
    name="missing_id",
    summary="Missing route parameter",
    effect=ReadOnly,
    input=@schema.empty_object(),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Get, "/items/{id}"),
  )
  assert_eq(
    build_op_http_request(missing, ()),
    @http.build_op_http_request(missing, ()),
  )
  guard build_op_http_request(missing, ()) is Err(untouched) else {
    fail("a missing path parameter should fail closed")
  }
  assert_eq(untouched.field_errors.map(fe => fe.code), ["field.required"])
}
