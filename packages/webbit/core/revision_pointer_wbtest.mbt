// White-box checks for `revision_pointer_defect`, pinning the boundary between
// "the path crosses a secret" and "a sibling below the path is secret". The
// second must stay usable: the server redacts only the marked field, so a
// revision living next to a secret is still readable.

///|
fn rev_pair_schema(
  second_name : String,
  second : @schema.Schema[String],
) -> @schema.Schema[(String, String)] {
  @schema.object(b => {
    let rev = b.req("rev", @schema.string(), value => value.0)
    let other = b.req(second_name, second, value => value.1)
    r => (r.get(rev), r.get(other))
  })
}

///|
test "a revision beside a secret sibling stays usable" {
  // `/rev` is readable even though `/note` next to it never comes back, and
  // even though the parent object therefore cannot be echoed whole.
  let flat = rev_pair_schema("note", @schema.string().secret())
  assert_eq(revision_pointer_defect(flat.json_schema(), "/rev"), None)

  let nested : @schema.Schema[(String, String)] = @schema.object(b => {
    let parent = b.req("parent", flat, value => value)
    r => r.get(parent)
  })
  assert_eq(revision_pointer_defect(nested.json_schema(), "/parent/rev"), None)
  assert_eq(
    revision_pointer_defect(nested.json_schema(), "/parent/note"),
    Some("names a write-only field, so it can never be read back"),
  )
}

///|
test "a revision under a secret parent is never usable" {
  let crosses = "crosses write-only field, so it can never be read back"
  let plain = rev_pair_schema("note", @schema.string())

  // `.secret()` on a plain object marks the object node itself.
  let secret_parent : @schema.Schema[(String, String)] = @schema.object(b => {
    let parent = b.req("parent", plain.secret(), value => value)
    r => r.get(parent)
  })
  assert_eq(
    revision_pointer_defect(secret_parent.json_schema(), "/parent/rev"),
    Some(crosses),
  )

  // `.secret()` on a nullable marks the `anyOf` wrapper, and unwrapping it
  // used to discard the marker and let `/parent/rev` through.
  let secret_nullable : @schema.Schema[(String, String)?] = @schema.nullable(
    plain,
  ).secret()
  let wrapped : @schema.Schema[(String, String)?] = @schema.object(b => {
    let parent = b.req("parent", secret_nullable, value => value)
    r => r.get(parent)
  })
  assert_eq(
    revision_pointer_defect(wrapped.json_schema(), "/parent/rev"),
    Some(crosses),
  )

  // A secret root leaves nothing readable at all.
  assert_eq(
    revision_pointer_defect(plain.secret().json_schema(), "/rev"),
    Some(crosses),
  )
}

///|
test "a nullable parent that is not secret is still crossable" {
  let plain = rev_pair_schema("note", @schema.string())
  let nullable_parent : @schema.Schema[(String, String)?] = @schema.object(b => {
    let parent = b.req("parent", @schema.nullable(plain), value => value)
    r => r.get(parent)
  })
  assert_eq(
    revision_pointer_defect(nullable_parent.json_schema(), "/parent/rev"),
    None,
  )
}

///|
fn[I : Eq] rev_verify_app(
  input : @schema.Schema[I],
  sample : I,
  pointer : String,
) -> App[Unit] {
  let app : App[Unit] = App::new()
  let spec : @spec.OpSpec[I, Int32, PolicyError] = @spec.OpSpec::new(
    name="rev_probe",
    summary="Probe revision pointer validation",
    effect=Mutating,
    input~,
    output=@schema.int(),
    revision_pointer=pointer,
    input_samples=[sample],
    output_samples=[1],
  )
  app.add(bind(spec, Policy::public_unit(), (_, _) => 1))
  app
}

///|
test "revision_pointer rejects root, malformed syntax, missing fields, and direct writeOnly fields" {
  let flat = rev_pair_schema("note", @schema.string().secret())
  let flat_schema = flat.json_schema()

  // Empty pointer names the input root, not a revision field.
  assert_eq(
    revision_pointer_defect(flat_schema, ""),
    Some("must name a field, not the input root"),
  )
  // Missing leading slash is not an RFC 6901 pointer.
  assert_eq(
    revision_pointer_defect(flat_schema, "rev"),
    Some("must be an RFC 6901 pointer starting with '/'"),
  )
  // Empty reference tokens cannot name a declared field.
  assert_eq(
    revision_pointer_defect(flat_schema, "/"),
    Some("contains an empty reference token"),
  )
  // Nonexistent top-level and nested properties fail resolution.
  assert_eq(
    revision_pointer_defect(flat_schema, "/missing"),
    Some("'missing' is not a declared object property"),
  )
  let nested : @schema.Schema[(String, String)] = @schema.object(b => {
    let parent = b.req("parent", flat, value => value)
    r => r.get(parent)
  })
  assert_eq(
    revision_pointer_defect(nested.json_schema(), "/parent/missing"),
    Some("'missing' is not a declared object property"),
  )

  // Pointing directly at a writeOnly leaf, a nullable writeOnly leaf, or an
  // object that contains a writeOnly descendant must all be rejected.
  let direct_secret = "names a write-only field, so it can never be read back"
  assert_eq(revision_pointer_defect(flat_schema, "/note"), Some(direct_secret))
  let nullable_secret : @schema.Schema[String?] = @schema.object(b => {
    let note = b.req("note", @schema.nullable(@schema.string().secret()), value =>
      value)
    r => r.get(note)
  })
  assert_eq(
    revision_pointer_defect(nullable_secret.json_schema(), "/note"),
    Some(direct_secret),
  )
  assert_eq(
    revision_pointer_defect(nested.json_schema(), "/parent"),
    Some(direct_secret),
  )

  // Surface through App::verify with the canonical code and message format.
  for
    (pointer, reason) in [
      ("", "must name a field, not the input root"),
      ("rev", "must be an RFC 6901 pointer starting with '/'"),
      ("/missing", "'missing' is not a declared object property"),
      ("/note", direct_secret),
    ] {
    let app = rev_verify_app(flat, ("r1", "secret"), pointer)
    assert_eq(app.verify(strict=true), [
      VerifyIssue::new(
        op_name="rev_probe",
        code="verify.invalid_revision_pointer",
        message="revision_pointer '\{pointer}' \{reason}",
      ),
    ])
  }
}

///|
test "revision_pointer cannot descend into arrays or dynamic maps" {
  let item = rev_pair_schema("note", @schema.string())
  let with_array : @schema.Schema[Array[(String, String)]] = @schema.object(b => {
    let items = b.req("items", @schema.array(item), value => value)
    r => r.get(items)
  })
  assert_eq(
    revision_pointer_defect(with_array.json_schema(), "/items/0"),
    Some("'0' is not a declared object property"),
  )
  assert_eq(
    revision_pointer_defect(with_array.json_schema(), "/items/0/rev"),
    Some("'0' is not a declared object property"),
  )

  let with_map : @schema.Schema[Map[String, String]] = @schema.object(b => {
    let meta = b.req("meta", @schema.map(@schema.string()), value => value)
    r => r.get(meta)
  })
  assert_eq(
    revision_pointer_defect(with_map.json_schema(), "/meta/rev"),
    Some("'rev' is not a declared object property"),
  )
  assert_eq(
    revision_pointer_defect(@schema.map(@schema.string()).json_schema(), "/rev"),
    Some("'rev' is not a declared object property"),
  )

  let app_arr = rev_verify_app(with_array, [("r1", "n1")], "/items/0/rev")
  assert_eq(app_arr.verify(strict=true), [
    VerifyIssue::new(
      op_name="rev_probe",
      code="verify.invalid_revision_pointer",
      message="revision_pointer '/items/0/rev' '0' is not a declared object property",
    ),
  ])
  let app_map = rev_verify_app(with_map, Map([("rev", "r1")]), "/meta/rev")
  assert_eq(app_map.verify(strict=true), [
    VerifyIssue::new(
      op_name="rev_probe",
      code="verify.invalid_revision_pointer",
      message="revision_pointer '/meta/rev' 'rev' is not a declared object property",
    ),
  ])
}

///|
test "revision_pointer unescapes RFC 6901 ~1 and ~0 tokens when resolving keys" {
  let escaped : @schema.Schema[(String, String, String)] = @schema.object(b => {
    let slash = b.req("a/b", @schema.string(), value => value.0)
    let tilde = b.req("a~b", @schema.string(), value => value.1)
    let combo = b.req("~1", @schema.string(), value => value.2)
    r => (r.get(slash), r.get(tilde), r.get(combo))
  })
  let schema = escaped.json_schema()
  assert_eq(revision_pointer_defect(schema, "/a~1b"), None)
  assert_eq(revision_pointer_defect(schema, "/a~0b"), None)
  // `~01` must unescape in a single pass to `~1`, not `/`.
  assert_eq(revision_pointer_defect(schema, "/~01"), None)
  // Without `~1`, `/a/b` walks into property `a` which does not exist.
  assert_eq(
    revision_pointer_defect(schema, "/a/b"),
    Some("'a' is not a declared object property"),
  )

  let app = rev_verify_app(escaped, ("r1", "r2", "r3"), "/a~1b")
  assert_eq(app.verify(strict=true), [])
}

///|
test "revision_pointer rejects a bare tilde instead of taking it literally" {
  // The schema really does declare a property named `a~b`, whose only correct
  // encoding is `/a~0b`. Passing the raw name through used to resolve too,
  // which quietly accepted a pointer no other RFC 6901 reader would agree with.
  let escaped : @schema.Schema[(String, String)] = @schema.object(b => {
    let tilde = b.req("a~b", @schema.string(), value => value.0)
    let rev = b.req("rev", @schema.string(), value => value.1)
    r => (r.get(tilde), r.get(rev))
  })
  let schema = escaped.json_schema()
  assert_eq(revision_pointer_defect(schema, "/a~0b"), None)
  assert_eq(
    revision_pointer_defect(schema, "/a~b"),
    Some("contains '~b', but RFC 6901 allows only '~0' and '~1'"),
  )
  // A trailing `~` has no escape character after it at all.
  assert_eq(
    revision_pointer_defect(schema, "/rev~"),
    Some("ends with a bare '~'"),
  )
  assert_eq(revision_pointer_defect(schema, "/~"), Some("ends with a bare '~'"))
  // A malformed token is reported even when a later token would also fail, so
  // the first defect on the path is the one an author sees.
  assert_eq(
    revision_pointer_defect(schema, "/a~2b/missing"),
    Some("contains '~2', but RFC 6901 allows only '~0' and '~1'"),
  )

  // Surface through App::verify with the canonical code and message format.
  for
    (pointer, reason) in [
      ("/a~b", "contains '~b', but RFC 6901 allows only '~0' and '~1'"),
      ("/rev~", "ends with a bare '~'"),
    ] {
    let app = rev_verify_app(escaped, ("t1", "r1"), pointer)
    assert_eq(app.verify(strict=true), [
      VerifyIssue::new(
        op_name="rev_probe",
        code="verify.invalid_revision_pointer",
        message="revision_pointer '\{pointer}' \{reason}",
      ),
    ])
  }

  // The correct encoding still verifies clean.
  let ok = rev_verify_app(escaped, ("t1", "r1"), "/a~0b")
  assert_eq(ok.verify(strict=true), [])
}
