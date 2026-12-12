///|
test "inline defaults stay frozen and decode once per field per request" {
  let source = [" Inbox "]
  let mut checks = 0
  let schema : @schema.Schema[Array[String]] = @schema.object(b => {
    let filter = b.req(
      "filter",
      @schema.object(child => {
        let tags = child.req_default(
          "tags",
          @schema.array(@schema.string(trim=true)).refine(
            code="tags.checked",
            message="check tags",
            _ => {
              checks += 1
              true
            },
          ),
          source,
          v => v,
        )
        r => r.get(tags)
      }),
      v => v,
    )
    r => r.get(filter)
  })
  source.push("changed")
  let raw : Json = { "filter": {} }
  let first = schema.decode(raw).unwrap()
  assert_eq(checks, 1)
  assert_eq(first, ["Inbox"])
  first.push("local")
  assert_eq(raw, { "filter": {} })
  let desc = schema.json_schema()
  guard desc
    is {
      "properties": {
        "filter": {
          "properties": { "tags": { "default": Array(xs), .. }, .. },
          ..
        },
        ..
      },
      ..
    } else {
    fail("missing declared default")
  }
  assert_eq(xs, [Json::string("Inbox")])
  xs.push(Json::string("changed"))
  let before = checks
  assert_eq(schema.decode(raw), Ok(["Inbox"]))
  assert_eq(checks, before + 1)
  assert_eq(schema.decode({ "filter": { "tags": [" Inbox "] } }), Ok(["Inbox"]))
  assert_eq(checks, before + 2)
  assert_false(schema.json_schema().stringify().contains("changed"))
  assert_eq(checks, before + 2)
}

///|
test "optional parents and null stay absent or null through nested containers" {
  let source = [" first "]
  let schema : @schema.Schema[Array[Map[String, Array[String]?]]?] = @schema.object(b => {
      let groups = b.opt(
        "groups",
        @schema.array(
          @schema.map(
            @schema.nullable(
              @schema.object(child => {
                let field = child.req_default(
                  "tags",
                  @schema.array(@schema.string(trim=true), min_items=1),
                  source,
                  x => x,
                )
                r => r.get(field)
              }).refine(code="empty", message="empty", tags => !tags.is_empty()),
            ),
          ),
        ),
        x => x,
      )
      r => r.get(groups)
    },
  )
  source.push("later")
  assert_eq(schema.decode({}), Ok(None))
  assert_true(schema.decode({ "groups": null }) is Err(_))
  let raw : Json = { "groups": [{ "a": {}, "b": {}, "c": null }] }
  let group = schema.decode(raw).unwrap().unwrap()[0]
  group["a"].unwrap().push("local")
  assert_eq(group["b"], Some(["first"]))
  assert_eq(group["c"], None)
  assert_eq(raw, { "groups": [{ "a": {}, "b": {}, "c": null }] })
  guard schema.decode({ "groups": [{ "x/y": { "tags": [] } }] }) is Err(es) else {
    fail("explicit array should be checked")
  }
  assert_eq(es[0].pointer, "/groups/0/x~1y/tags")
}

///|
test "hidden defaults are validated and isolated without publishing their values" {
  let raw = ["hidden"]
  let schema : @schema.Schema[Array[String]] = @schema.object(b => {
    let secret_field = b.req_default(
      "s",
      @schema.array(@schema.string()),
      raw,
      x => x,
      secret=true,
    )
    r => r.get(secret_field)
  })
  raw.push("later")
  let first = schema.decode({}).unwrap()
  first.push("local")
  assert_eq(schema.decode({}), Ok(["hidden"]))
  assert_eq(schema.default_errors(), [])
  assert_false(schema.json_schema().stringify().contains("hidden"))
  assert_false(schema.redact(first).stringify().contains("hidden"))
  let wrapped : @schema.Schema[Array[String]] = @schema.object(b => {
    let child = b.req_default("parent", schema, ["hidden"], x => x)
    r => r.get(child)
  })
  assert_false(wrapped.json_schema().stringify().contains("hidden"))
}

///|
test "invalid defaults have the same decoding errors as explicit input" {
  let schema : @schema.Schema[Int32] = @schema.object(b => {
    let n = b.req_default("limit", @schema.int(min=1, max=10), 20, x => x)
    r => r.get(n)
  })
  assert_eq(schema.default_errors(), [("/limit", "number.max")])
  assert_eq(schema.decode({}), schema.decode({ "limit": 20 }))
  assert_true(
    schema.decode({}) is Err([{ pointer: "/limit", code: "number.max", .. }]),
  )
  assert_false(schema.json_schema().stringify().contains("default"))
}
