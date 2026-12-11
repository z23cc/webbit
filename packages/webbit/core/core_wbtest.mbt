///|
test "parse_route_path and compare_route_patterns validate syntax and overlap" {
  let multi = match @spec.parse_route_path("/issues/{id}/comments/{cid}") {
    Ok(segs) => segs
    Err(e) => abort(e)
  }
  assert_eq(multi, [
    Static("issues"),
    Param("id"),
    Static("comments"),
    Param("cid"),
  ])
  assert_eq(@spec.parse_route_path("/"), Ok([]))
  assert_true(@spec.parse_route_path("issues") is Err(_))
  assert_true(@spec.parse_route_path("/issues/") is Err(_))
  assert_true(@spec.parse_route_path("/issues//id") is Err(_))
  assert_true(@spec.parse_route_path("/issues/x{id}") is Err(_))
  assert_true(@spec.parse_route_path("/issues/{id}/x/{id}") is Err(_))
  assert_true(@spec.parse_route_path("/caf%C3%A9") is Err(_))
  assert_true(@spec.parse_route_path("/release#notes") is Err(_))
  assert_true(@spec.parse_route_path("/release?notes") is Err(_))
  assert_true(@spec.parse_route_path("/issues/{id#bad}") is Err(_))
  assert_true(@spec.parse_route_path("/a/../items") is Err(_))
  assert_true(@spec.parse_route_path("/a/./items") is Err(_))

  let a = @spec.parse_route_path("/files/export").unwrap()
  let b = @spec.parse_route_path("/files/{id}").unwrap()
  let c = @spec.parse_route_path("/files/{slug}").unwrap()
  let x = @spec.parse_route_path("/a/{x}/b").unwrap()
  let y = @spec.parse_route_path("/a/b/{y}").unwrap()
  assert_eq(@spec.compare_route_patterns(a, b), Ordered)
  assert_eq(@spec.compare_route_patterns(b, c), Identical)
  assert_eq(@spec.compare_route_patterns(x, y), Ambiguous)
}

///|
test "is_wire_safe_tool_name rejects dots, spaces, and empty strings" {
  assert_true(is_wire_safe_tool_name("issues_rename"))
  assert_true(is_wire_safe_tool_name("issues-rename-2"))
  assert_true(!is_wire_safe_tool_name("issues.rename"))
  assert_true(!is_wire_safe_tool_name("issues rename"))
  assert_true(!is_wire_safe_tool_name(""))
}

///|
test "access_allows enforces Public and Authenticated scope requirements" {
  let reader = Principal::from_bearer(
    Identity::new(subject="bob", scopes=["issues:read"]),
  )
  assert_true(access_allows(Public, None))
  assert_true(access_allows(Public, Some(reader)))
  assert_true(!access_allows(Authenticated([]), None))
  assert_true(access_allows(Authenticated([]), Some(reader)))
  assert_true(access_allows(Authenticated(["issues:read"]), Some(reader)))
  assert_true(!access_allows(Authenticated(["issues:write"]), Some(reader)))
}
