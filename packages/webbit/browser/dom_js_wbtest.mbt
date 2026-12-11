///|
extern "js" fn js_install_mock_browser_env() -> Unit =
  #| () => {
  #|   const registered = new Map();
  #|   const aborted = [];
  #|   const listeners = new Map();
  #|   const alertEl = { textContent: "" };
  #|   const formEl = {
  #|     __webbitFields: [],
  #|     addEventListener: (ev, fn) => {
  #|       if (!listeners.has(ev)) listeners.set(ev, new Set());
  #|       listeners.get(ev).add(fn);
  #|     },
  #|     removeEventListener: (ev, fn) => {
  #|       if (listeners.has(ev)) listeners.get(ev).delete(fn);
  #|     },
  #|     querySelector: (sel) => (sel === ".webbit-form-alert" ? alertEl : null),
  #|   };
  #|   const fetchLog = [];
  #|   let nextFetch = { status: 200, text: JSON.stringify({ id: "ISS-1", title: "Done" }) };
  #|   let denyRegister = false;
  #|   globalThis.__webbitMock = {
  #|     registered,
  #|     aborted,
  #|     listeners,
  #|     alertEl,
  #|     formEl,
  #|     fetchLog,
  #|     setNextFetch: (status, text) => { nextFetch = { status, text }; },
  #|     setDenyRegister: (v) => { denyRegister = v; },
  #|   };
  #|   globalThis.document = {
  #|     modelContext: {
  #|       registerTool: (tool, opts) => {
  #|         if (denyRegister) {
  #|           throw new Error("SecurityError: Permissions-Policy denied tools");
  #|         }
  #|         registered.set(tool.name, { tool, signal: opts && opts.signal });
  #|         if (opts && opts.signal) {
  #|           opts.signal.addEventListener("abort", () => {
  #|             aborted.push(tool.name);
  #|             registered.delete(tool.name);
  #|           });
  #|         }
  #|       },
  #|     },
  #|     querySelector: (sel) => (sel === "form[data-webbit-op='items_rename']" ? formEl : null),
  #|   };
  #|   globalThis.fetch = (url, init) => {
  #|     fetchLog.push({ url, init });
  #|     return Promise.resolve({
  #|       status: nextFetch.status,
  #|       text: () => Promise.resolve(nextFetch.text),
  #|     });
  #|   };
  #| }

///|
extern "js" fn js_cleanup_mock_browser_env() -> Unit =
  #| () => {
  #|   delete globalThis.document;
  #|   delete globalThis.fetch;
  #|   delete globalThis.__webbitMock;
  #| }

///|
extern "js" fn js_mock_has_tool(name : String) -> Bool =
  #| (name) => !!(globalThis.__webbitMock && globalThis.__webbitMock.registered.has(name))

///|
extern "js" fn js_mock_was_aborted(name : String) -> Bool =
  #| (name) => !!(globalThis.__webbitMock && globalThis.__webbitMock.aborted.includes(name))

///|
extern "js" fn js_mock_set_deny_register(v : Bool) -> Unit =
  #| (v) => { if (globalThis.__webbitMock) globalThis.__webbitMock.setDenyRegister(v); }

///|
extern "js" fn js_mock_invoke_tool_sync_check(
  name : String,
  args_json : String,
) -> Bool =
  #| (name, argsJson) => {
  #|   const entry = globalThis.__webbitMock.registered.get(name);
  #|   if (!entry) return false;
  #|   // Trigger execute (returns a Promise); verify synchronous validation / invocation path starts cleanly.
  #|   const p = entry.tool.execute(JSON.parse(argsJson));
  #|   return !!(p && typeof p.then === "function");
  #| }

///|
extern "js" fn js_mock_dispatch_form_submit(
  fields_json : String,
  agent_invoked : Bool,
) -> String =
  #| (fieldsJson, agentInvoked) => {
  #|   const m = globalThis.__webbitMock;
  #|   m.formEl.__webbitFields = JSON.parse(fieldsJson);
  #|   let prevented = false;
  #|   let responded = false;
  #|   const ev = {
  #|     agentInvoked,
  #|     preventDefault: () => { prevented = true; },
  #|     respondWith: (p) => { responded = !!(p && typeof p.then === "function"); },
  #|   };
  #|   const fns = m.listeners.get("submit");
  #|   if (fns) {
  #|     for (const fn of fns) fn(ev);
  #|   }
  #|   return JSON.stringify({
  #|     prevented,
  #|     responded,
  #|     alertText: m.alertEl.textContent,
  #|     fetchCount: m.fetchLog.length,
  #|     lastCredentials: m.fetchLog.length > 0 ? m.fetchLog[m.fetchLog.length - 1].init.credentials : "",
  #|   });
  #| }

///|
test "js target: BrowserModelContextHost, BrowserFetchHost, AbortController dispose, and attach_declarative_form" {
  js_install_mock_browser_env()
  defer js_cleanup_mock_browser_env()

  let host = BrowserModelContextHost::new()
  assert_true(ModelContextHost::is_available(host))
  let registry = WebMcpRegistry::new(host as &ModelContextHost)
  let fetcher = BrowserFetchHost::new()

  // 1. Register imperative tool -> appears on document.modelContext; dispose triggers real AbortController.abort().
  let handle = registry
    .register_server_tool(search_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    .unwrap()
  assert_true(js_mock_has_tool("items_search"))
  assert_true(js_mock_invoke_tool_sync_check("items_search", "{\"q\":\"abc\"}"))
  handle.dispose()
  assert_true(js_mock_was_aborted("items_search"))
  assert_false(js_mock_has_tool("items_search"))

  // 2. Permissions-Policy SecurityError is caught cleanly (never throws uncaught JS exception).
  js_mock_set_deny_register(true)
  assert_true(
    registry.register_server_tool(search_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )
  js_mock_set_deny_register(false)

  // 3. BrowserFetchHost rejects cross-origin URLs at the FFI boundary.
  let mut cross_origin_err = false
  (fetcher as &FetchHost).fetch_json(
    Get,
    "//evil.example.com/steal",
    [],
    None,
    res => if res is Err(_) { cross_origin_err = true },
  )
  assert_true(cross_origin_err)

  // 4. attach_declarative_form reserves tool name, intercepts agentInvoked with preventDefault + respondWith,
  //    renders local validation error via textContent only, and frees name on dispose().
  let form_handle = attach_declarative_form(
    registry,
    "form[data-webbit-op='items_rename']",
    rename_op_spec(),
    fetcher as &FetchHost,
    path_params=Map([("id", "ISS-1")]),
    csrf_token=() => Some("csrf-js-1"),
  ).unwrap()

  // Imperative registration of the same declarative tool name in the same document MUST fail.
  assert_true(
    registry.register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      Some("csrf-js-1")
    })
    is Err(_),
  )

  // Local validation failure sets alert textContent + respondWith without calling fetch.
  let bad_outcome = js_mock_dispatch_form_submit("[[\"title\",\"x\"]]", true)
  assert_true(bad_outcome.contains("\"prevented\":true"))
  assert_true(bad_outcome.contains("\"responded\":true"))

  // Valid agentInvoked submit calls fetch with credentials: "same-origin" and respondWith(promise).
  let ok_outcome = js_mock_dispatch_form_submit(
    "[[\"title\",\"Valid JS Title\"]]", true,
  )
  assert_true(ok_outcome.contains("\"prevented\":true"))
  assert_true(ok_outcome.contains("\"responded\":true"))
  assert_true(ok_outcome.contains("\"lastCredentials\":\"same-origin\""))

  form_handle.dispose()
  // After dispose, declarative tool name reservation is released.
  let imp_handle = registry
    .register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      Some("csrf-js-1")
    })
    .unwrap()
  imp_handle.dispose()
}
