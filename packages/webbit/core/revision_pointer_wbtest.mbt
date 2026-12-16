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
