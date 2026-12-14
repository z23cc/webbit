///|
extern "js" fn js_install_mock_browser_env() -> Unit =
  #| () => {
  #|   const registered = new Map();
  #|   const aborted = [];
  #|   const listeners = new Map();
  #|   const formAttrs = new Map([
  #|     ["toolname", "items_rename"],
  #|     ["tooldescription", "Rename item"],
  #|   ]);
  #|   const createdChildren = [];
  #|   const makeNode = (tag) => {
  #|     const attrs = new Map();
  #|     const children = [];
  #|     const node = {
  #|       tagName: tag,
  #|       textContent: "",
  #|       attrs,
  #|       children,
  #|       parentNode: null,
  #|       setAttribute: (k, v) => attrs.set(k, String(v)),
  #|       getAttribute: (k) => (attrs.has(k) ? attrs.get(k) : null),
  #|       removeAttribute: (k) => attrs.delete(k),
  #|       appendChild: (c) => {
  #|         c.parentNode = node;
  #|         children.push(c);
  #|         return c;
  #|       },
  #|       querySelector: (sel) => {
  #|         if (sel === ".webbit-field-error") {
  #|           return children.find((c) => c.getAttribute("class") === "webbit-field-error") || null;
  #|         }
  #|         return null;
  #|       },
  #|     };
  #|     return node;
  #|   };
  #|   const fieldWrapper = makeNode("div");
  #|   const titleInput = makeNode("input");
  #|   titleInput.setAttribute("name", "title");
  #|   fieldWrapper.appendChild(titleInput);
  #|
  #|   // Clean form WITHOUT pre-existing .webbit-form-alert!
  #|   const formEl = {
  #|     __webbitFields: [],
  #|     elements: [titleInput],
  #|     attrs: formAttrs,
  #|     children: createdChildren,
  #|     addEventListener: (ev, fn) => {
  #|       if (!listeners.has(ev)) listeners.set(ev, new Set());
  #|       listeners.get(ev).add(fn);
  #|     },
  #|     removeEventListener: (ev, fn) => {
  #|       if (listeners.has(ev)) listeners.get(ev).delete(fn);
  #|     },
  #|     setAttribute: (k, v) => formAttrs.set(k, String(v)),
  #|     removeAttribute: (k) => formAttrs.delete(k),
  #|     getAttribute: (k) => (formAttrs.has(k) ? formAttrs.get(k) : null),
  #|     prepend: (c) => {
  #|       c.parentNode = formEl;
  #|       createdChildren.unshift(c);
  #|     },
  #|     appendChild: (c) => {
  #|       c.parentNode = formEl;
  #|       createdChildren.push(c);
  #|     },
  #|     querySelector: (sel) => {
  #|       if (sel === ".webbit-form-alert") {
  #|         return createdChildren.find((c) => c.getAttribute("class") === "webbit-form-alert") || null;
  #|       }
  #|       return null;
  #|     },
  #|     querySelectorAll: (sel) => {
  #|       if (sel === "input, select, textarea") return [titleInput];
  #|       if (sel === "[aria-invalid='true']") {
  #|         return titleInput.getAttribute("aria-invalid") === "true" ? [titleInput] : [];
  #|       }
  #|       if (sel === ".webbit-field-error") {
  #|         const err = fieldWrapper.querySelector(".webbit-field-error");
  #|         return err ? [err] : [];
  #|       }
  #|       return [];
  #|     },
  #|   };
  #|   const fetchLog = [];
  #|   let nextFetch = { status: 200, text: JSON.stringify({ id: "ISS-1", title: "Done" }) };
  #|   let denyMode = "none"; // "none" | "sync" | "async"
  #|   const OrigFormData = globalThis.FormData;
  #|   globalThis.FormData = class MockFormData {
  #|     constructor(form) {
  #|       this._entries = Array.isArray(form && form.__webbitFields) ? form.__webbitFields : [];
  #|     }
  #|     entries() {
  #|       return this._entries[Symbol.iterator]();
  #|     }
  #|   };
  #|   globalThis.location = { origin: "https://app.example.com" };
  #|   globalThis.__webbitMock = {
  #|     OrigFormData,
  #|     registered,
  #|     aborted,
  #|     listeners,
  #|     formEl,
  #|     titleInput,
  #|     fieldWrapper,
  #|     fetchLog,
  #|     setNextFetch: (status, text) => { nextFetch = { status, text }; },
  #|     setDenyMode: (mode) => { denyMode = mode; },
  #|   };
  #|   globalThis.document = {
  #|     createElement: (tag) => makeNode(tag),
  #|     modelContext: {
  #|       registerTool: (tool, opts) => {
  #|         if (denyMode === "sync") {
  #|           throw new Error("SecurityError: sync Permissions-Policy denied");
  #|         }
  #|         if (denyMode === "async") {
  #|           return {
  #|             then: (_ok, onErr) => {
  #|               onErr(new Error("NotAllowedError: async Permissions-Policy denied"));
  #|             },
  #|           };
  #|         }
  #|         registered.set(tool.name, { tool, signal: opts && opts.signal });
  #|         if (opts && opts.signal) {
  #|           opts.signal.addEventListener("abort", () => {
  #|             aborted.push(tool.name);
  #|             registered.delete(tool.name);
  #|           });
  #|         }
  #|         return Promise.resolve();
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
  #|   if (globalThis.__webbitMock && globalThis.__webbitMock.OrigFormData) {
  #|     globalThis.FormData = globalThis.__webbitMock.OrigFormData;
  #|   }
  #|   delete globalThis.document;
  #|   delete globalThis.fetch;
  #|   delete globalThis.location;
  #|   delete globalThis.__webbitMock;
  #| }

///|
extern "js" fn js_mock_has_tool(name : String) -> Bool =
  #| (name) => !!(globalThis.__webbitMock && globalThis.__webbitMock.registered.has(name))

///|
extern "js" fn js_mock_was_aborted(name : String) -> Bool =
  #| (name) => !!(globalThis.__webbitMock && globalThis.__webbitMock.aborted.includes(name))

///|
extern "js" fn js_mock_set_deny_mode(mode : String) -> Unit =
  #| (mode) => { if (globalThis.__webbitMock) globalThis.__webbitMock.setDenyMode(mode); }

///|
extern "js" fn js_mock_form_has_toolname() -> Bool =
  #| () => !!(globalThis.__webbitMock && globalThis.__webbitMock.formEl.getAttribute("toolname"))

///|
extern "js" fn js_mock_invoke_tool_sync_check(
  name : String,
  args_json : String,
) -> Bool =
  #| (name, argsJson) => {
  #|   const entry = globalThis.__webbitMock.registered.get(name);
  #|   if (!entry) return false;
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
  #|   const beforeFetch = m.fetchLog.length;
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
  #|   const last = m.fetchLog.length > beforeFetch ? m.fetchLog[m.fetchLog.length - 1] : null;
  #|   const fieldErr = m.fieldWrapper.querySelector(".webbit-field-error");
  #|   return JSON.stringify({
  #|     prevented,
  #|     responded,
  #|     fetchDelta: m.fetchLog.length - beforeFetch,
  #|     lastUrl: last ? last.url : "",
  #|     lastMode: last ? last.init.mode : "",
  #|     lastCredentials: last ? last.init.credentials : "",
  #|     lastCsrf: last && last.init.headers ? last.init.headers["x-csrf-token"] || "" : "",
  #|     lastBody: last ? last.init.body || "" : "",
  #|     titleInvalid: m.titleInput.getAttribute("aria-invalid") || "",
  #|     titleFieldErr: fieldErr ? fieldErr.textContent : "",
  #|   });
  #| }

///|
test "js target: same-origin mode fetch, FormData _csrf lift, DOM field error creation, dispose_all, and single-delivery isolation" {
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

  // 2. Sync Permissions-Policy SecurityError is caught cleanly.
  js_mock_set_deny_mode("sync")
  assert_true(
    registry.register_server_tool(search_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      None
    })
    is Err(_),
  )
  js_mock_set_deny_mode("none")

  // 3. BrowserFetchHost rejects cross-origin & backslash/control URLs at FFI boundary.
  let mut blocked_count = 0
  for bad_url in ["//evil.example.com/steal", "/\\evil.com/x", "/ok\nbad"] {
    (fetcher as &FetchHost).fetch_json(Get, bad_url, [], None, res => {
      if res is Err(_) {
        blocked_count += 1
      }
    })
  }
  assert_eq(blocked_count, 3)

  // 4. attach_declarative_form with NO explicit csrf_token provider:
  //    - reserves tool name
  //    - lifts hidden `_csrf` from FormData into `X-CSRF-Token` header (stripped from body)
  //    - creates inline `.webbit-field-error` + `aria-invalid="true"` on a clean form without pre-existing alert
  //    - sends resolved same-origin URL `https://app.example.com/items/ISS-1` with `mode: "same-origin"`!
  let form_handle = attach_declarative_form(
    registry,
    "form[data-webbit-op='items_rename']",
    rename_op_spec(),
    fetcher as &FetchHost,
    path_params=Map([("id", "ISS-1")]),
  ).unwrap()

  // Imperative registration of the same declarative tool name in the same document MUST fail.
  assert_true(
    registry.register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      Some("csrf-js-1")
    })
    is Err(_),
  )

  // 4a. Invalid short title -> local fault, fetchDelta == 0, creates inline field error & sets aria-invalid="true"!
  let bad_outcome = js_mock_dispatch_form_submit(
    "[[\"_csrf\",\"hidden-tok-1\"],[\"title\",\"x\"]]", true,
  )
  assert_true(bad_outcome.contains("\"prevented\":true"))
  assert_true(bad_outcome.contains("\"responded\":true"))
  assert_true(bad_outcome.contains("\"fetchDelta\":0"))
  assert_true(bad_outcome.contains("\"titleInvalid\":\"true\""))
  assert_false(bad_outcome.contains("\"titleFieldErr\":\"\""))

  // 4b. Valid agentInvoked submit -> fetchDelta == 1, absolute same-origin URL, mode: "same-origin",
  //     lifted X-CSRF-Token header, and `_csrf` NOT in JSON body!
  let ok_outcome = js_mock_dispatch_form_submit(
    "[[\"_csrf\",\"hidden-tok-1\"],[\"title\",\"Valid JS Title\"]]", true,
  )
  assert_true(ok_outcome.contains("\"prevented\":true"))
  assert_true(ok_outcome.contains("\"responded\":true"))
  assert_true(ok_outcome.contains("\"fetchDelta\":1"))
  assert_true(
    ok_outcome.contains("\"lastUrl\":\"https://app.example.com/items/ISS-1\""),
  )
  assert_true(ok_outcome.contains("\"lastMode\":\"same-origin\""))
  assert_true(ok_outcome.contains("\"lastCredentials\":\"same-origin\""))
  assert_true(ok_outcome.contains("\"lastCsrf\":\"hidden-tok-1\""))
  assert_false(ok_outcome.contains("hidden-tok-1\",\"title"))

  // 5. registry.dispose_all() disposes the attached declarative form handle, removes
  //    its submit listener & toolname attribute, and frees its reserved name!
  assert_true(js_mock_form_has_toolname())
  registry.dispose_all()
  assert_true(form_handle.is_disposed())
  assert_false(js_mock_form_has_toolname())

  // Submitting after dispose_all MUST NOT be intercepted anymore!
  let after_dispose = js_mock_dispatch_form_submit(
    "[[\"_csrf\",\"hidden-tok-1\"],[\"title\",\"After Dispose\"]]", true,
  )
  assert_true(after_dispose.contains("\"prevented\":false"))
  assert_true(after_dispose.contains("\"fetchDelta\":0"))

  // Re-attaching the same mounted form after dispose_all restores WebMCP DOM attributes!
  let reattached = attach_declarative_form(
    registry,
    "form[data-webbit-op='items_rename']",
    rename_op_spec(),
    fetcher as &FetchHost,
    path_params=Map([("id", "ISS-1")]),
  ).unwrap()
  assert_true(js_mock_form_has_toolname())
  reattached.dispose()
  assert_false(js_mock_form_has_toolname())

  // Declarative tool name is reusable immediately after dispose.
  let imp_handle = registry
    .register_server_tool(rename_op_spec(), fetcher as &FetchHost, csrf_token=() => {
      Some("csrf-js-1")
    })
    .unwrap()
  imp_handle.dispose()

  // 6. Promise/thenable registerTool rejection triggers on_async_error rollback and frees active_tool_names!
  js_mock_set_deny_mode("async")
  let reg_errs : Array[String] = []
  let async_res = registry.register_server_tool(
    search_op_spec(),
    fetcher as &FetchHost,
    csrf_token=() => None,
    on_register_error=e => reg_errs.push(e),
  )
  assert_true(async_res is Err(_))
  assert_false(registry.active_tool_names().contains("items_search"))
  assert_eq(reg_errs.length(), 1)
  assert_true(reg_errs[0].contains("NotAllowedError"))
  js_mock_set_deny_mode("none")

  // Declarative name reservation + tracked handle cleanup via dispose_all.
  let mut decl_cleaned = false
  assert_true(registry.reserve_declarative_name("decl_form") is Ok(_))
  let decl_handle = registry.track_declarative_handle(Some("decl_form"), fn() {
    decl_cleaned = true
  })
  registry.dispose_all()
  assert_true(decl_handle.is_disposed())
  assert_true(decl_cleaned)
  assert_true(registry.reserve_declarative_name("decl_form") is Ok(_))
}
