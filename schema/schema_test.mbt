///|
#derive(Debug, Eq)
struct RenameCmd {
  id : String
  title : String
  api_secret : String?
}

///|
fn rename_cmd_schema() -> @schema.Schema[RenameCmd] {
  @schema.object(desc="Rename an issue", b => {
    let id = b.req(
      "id",
      @schema.string(min_len=1, trim=true),
      s => s.id,
      desc="Issue identifier",
    )
    let title = b.req(
      "title",
      @schema.string(min_len=3, max_len=80, trim=true),
      s => s.title,
      desc="New issue title",
    )
    let api_secret = b.opt(
      "api_secret",
      @schema.string(min_len=4),
      s => s.api_secret,
      desc="Optional caller secret",
      secret=true,
    )
    r => { id: r.get(id), title: r.get(title), api_secret: r.get(api_secret), }
  })
}

///|
test "bidirectional encode, decode, redact, and json schema stay aligned" {
  let codec = rename_cmd_schema()
  let sample : RenameCmd = {
    id: "ISS-42",
    title: "Fix MCP error pointer",
    api_secret: Some("tok_super_secret"),
  }
  let encoded = codec.encode(sample)
  assert_eq(codec.decode(encoded), Ok(sample))

  let redacted = codec.redact(sample)
  match redacted {
    Object(m) => {
      assert_eq(m.get("id"), Some(Json::string("ISS-42")))
      assert_eq(m.get("api_secret"), Some(Json::string("[REDACTED]")))
    }
    _ => abort("expected JSON object from redact")
  }

  let js = codec.json_schema()
  match js {
    Object(m) => {
      assert_eq(m.get("type"), Some(Json::string("object")))
      assert_eq(m.get("additionalProperties"), Some(Json::boolean(false)))
      match m.get("properties") {
        Some(Object(props)) => {
          match props.get("title") {
            Some(Object(t)) => {
              assert_eq(t.get("minLength"), Some(Json::number(3.0)))
              assert_eq(t.get("maxLength"), Some(Json::number(80.0)))
            }
            _ => abort("missing title schema")
          }
          match props.get("api_secret") {
            Some(Object(s)) =>
              assert_eq(s.get("writeOnly"), Some(Json::boolean(true)))
            _ => abort("missing api_secret schema")
          }
        }
        _ => abort("missing properties")
      }
    }
    _ => abort("expected object JSON schema")
  }
}

///|
#derive(Debug, Eq)
struct TaggedItem {
  label : String
  tags : Array[String]
}

///|
fn tagged_item_schema() -> @schema.Schema[TaggedItem] {
  @schema.object(b => {
    let label = b.req("a/b", @schema.string(min_len=2), s => s.label)
    let tags = b.req(
      "tags",
      @schema.array(@schema.string(min_len=2), min_items=1),
      s => s.tags,
    )
    r => { label: r.get(label), tags: r.get(tags), }
  })
}

///|
test "accumulates multiple RFC 6901 pointer errors including nested arrays and unknown keys" {
  let codec = tagged_item_schema()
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
#derive(Debug, Eq)
struct LargeProfile {
  a : String
  b : Int32
  c : Bool
  d : String?
}

///|
fn large_profile_schema() -> @schema.Schema[LargeProfile] {
  @schema.object(b => {
    let fa = b.req("a", @schema.string(min_len=1), p => p.a)
    let fb = b.req("b", @schema.int(min=0), p => p.b)
    let fc = b.req("c", @schema.boolean(), p => p.c)
    let fd = b.opt("d", @schema.string(min_len=1), p => p.d)
    r => { a: r.get(fa), b: r.get(fb), c: r.get(fc), d: r.get(fd), }
  })
}

///|
test "single canonical object combinator handles arbitrary arity with zero type annotations" {
  let codec = large_profile_schema()
  let sample : LargeProfile = { a: "hi", b: 7, c: true, d: None, }
  assert_eq(codec.decode(codec.encode(sample)), Ok(sample))
}
