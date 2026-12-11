///|
test "sha256_hex matches NIST vectors and canonical_json_sha256 is key-order invariant" {
  assert_eq(
    @core.sha256_hex(""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  assert_eq(
    @core.sha256_hex("abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )

  let m1 : Map[String, Json] = Map([])
  m1["b"] = Json::number(2.0)
  m1["a"] = Json::string("x")
  let m2 : Map[String, Json] = Map([])
  m2["a"] = Json::string("x")
  m2["b"] = Json::number(2.0)
  assert_eq(
    @core.canonical_json_sha256(Json::object(m1)),
    @core.canonical_json_sha256(Json::object(m2)),
  )
}

///|
test "AuthInput provides case-insensitive header access and preserves multi-values" {
  let inp = @core.AuthInput::new(Post, "/mcp", [
    ("Authorization", "Bearer tok1"),
    ("X-Custom", "a"),
    ("x-custom", "b"),
  ])
  assert_eq(inp.header("authorization"), Some("Bearer tok1"))
  assert_eq(inp.headers_all("X-CUSTOM"), ["a", "b"])
}
