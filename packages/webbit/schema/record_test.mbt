///|
#derive(Debug, Eq, ToJson, FromJson)
enum RecordMode {
  Keep
  Drop
}

///|
#derive(Debug, Eq)
struct RecordSample {
  id : String
  mode : RecordMode
  tags : Array[String]
  memo : String?
}

///|
test "record matches object field rules and freezes mutable defaults" {
  let id_schema = @schema.string(min_len=1, trim=true)
  let mode_schema = @schema.enum_str([("keep", Keep), ("drop", Drop)])
  let tags_schema = @schema.array(@schema.string(trim=true))
  let memo_schema = @schema.string()
  let default_tags = [" inbox "]
  let object : @schema.Schema[RecordSample] = @schema.object(
    b => {
      let id = b.req("id", id_schema, v => v.id, desc="Identifier")
      let mode = b.req("mode", mode_schema, v => v.mode)
      let tags = b.req_default("tags/list", tags_schema, default_tags, v => {
        v.tags
      })
      let memo = b.opt("memo", memo_schema, v => v.memo, secret=true)
      r => {
        id: r.get(id),
        mode: r.get(mode),
        tags: r.get(tags),
        memo: r.get(memo),
      }
    },
    desc="Record sample",
    strict=true,
  )
  let record : @schema.Schema[RecordSample] = @schema.record(
    id => mode => tags => memo => RecordSample::{ id, mode, tags, memo, },
    b => {
      b
      .req("id", id_schema, v => v.id, desc="Identifier")
      .req("mode", mode_schema, v => v.mode)
      .req_default("tags/list", tags_schema, default_tags, v => v.tags)
      .opt("memo", memo_schema, v => v.memo, secret=true)
    },
    desc="Record sample",
    strict=true,
  )
  default_tags.push("changed")
  assert_eq(record.json_schema(), object.json_schema())
  assert_eq(record.default_errors(), object.default_errors())
  let raw : Json = { "id": " A ", "mode": "keep" }
  let expected : RecordSample = {
    id: "A",
    mode: Keep,
    tags: ["inbox"],
    memo: None,
  }
  let first = record.decode(raw).unwrap()
  assert_eq(first, expected)
  assert_eq(first, object.decode(raw).unwrap())
  assert_eq(record.encode(first), {
    "id": "A",
    "mode": "keep",
    "tags/list": ["inbox"],
  })
  assert_eq(record.encode(first), object.encode(first))
  first.tags.push("local")
  assert_eq(record.decode(raw), Ok(expected))

  let with_memo : Json = {
    "id": "A",
    "mode": "drop",
    "tags/list": ["custom"],
    "memo": "secret",
  }
  let value = record.decode(with_memo).unwrap()
  assert_eq(value, object.decode(with_memo).unwrap())
  assert_eq(record.encode(value), with_memo)
  assert_eq(record.redact(value), object.redact(value))
  assert_eq(record.redact(value), {
    "id": "A",
    "mode": "drop",
    "tags/list": ["custom"],
    "memo": "[REDACTED]",
  })

  let invalid : Json = {
    "mode": "invalid",
    "tags/list": [false],
    "memo": null,
    "x~/y": true,
  }
  let errors = record.decode(invalid).unwrap_err()
  assert_eq(record.decode(invalid), object.decode(invalid))
  assert_eq(errors.map(e => e.pointer), [
    "/id", "/mode", "/tags~1list/0", "/memo", "/x~0~1y",
  ])
}

///|
#derive(Debug, Eq)
struct RecordPair {
  left : String
  right : String
}

///|
test "record validates each field before applying curried constructor stages" {
  let events : Array[String] = []
  let left_schema = @schema.string().refine(code="left", message="left", _ => {
    events.push("decode left")
    true
  })
  let right_schema = @schema.string().refine(code="right", message="right", value => {
    events.push("decode right")
    value != "reject"
  })
  let record : @schema.Schema[RecordPair] = @schema.record(
    left => {
      events.push("apply left")
      right => {
        events.push("apply right")
        RecordPair::{ left, right, }
      }
    },
    b => {
      b
      .req("left", left_schema, v => v.left)
      .req("right", right_schema, v => v.right)
    },
  )
  assert_eq(events, [])
  assert_true(record.decode({ "left": "L", "right": "reject" }) is Err(_))
  assert_eq(events, ["decode left", "decode right"])
  events.clear()
  assert_true(
    record.decode({ "left": "L", "right": "R", "extra": true }) is Err(_),
  )
  assert_eq(events, ["decode left", "decode right"])
  events.clear()
  assert_eq(
    record.decode({ "left": "L", "right": "R" }),
    Ok({ left: "L", right: "R", }),
  )
  assert_eq(events, ["decode left", "decode right", "apply left", "apply right"])
}
