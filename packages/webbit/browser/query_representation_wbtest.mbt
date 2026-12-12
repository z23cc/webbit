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
