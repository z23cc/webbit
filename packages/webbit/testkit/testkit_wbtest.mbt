///|
test "VirtualClock advances monotonically and drives deterministic TTL expiry" {
  let clock = VirtualClock::new(start_ms=5_000L)
  assert_eq(clock.now(), 5_000L)
  clock.advance(250L)
  assert_eq(clock.now(), 5_250L)
  clock.advance(-100L)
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
test "build_http_request encodes path params, query arrays, and JSON bodies from OpSpec" {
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
      replay_key="rk-1",
    ) {
    Ok(r) => r
    Err(e) => abort(e)
  }
  assert_eq(post_req.path, "/items/ISS-1")
  assert_eq(post_req.header("idempotency-key"), Some("rk-1"))
  let body_str = @utf8.decode_lossy(post_req.body)
  assert_true(!body_str.contains("\"id\""))
  assert_true(body_str.contains("\"limit\":9"))
}
