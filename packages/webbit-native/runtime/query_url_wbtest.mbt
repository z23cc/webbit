///|
async test "F5 literal URL queries preserve empty strings and order and reject source conflicts" {
  let input : @wb.Schema[(String, Array[String]?)] = @wb.object(b => {
    let id = b.req("id", @wb.string(min_len=1), item => item.0)
    let tags = b.req_default(
      "tags",
      @wb.nullable(@wb.array(@wb.string(), min_items=1)),
      None,
      item => item.1,
    )
    r => (r.get(id), r.get(tags))
  })
  let app : @wb.App[Unit] = @wb.App::new()
  for (name, verb) in [("get_tags", @wb.HttpMethod::Get), ("post_tags", Post)] {
    let spec : @wb.OpSpec[
      (String, Array[String]?),
      (String, Array[String]?),
      @wb.PolicyError,
    ] = @wb.OpSpec::new(
      name~,
      summary="Echo item tags",
      effect=ReadOnly,
      input~,
      output=input,
      http=@wb.HttpBind::new(verb, "/items/{id}"),
      input_samples=[("one", None), ("one", Some(["open"]))],
      output_samples=[("one", None), ("one", Some(["open"]))],
    )
    app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, item) => item))
  }
  let router = @wb.Router::new(app)
  assert_eq(router.verify(strict=true), [])
  let server = NativeHttpServer::bind(router, (), addr="127.0.0.1:0")
  defer server.close()
  let base = "http://127.0.0.1:\{server.port()}"
  @async.with_task_group(group => {
    group.spawn_bg(() => server.serve(), no_wait=true)
    let cases : Array[(String, Json)] = [
      ("/items/one", { "id": "one", "tags": null }),
      ("/items/one?tags=", { "id": "one", "tags": [""] }),
      (
        "/items/one?tags=closed&tags=&tags=null&tags=%5B%5D&tags=open",
        { "id": "one", "tags": ["closed", "", "null", "[]", "open"] },
      ),
    ]
    for (target, expected) in cases {
      let (head, body) = @ahttp.get(base + target)
      assert_eq(head.code, 200)
      assert_eq(@json.parse(body.text()), expected)
    }
    let (path_head, path_body) = @ahttp.get(
      base + "/items/one?id=two&tags=open",
    )
    assert_eq(path_head.code, 422)
    let path_fault = @wb.Fault::from_json(@json.parse(path_body.text())).unwrap()
    assert_eq(path_fault.code, "input.duplicate_conflict")
    assert_eq(path_fault.pointer, Some("/id"))

    let (body_head, body) = @ahttp.post(
      base + "/items/one?tags=open&tags=closed",
      "{\"tags\":[\"closed\",\"open\"]}",
      headers=Map([
        (@ahttp.CaseInsensitiveString("content-type"), "application/json"),
      ]),
    )
    assert_eq(body_head.code, 422)
    let body_fault = @wb.Fault::from_json(@json.parse(body.text())).unwrap()
    assert_eq(body_fault.code, "input.duplicate_conflict")
    assert_eq(body_fault.pointer, Some("/tags"))
  })
}
