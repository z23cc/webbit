///|
fn catalog_app() -> @wb.App[Unit] {
  let app = @wb.App::new()
  app.add(
    @wb.bind(@api.get_book_spec(), @wb.Policy::public_unit(), (_, input) => {
      if input.id != "field-guide" {
        raise BookNotFound
      }
      { title: "Field Guide", }
    }),
  )
  app
}

///|
async test "consumer catalog over loopback HTTP" {
  let router = @wb.Router::new(catalog_app())
  assert_eq(router.verify(strict=true), [])
  let server = @runtime.NativeHttpServer::bind(router, (), addr="127.0.0.1:0")
  defer server.close()
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => server.serve())
    let url = "http://127.0.0.1:\{server.port()}/books/field-guide"
    let (response, body) = @async.with_timeout(5_000, () => @ahttp.get(url))
    assert_eq(response.code, 200)
    assert_eq(
      @json.parse(body.text()),
      @json.parse("{\"title\":\"Field Guide\"}"),
    )
  })
}

///|
async test "consumer catalog over MCP STDIO" {
  let harness = @testkit.TestHarness::new(catalog_app())
  let outcome = harness.mcp_stdio_call(
    @api.get_book_spec(),
    (),
    { id: "field-guide", },
    identity=@wb.Identity::new(subject="consumer", tenant="fixture", scopes=[]),
  )
  assert_eq(outcome, ToolOk({ title: "Field Guide", }))
}
