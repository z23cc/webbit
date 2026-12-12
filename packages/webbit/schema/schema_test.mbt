///|
#derive(Debug, Eq, ToJson, FromJson)
enum Priority {
  Low
  High
}

///|
#derive(Debug, Eq)
struct RenameCmd {
  id : String
  title : String
  priority : Priority
  score : Double
  note : String?
  labels : Map[String, String]
  api_secret : String?
}

///|
fn priority_schema() -> @schema.Schema[Priority] {
  @schema.enum_str([("low", Low), ("high", High)], desc="Issue priority")
}

///|
fn rename_cmd_schema() -> @schema.Schema[RenameCmd] {
  @schema.object(desc="Rename an issue", b => {
    let id = b.req("id", @schema.string(min_len=1, trim=true), s => s.id)
    let title = b.req(
      "title",
      @schema.string(min_len=3, max_len=80, trim=true),
      s => s.title,
    )
    let priority = b.req_default("priority", priority_schema(), Low, s => {
      s.priority
    })
    let score = b.req_default(
      "score",
      @schema.double(min=0.0, max=100.0),
      1.5,
      s => s.score,
    )
    let note = b.req_default("note", @schema.nullable(@schema.string()), None, s => {
      s.note
    })
    let labels = b.req_default(
      "labels",
      @schema.map(@schema.string(min_len=1)),
      Map([]),
      s => s.labels,
    )
    let api_secret = b.opt(
      "api_secret",
      @schema.string(min_len=4),
      s => s.api_secret,
      secret=true,
    )
    r => {
      id: r.get(id),
      title: r.get(title),
      priority: r.get(priority),
      score: r.get(score),
      note: r.get(note),
      labels: r.get(labels),
      api_secret: r.get(api_secret),
    }
  })
}

///|
test "bidirectional encode, decode, defaults, enum, nullable, map, and redact stay aligned" {
  let codec = rename_cmd_schema()
  assert_true(codec.is_object())
  assert_true(codec.has_scalar_property("id"))
  assert_true(codec.has_scalar_property("score"))
  assert_true(!codec.has_scalar_property("labels"))

  let labels : Map[String, String] = Map([])
  labels["area"] = "mcp"
  let sample : RenameCmd = {
    id: "ISS-42",
    title: "Fix MCP error pointer",
    priority: High,
    score: 98.5,
    note: None,
    labels,
    api_secret: Some("tok_super_secret"),
  }
  assert_eq(codec.decode(codec.encode(sample)), Ok(sample))

  let minimal : Map[String, Json] = Map([])
  minimal["id"] = Json::string("ISS-1")
  minimal["title"] = Json::string("Default check")
  match codec.decode(Json::object(minimal)) {
    Ok(v) => {
      assert_eq(v.priority, Low)
      assert_eq(v.score, 1.5)
      assert_eq(v.note, None)
      assert_eq(v.labels.length(), 0)
    }
    Err(_) => abort("expected defaulted fields to decode cleanly")
  }

  match codec.redact(sample) {
    Object(m) => {
      assert_eq(m.get("id"), Some(Json::string("ISS-42")))
      assert_eq(m.get("api_secret"), Some(Json::string("[REDACTED]")))
    }
    _ => abort("expected JSON object from redact")
  }
}

///|
#derive(Debug, Eq)
struct Leaf {
  value : String
}

///|
#derive(Debug, Eq)
struct Mid {
  leaf : Leaf
}

///|
#derive(Debug, Eq)
struct Root {
  mid : Mid
}

///|
test "nested object decodes each field and refine predicate exactly once (single-pass cache)" {
  let mut refine_calls = 0
  let leaf_schema : @schema.Schema[Leaf] = @schema.object(b => {
    let value = b.req(
      "value",
      @schema.string(min_len=1).refine(
        code="leaf.non_empty",
        message="must not be empty",
        v => {
          refine_calls += 1
          v.length() > 0
        },
      ),
      s => s.value,
    )
    r => { value: r.get(value), }
  })
  let mid_schema : @schema.Schema[Mid] = @schema.object(b => {
    let leaf = b.req("leaf", leaf_schema, s => s.leaf)
    r => { leaf: r.get(leaf), }
  })
  let root_schema : @schema.Schema[Root] = @schema.object(b => {
    let mid = b.req("mid", mid_schema, s => s.mid)
    r => { mid: r.get(mid), }
  })

  let sample : Root = { mid: { leaf: { value: "once", }, }, }
  assert_eq(root_schema.decode(root_schema.encode(sample)), Ok(sample))
  assert_eq(refine_calls, 1)
}

///|
#derive(Debug, Eq)
struct TaggedItem {
  label : String
  tags : Array[String]
}

///|
test "accumulates multiple RFC 6901 pointer errors including nested arrays and unknown keys" {
  let codec : @schema.Schema[TaggedItem] = @schema.object(b => {
    let label = b.req("a/b", @schema.string(min_len=2), s => s.label)
    let tags = b.req(
      "tags",
      @schema.array(@schema.string(min_len=2), min_items=1),
      s => s.tags,
    )
    r => { label: r.get(label), tags: r.get(tags), }
  })
  let bad : Map[String, Json] = Map([])
  bad["a/b"] = Json::string("x")
  bad["tags"] = Json::array([Json::string("ok"), Json::string("")])
  bad["extra"] = Json::boolean(true)

  match codec.decode(Json::object(bad)) {
    Ok(_) => abort("expected validation failure")
    Err(errs) => {
      let pointers = errs.map(e => e.pointer)
      assert_true(pointers.contains("/a~1b"))
      assert_true(pointers.contains("/tags/1"))
      assert_true(pointers.contains("/extra"))
      assert_eq(errs.length(), 3)
    }
  }
}

///|
test "double and int schemas reject non-finite numbers (NaN and Infinity)" {
  let d = @schema.double(min=0.0, max=10.0)
  let i = @schema.int(min=0, max=10)
  assert_true(d.decode(Json::number(0.0 / 0.0)) is Err(_))
  assert_true(d.decode(Json::number(1.0 / 0.0)) is Err(_))
  assert_true(i.decode(Json::number(0.0 / 0.0)) is Err(_))
  assert_true(i.decode(Json::number(1.0 / 0.0)) is Err(_))
}

///|
#derive(Debug, Eq)
struct PatchPayload {
  opt_str : String?
  tri_note : String??
  def_note : String?
  secret_tok : String
}

///|
test "opt/req_default honor nullable, reject null on non-nullable, hide secret defaults, and count Unicode code points" {
  let codec : @schema.Schema[PatchPayload] = @schema.object(b => {
    let opt_str = b.opt("opt_str", @schema.string(min_len=2, max_len=2), s => {
      s.opt_str
    })
    let tri_note = b.opt("tri_note", @schema.nullable(@schema.string()), s => {
      s.tri_note
    })
    let def_note = b.req_default(
      "def_note",
      @schema.nullable(@schema.string()),
      Some("fallback"),
      s => s.def_note,
    )
    let secret_tok = b.req_default(
      "secret_tok",
      @schema.string().secret(),
      "super-secret-default",
      s => s.secret_tok,
    )
    r => {
      opt_str: r.get(opt_str),
      tri_note: r.get(tri_note),
      def_note: r.get(def_note),
      secret_tok: r.get(secret_tok),
    }
  })

  let schema_str = codec.json_schema().stringify()
  assert_true(!schema_str.contains("super-secret-default"))
  assert_true(codec.has_scalar_property("def_note"))

  assert_true(
    codec.decode(Json::object(Map([("opt_str", Json::null())]))) is Err(_),
  )

  let clear_sample : PatchPayload = {
    opt_str: Some("🎉a"),
    tri_note: Some(None),
    def_note: None,
    secret_tok: "live",
  }
  assert_eq(codec.decode(codec.encode(clear_sample)), Ok(clear_sample))

  assert_true(
    codec.decode(Json::object(Map([("opt_str", Json::string("🎉"))])))
    is Err(_),
  )

  match codec.decode(Json::object(Map([]))) {
    Ok(v) => {
      assert_eq(v.tri_note, None)
      assert_eq(v.def_note, Some("fallback"))
      assert_eq(v.secret_tok, "super-secret-default")
    }
    Err(_) => abort("expected defaults on empty object")
  }

  let nested_secret : @schema.Schema[Leaf] = @schema.object(b => {
    let value = b.req_default("value", @schema.string(), "nested-secret-val", (
      s : Leaf,
    ) => s.value)
    r => { value: r.get(value), }
  }).secret()
  assert_true(
    !nested_secret.json_schema().stringify().contains("nested-secret-val"),
  )
  assert_eq(
    nested_secret.decode(Json::object(Map([]))),
    Ok({ value: "nested-secret-val", }),
  )
}
