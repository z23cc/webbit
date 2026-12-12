///|
async test "F5 POST and pure MCP preserve explicit empty arrays and null" {
  let input : @wb.Schema[Array[String]?] = @wb.object(b => {
    let tags = b.req_default(
      "tags",
      @wb.nullable(@wb.array(@wb.string())),
      Some(["open"]),
      x => x,
    )
    r => r.get(tags)
  })
  let samples = [Some(["open"]), Some([]), None]
  let post : @wb.OpSpec[Array[String]?, Array[String]?, @wb.PolicyError] = @wb.OpSpec::new(
    name="post_tags",
    summary="Echo posted tags",
    effect=ReadOnly,
    input~,
    output=input,
    http=@wb.HttpBind::new(Post, "/items"),
    input_samples=samples,
    output_samples=samples,
  )
  let mcp : @wb.OpSpec[Array[String]?, Array[String]?, @wb.PolicyError] = @wb.OpSpec::new(
    name="mcp_tags",
    summary="Echo MCP tags",
    effect=ReadOnly,
    input~,
    output=input,
    mcp=@wb.McpBind::default(),
    input_samples=samples,
    output_samples=samples,
  )
  let app : @wb.App[Unit] = @wb.App::new()
  app.add(@wb.bind(post, @wb.Policy::public_unit(), (_, tags) => tags))
  app.add(@wb.bind(mcp, @wb.Policy::public_unit(), (_, tags) => tags))
  let harness = @tk.TestHarness::new(app)
  assert_eq(harness.verify(strict=true), [])
  for value in [Some([]), None] {
    assert_eq(harness.http_call(post, (), value), Ok(200, value))
    assert_eq(harness.mcp_http_call(mcp, (), value), ToolOk(value))
  }
}
