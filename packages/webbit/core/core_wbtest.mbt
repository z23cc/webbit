///|
test "extract_path_params and normalize_route_pattern handle multi-param paths" {
  assert_eq(extract_path_params("/issues/{id}/comments/{cid}"), ["id", "cid"])
  assert_eq(extract_path_params("/ping"), [])
  assert_eq(
    normalize_route_pattern("/issues/{id}/comments/{cid}"),
    "/issues/{}/comments/{}",
  )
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
