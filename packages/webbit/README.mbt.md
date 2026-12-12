# z23cc/webbit

Agent-first Web framework core for MoonBit (`moonc v1.0.0-rc2`) with **zero third-party dependencies** across `native`, `js`, and `wasm-gc`.

## Author one operation

Use a sibling `catalog_api_spec` package shared by the server and browser. Declare
`"z23cc/webbit@0.1.0"` in the application module's `import` block and put
`import { "z23cc/webbit" @wb, }` in the spec's `moon.pkg`. For local candidates,
put the extracted core and your application in the same `moon.work`.

1. Define input and output types with `#derive(Debug, Eq)`. Map every case of a
   domain `suberror` to a `Fault` via `IntoFault`. Include a stable code, a
   recovery hint and, for field errors, a JSON pointer such as `/id`.
2. Use an object input for HTTP and MCP. Declare each path parameter as a
   top-level scalar. Use `@wb.empty_object()` for a parameterless operation.
   The same builder supplies encoding, decoding, field descriptions and redaction.
3. Set the effect, opt into each binding, and supply example inputs, outputs and
   errors. This complete spec is also used by the archive consumer tests.

```moonbit nocheck
///|
#derive(Debug, Eq)
pub(all) struct BookInput {
  id : String
}

///|
#derive(Debug, Eq)
pub(all) struct Book {
  title : String
}

///|
#derive(Debug, Eq)
pub(all) suberror CatalogError {
  BookNotFound
}

///|
pub impl @wb.IntoFault for CatalogError with fn fault(self) {
  match self {
    BookNotFound =>
      @wb.Fault::not_found(
        code="catalog.book_not_found",
        message="Book not found",
        hint="Check the book ID and try again",
      )
  }
}

///|
pub fn get_book_spec() -> @wb.OpSpec[BookInput, Book, CatalogError] {
  @wb.OpSpec::new(
    name="catalog_get_book",
    summary="Get a book by ID",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.object(b => {
      let id = b.req("id", @wb.string(min_len=1), book => book.id)
      r => { id: r.get(id), }
    }),
    output=@wb.object(b => {
      let title = b.req("title", @wb.string(min_len=1), book => book.title)
      r => { title: r.get(title), }
    }),
    http=@wb.HttpBind::new(Get, "/books/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ id: "field-guide", }],
    output_samples=[{ title: "Field Guide", }],
    error_samples=[BookNotFound],
  )
}
```

In your server package, import the spec as `@api` and the facade as `@wb`.
Register the policy and the typed handler together.

```moonbit nocheck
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
```

Use `Policy::require_scopes` for scoped calls or `Policy::authenticated` to
grant a narrower application capability. Keep access decisions out of the
handler. For writes, check any expected record version atomically with the
change. A replay key deduplicates retries within its scope and retention
window. It cannot prevent a second editor from overwriting stale data.

In tests, assert `router.verify(strict=true) == []` or use `app.verify` for
an application without HTTP. Inspect each issue's `op_name`, `code` and
`message` on failure. Missing samples and missing remediation hints are
reported separately. Import `"z23cc/webbit/testkit"` for transport checks.
`app.call(spec, env, input)` takes three positional arguments even if the
environment is `Unit`. Import `"z23cc/webbit/browser"` explicitly in the JS
entry point. Keep the shared spec free of native and DOM dependencies.

## Packages

- **`z23cc/webbit`** (root author facade, `@wb`): re-exports the canonical authoring API (`schema`, `spec`, `core`, `http`, `mcp`, `html`) via `pub using`. Never re-exports `browser/`.
- **`z23cc/webbit/schema`**: single-pass cached bidirectional `ObjectBuilder[S]` (`string`, `int`, `double`, `boolean`, `enum_str`, `nullable`, `array`, `map`, `empty_object`, `req_default`, RFC 6901 pointers, `secret=true` redaction, and form coercion/round-trip verification).
- **`z23cc/webbit/spec`**: read-only `pub` contracts (`Access`, `Effect`, `HttpBind`, `McpBind`, `WebMcpBind`, canonical route segment overlap classifier, `Fault` with symmetric `to_json`/`from_json`, `IntoFault`, `OpSpec`).
- **`z23cc/webbit/core`**: `Authenticator`, read-only `Principal`, stock `Policy` factories, atomic lease `IdempotencyStore` with SHA-256 input digests and `nocancel` `complete`/`abort`, `TraceSink`, typed `App::call`, `App::verify`, and scope-filtered discovery.
- **`z23cc/webbit/http`**: Sans-IO lossless `HttpRequest`/`HttpResponse`, streaming `BodySink`, injection-safe `SseEvent`, authenticated `RawRoute` & `RawRoute::form_post`, specificity `Router` with auto `HEAD`/`OPTIONS`, and `/llms.txt` + OpenAPI 3.1 projection.
- **`z23cc/webbit/mcp`**: first-party Sans-IO MCP JSON-RPC 2.0 server (`2025-11-25` / `2025-06-18`), unconditional `Origin` allowlist gate, Streamable HTTP, progressive discovery meta-tools, and bounded STDIO framing + `InFlightRegistry` cancellation.
- **`z23cc/webbit/html`**: XSS-safe `Html` builder (`text`, `el`, `fragment`, `raw_trusted`, `Html::render`), declarative WebMCP `render_op_form`, `render_document`, `page_route`, and `form_action_route`.
- **`z23cc/webbit/browser`**: W3C WebMCP (`document.modelContext.registerTool`) & progressive-enhancement bridge.
  - Multi-target core (`native` / `js` / `wasm-gc`): `ModelContextHost`, `FetchHost`, `ToolDescriptor`, `ToolHandle`, `WebMcpRegistry` (`register_server_tool`, `register_client_tool`, `dispose_all`), `build_op_http_request`, `decide_form_submit`, `parse_fault_json`.
  - JS-only DOM skin (`--target js`, `dom_js.mbt`, not present in native `.mbti`):
    - `BrowserModelContextHost::new()` — wraps `document.modelContext` / `navigator.modelContext` with per-tool `AbortController`.
    - `BrowserFetchHost::new()` — strict same-origin (`mode: "same-origin"`, `credentials: "same-origin"`) JSON fetch adapter.
    - `attach_declarative_form(selector, spec, registry, fetch_host, ...)` — binds rendered `<form toolname="...">` elements for progressive enhancement and WebMCP `SubmitEvent::respondWith`.
- **`z23cc/webbit/testkit`**: zero-port typed `TestHarness[Env]`, `VirtualClock`, HTML WebMCP contract checker, SSE `drain_body`, and three-transport replay/fault/security/privacy conformance checks.

## License

Apache-2.0. See `LICENSE` in this module.
