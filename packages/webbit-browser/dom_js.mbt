///|
extern "js" fn js_model_context_available() -> Bool =
  #| () => {
  #|   const g = typeof globalThis !== "undefined" ? globalThis : null;
  #|   if (!g) return false;
  #|   const ctx =
  #|     (g.document && g.document.modelContext) ||
  #|     (g.navigator && g.navigator.modelContext);
  #|   return !!(ctx && typeof ctx.registerTool === "function");
  #| }

///|
extern "js" fn js_register_webmcp_tool(
  descriptor_json : String,
  run : (String, (Bool, String) -> Unit) -> Unit,
  on_ok : (() -> Unit) -> Unit,
  on_err : (String) -> Unit,
  on_async_err : (String) -> Unit,
) -> Unit =
  #| (descriptorJson, run, onOk, onErr, onAsyncErr) => {
  #|   try {
  #|     const g = typeof globalThis !== "undefined" ? globalThis : null;
  #|     const ctx =
  #|       g &&
  #|       ((g.document && g.document.modelContext) ||
  #|         (g.navigator && g.navigator.modelContext));
  #|     if (!ctx || typeof ctx.registerTool !== "function") {
  #|       onErr("WebMCP modelContext is unavailable in this browser");
  #|       return;
  #|     }
  #|     const desc = JSON.parse(descriptorJson);
  #|     const controller = new AbortController();
  #|     const tool = {
  #|       name: desc.name,
  #|       description: desc.description,
  #|       inputSchema: desc.inputSchema,
  #|       annotations: desc.annotations,
  #|       execute: (args) =>
  #|         new Promise((resolve, reject) => {
  #|           let payload = "{}";
  #|           try {
  #|             payload = JSON.stringify(
  #|               args === undefined || args === null ? {} : args,
  #|             );
  #|           } catch (_e) {
  #|             reject(new Error("WebMCP tool arguments are not JSON-serializable"));
  #|             return;
  #|           }
  #|           let settled = false;
  #|           const done = (ok, jsonText) => {
  #|             if (settled) return;
  #|             settled = true;
  #|             let parsed = null;
  #|             try {
  #|               parsed = JSON.parse(jsonText);
  #|             } catch (_e) {
  #|               parsed = { raw: jsonText };
  #|             }
  #|             if (ok) {
  #|               resolve(parsed);
  #|             } else {
  #|               resolve({ isError: true, fault: parsed });
  #|             }
  #|           };
  #|           try {
  #|             run(payload, done);
  #|           } catch (err) {
  #|             if (!settled) {
  #|               settled = true;
  #|               reject(err);
  #|             }
  #|           }
  #|         }),
  #|     };
  #|     const ret = ctx.registerTool(tool, { signal: controller.signal });
  #|     const dispose = () => {
  #|       try {
  #|         controller.abort();
  #|       } catch (_e) {}
  #|     };
  #|     onOk(dispose);
  #|     if (ret && typeof ret.then === "function") {
  #|       ret.then(
  #|         () => {},
  #|         (err) => {
  #|           dispose();
  #|           onAsyncErr(err && err.message ? String(err.message) : String(err));
  #|         },
  #|       );
  #|     }
  #|   } catch (err) {
  #|     onErr(err && err.message ? String(err.message) : String(err));
  #|   }
  #| }

///|
extern "js" fn js_fetch_json(
  verb : String,
  url : String,
  headers_json : String,
  has_body : Bool,
  body_json : String,
  on_ok : (Int32, Bool, String) -> Unit,
  on_err : (String) -> Unit,
) -> Unit =
  #| (verb, url, headersJson, hasBody, bodyJson, onOk, onErr) => {
  #|   let settled = false;
  #|   const deliverOk = (status, hasJson, text) => {
  #|     if (settled) return;
  #|     settled = true;
  #|     onOk(status, hasJson, text);
  #|   };
  #|   const deliverErr = (msg) => {
  #|     if (settled) return;
  #|     settled = true;
  #|     onErr(msg);
  #|   };
  #|   let fetchTarget = "";
  #|   let init = null;
  #|   const g = typeof globalThis !== "undefined" ? globalThis : null;
  #|   try {
  #|     if (
  #|       typeof url !== "string" ||
  #|       !url.startsWith("/") ||
  #|       url.startsWith("//") ||
  #|       url.startsWith("/\\") ||
  #|       /[\x00-\x1f\x7f\\]/.test(url)
  #|     ) {
  #|       deliverErr("BrowserFetchHost only permits same-origin relative URLs starting with '/'");
  #|       return;
  #|     }
  #|     if (!g || typeof g.fetch !== "function") {
  #|       deliverErr("globalThis.fetch is unavailable");
  #|       return;
  #|     }
  #|     // Resolve against the document's true origin (immune to <base href="..."> hijacks)
  #|     // and verify parsed origin matches before issuing a `mode: "same-origin"` fetch.
  #|     const docOrigin =
  #|       (g.location && typeof g.location.origin === "string" && g.location.origin !== "null"
  #|         ? g.location.origin
  #|         : g.document &&
  #|             g.document.location &&
  #|             typeof g.document.location.origin === "string" &&
  #|             g.document.location.origin !== "null"
  #|           ? g.document.location.origin
  #|           : null);
  #|     const syntheticBase = "https://webbit-same-origin.invalid";
  #|     const baseOrigin = docOrigin || syntheticBase;
  #|     const parsed = new URL(url, baseOrigin);
  #|     if (parsed.origin !== baseOrigin) {
  #|       deliverErr("BrowserFetchHost blocked cross-origin URL resolution");
  #|       return;
  #|     }
  #|     fetchTarget = docOrigin ? parsed.href : parsed.pathname + parsed.search;
  #|     const pairs = JSON.parse(headersJson);
  #|     const headers = {};
  #|     for (const pair of pairs) {
  #|       if (Array.isArray(pair) && pair.length === 2) {
  #|         headers[String(pair[0])] = String(pair[1]);
  #|       }
  #|     }
  #|     if (hasBody) {
  #|       headers["content-type"] = "application/json";
  #|     }
  #|     init = {
  #|       method: verb,
  #|       mode: "same-origin",
  #|       credentials: "same-origin",
  #|       redirect: "follow",
  #|       headers,
  #|     };
  #|     if (hasBody) {
  #|       init.body = bodyJson;
  #|     }
  #|   } catch (err) {
  #|     deliverErr(err && err.message ? String(err.message) : String(err));
  #|     return;
  #|   }
  #|   // Start fetch immediately, compute transport outcome cleanly BEFORE invoking
  #|   // application callbacks, and pass deliverOk/deliverErr as sibling .then
  #|   // handlers so observer exceptions never trigger JSON parse or network catches.
  #|   let fetchPromise = null;
  #|   try {
  #|     fetchPromise = Promise.resolve(g.fetch(fetchTarget, init));
  #|   } catch (err) {
  #|     deliverErr(err && err.message ? String(err.message) : String(err));
  #|     return;
  #|   }
  #|   fetchPromise
  #|     .then((resp) =>
  #|       resp.text().then((text) => {
  #|         const status = resp.status | 0;
  #|         if (status === 204 || !text || text.trim() === "") {
  #|           return { ok: true, status, hasJson: false, text: "" };
  #|         }
  #|         try {
  #|           JSON.parse(text);
  #|           return { ok: true, status, hasJson: true, text };
  #|         } catch (_e) {
  #|           return { ok: true, status, hasJson: false, text: "" };
  #|         }
  #|       }),
  #|     )
  #|     .then(
  #|       (outcome) => {
  #|         try {
  #|           deliverOk(outcome.status, outcome.hasJson, outcome.text);
  #|         } catch (obsErr) {
  #|           if (typeof console !== "undefined" && typeof console.error === "function") {
  #|             console.error("webbit/browser observer error:", obsErr);
  #|           }
  #|         }
  #|       },
  #|       (err) => {
  #|         try {
  #|           deliverErr(err && err.message ? String(err.message) : String(err));
  #|         } catch (obsErr) {
  #|           if (typeof console !== "undefined" && typeof console.error === "function") {
  #|             console.error("webbit/browser observer error:", obsErr);
  #|           }
  #|         }
  #|       },
  #|     );
  #| }

///|
extern "js" fn js_attach_form_submit(
  selector : String,
  webmcp_attrs_json : String,
  on_submit : (
    String,
    Bool,
    () -> Unit,
    (Bool, String) -> Unit,
    (String) -> Unit,
  ) -> Unit,
  on_ok : (() -> Unit) -> Unit,
  on_err : (String) -> Unit,
) -> Unit =
  #| (selector, webmcpAttrsJson, onSubmit, onOk, onErr) => {
  #|   try {
  #|     const g = typeof globalThis !== "undefined" ? globalThis : null;
  #|     const doc = g && g.document;
  #|     if (!doc || typeof doc.querySelector !== "function") {
  #|       onErr("document.querySelector is unavailable");
  #|       return;
  #|     }
  #|     const form = doc.querySelector(selector);
  #|     if (!form || typeof form.addEventListener !== "function") {
  #|       onErr("form element not found for selector: " + selector);
  #|       return;
  #|     }
  #|     if (webmcpAttrsJson && typeof form.setAttribute === "function") {
  #|       const attrs = JSON.parse(webmcpAttrsJson);
  #|       if (attrs && typeof attrs.toolname === "string") {
  #|         form.setAttribute("toolname", attrs.toolname);
  #|         if (typeof attrs.tooldescription === "string") {
  #|           form.setAttribute("tooldescription", attrs.tooldescription);
  #|         }
  #|         if (attrs.toolautosubmit === true) {
  #|           form.setAttribute("toolautosubmit", "");
  #|         } else if (typeof form.removeAttribute === "function") {
  #|           form.removeAttribute("toolautosubmit");
  #|         }
  #|       }
  #|     }
  #|     const pointerTopField = (ptr) => {
  #|       if (typeof ptr !== "string" || !ptr.startsWith("/") || ptr.length <= 1) {
  #|         return null;
  #|       }
  #|       const seg = ptr.slice(1).split("/")[0];
  #|       return seg.replace(/~1/g, "/").replace(/~0/g, "~");
  #|     };
  #|     const findControlsByName = (fieldName) => {
  #|       const out = [];
  #|       const list =
  #|         typeof form.querySelectorAll === "function"
  #|           ? form.querySelectorAll("input, select, textarea")
  #|           : Array.isArray(form.elements)
  #|             ? form.elements
  #|             : [];
  #|       for (const el of list) {
  #|         const n =
  #|           typeof el.getAttribute === "function"
  #|             ? el.getAttribute("name")
  #|             : el.name;
  #|         if (n === fieldName) out.push(el);
  #|       }
  #|       return out;
  #|     };
  #|     const clearDomErrors = () => {
  #|       if (typeof form.querySelector === "function") {
  #|         const existingAlert = form.querySelector(".webbit-form-alert");
  #|         if (existingAlert) existingAlert.textContent = "";
  #|       }
  #|       if (typeof form.querySelectorAll === "function") {
  #|         for (const el of form.querySelectorAll("[aria-invalid='true']")) {
  #|           if (typeof el.removeAttribute === "function") {
  #|             el.removeAttribute("aria-invalid");
  #|           }
  #|         }
  #|         for (const el of form.querySelectorAll(".webbit-field-error")) {
  #|           el.textContent = "";
  #|         }
  #|       }
  #|     };
  #|     const ensureFormAlert = () => {
  #|       if (typeof form.querySelector === "function") {
  #|         const existing = form.querySelector(".webbit-form-alert");
  #|         if (existing) return existing;
  #|       }
  #|       if (typeof doc.createElement === "function") {
  #|         const div = doc.createElement("div");
  #|         if (typeof div.setAttribute === "function") {
  #|           div.setAttribute("class", "webbit-form-alert");
  #|           div.setAttribute("role", "alert");
  #|         } else {
  #|           div.className = "webbit-form-alert";
  #|         }
  #|         if (typeof form.prepend === "function") {
  #|           form.prepend(div);
  #|         } else if (typeof form.appendChild === "function") {
  #|           form.appendChild(div);
  #|         }
  #|         return div;
  #|       }
  #|       return null;
  #|     };
  #|     const renderFaultDom = (faultJson) => {
  #|       clearDomErrors();
  #|       if (!faultJson) return;
  #|       let fault = null;
  #|       try {
  #|         fault = JSON.parse(faultJson);
  #|       } catch (_e) {
  #|         return;
  #|       }
  #|       if (!fault || typeof fault !== "object") return;
  #|       const fieldMsgs = new Map();
  #|       const formMsgs = [];
  #|       const addFieldMsg = (name, msg) => {
  #|         if (!fieldMsgs.has(name)) fieldMsgs.set(name, []);
  #|         fieldMsgs.get(name).push(msg);
  #|       };
  #|       if (Array.isArray(fault.field_errors)) {
  #|         for (const fe of fault.field_errors) {
  #|           const fname = pointerTopField(fe && fe.pointer);
  #|           const ctrls = fname ? findControlsByName(fname) : [];
  #|           if (fname && ctrls.length > 0) {
  #|             addFieldMsg(fname, String(fe.message || ""));
  #|           } else if (fe && fe.message) {
  #|             formMsgs.push(String(fe.message));
  #|           }
  #|         }
  #|       }
  #|       if (typeof fault.pointer === "string") {
  #|         const fname = pointerTopField(fault.pointer);
  #|         const ctrls = fname ? findControlsByName(fname) : [];
  #|         if (fname && ctrls.length > 0 && !fieldMsgs.has(fname)) {
  #|           addFieldMsg(fname, String(fault.message || ""));
  #|         } else if (formMsgs.length === 0 && fault.message) {
  #|           formMsgs.push(String(fault.message));
  #|         }
  #|       } else if (fieldMsgs.size === 0 && fault.message) {
  #|         formMsgs.push(String(fault.message));
  #|       }
  #|       for (const [fname, msgs] of fieldMsgs.entries()) {
  #|         const ctrls = findControlsByName(fname);
  #|         const joined = msgs.join("; ");
  #|         for (const ctrl of ctrls) {
  #|           if (typeof ctrl.setAttribute === "function") {
  #|             ctrl.setAttribute("aria-invalid", "true");
  #|           }
  #|         }
  #|         const firstCtrl = ctrls[0];
  #|         const parent = firstCtrl && firstCtrl.parentNode;
  #|         let errNode =
  #|           parent && typeof parent.querySelector === "function"
  #|             ? parent.querySelector(".webbit-field-error")
  #|             : null;
  #|         if (!errNode && parent && typeof doc.createElement === "function") {
  #|           errNode = doc.createElement("p");
  #|           if (typeof errNode.setAttribute === "function") {
  #|             errNode.setAttribute("class", "webbit-field-error");
  #|             errNode.setAttribute("role", "alert");
  #|           }
  #|           if (typeof parent.appendChild === "function") {
  #|             parent.appendChild(errNode);
  #|           }
  #|         }
  #|         if (errNode) {
  #|           errNode.textContent = joined;
  #|         }
  #|       }
  #|       if (formMsgs.length > 0 || fault.hint) {
  #|         const alertEl = ensureFormAlert();
  #|         if (alertEl) {
  #|           const parts = [...formMsgs];
  #|           if (fault.hint) parts.push(String(fault.hint));
  #|           alertEl.textContent = parts.join(" — ");
  #|         }
  #|       }
  #|     };
  #|     let currentSubmit = null;
  #|     const listener = (event) => {
  #|       const submission = {};
  #|       currentSubmit = submission;
  #|       const pairs = [];
  #|       let usedFormData = false;
  #|       if (typeof g.FormData === "function") {
  #|         try {
  #|           const fd = new g.FormData(form);
  #|           for (const entry of fd.entries()) {
  #|             if (typeof entry[1] === "string") {
  #|               pairs.push([String(entry[0]), entry[1]]);
  #|             }
  #|           }
  #|           usedFormData = true;
  #|         } catch (_e) {}
  #|       }
  #|       if (!usedFormData && Array.isArray(form.__webbitFields)) {
  #|         for (const entry of form.__webbitFields) {
  #|           pairs.push([String(entry[0]), String(entry[1])]);
  #|         }
  #|       }
  #|       const agentInvoked = !!(event && event.agentInvoked === true);
  #|       let resolveAgent = null;
  #|       let responded = false;
  #|       const prevent = () => {
  #|         if (event && typeof event.preventDefault === "function") {
  #|           event.preventDefault();
  #|         }
  #|         if (
  #|           agentInvoked &&
  #|           !responded &&
  #|           event &&
  #|           typeof event.respondWith === "function"
  #|         ) {
  #|           responded = true;
  #|           event.respondWith(
  #|             new Promise((resolve) => {
  #|               resolveAgent = resolve;
  #|             }),
  #|           );
  #|         }
  #|       };
  #|       const finish = (ok, jsonText) => {
  #|         if (!resolveAgent) return;
  #|         const fn = resolveAgent;
  #|         resolveAgent = null;
  #|         let parsed = null;
  #|         try {
  #|           parsed = JSON.parse(jsonText);
  #|         } catch (_e) {
  #|           parsed = { raw: jsonText };
  #|         }
  #|         if (ok) {
  #|           fn(parsed);
  #|         } else {
  #|           fn({ isError: true, fault: parsed });
  #|         }
  #|       };
  #|       // Settle every caller, but only the latest submission owns the form's errors.
  #|       onSubmit(JSON.stringify(pairs), agentInvoked, prevent, finish, fault => {
  #|         if (currentSubmit === submission) renderFaultDom(fault);
  #|       });
  #|     };
  #|     form.addEventListener("submit", listener);
  #|     onOk(() => {
  #|       currentSubmit = null;
  #|       try {
  #|         if (typeof form.removeEventListener === "function") {
  #|           form.removeEventListener("submit", listener);
  #|         }
  #|         if (typeof form.removeAttribute === "function") {
  #|           form.removeAttribute("toolname");
  #|           form.removeAttribute("tooldescription");
  #|           form.removeAttribute("toolautosubmit");
  #|         }
  #|       } catch (_e) {}
  #|     });
  #|   } catch (err) {
  #|     onErr(err && err.message ? String(err.message) : String(err));
  #|   }
  #| }

///|
/// Production browser `ModelContextHost` probing `document.modelContext ?? navigator.modelContext`
/// and using a dedicated `AbortController` per tool registration (`dispose()` calls `abort()`).
/// Handles both synchronous throws AND asynchronous Promise rejections from `registerTool`.
pub struct BrowserModelContextHost {}

///|
/// Create a `BrowserModelContextHost` bound to the current browser document.
pub fn BrowserModelContextHost::new() -> BrowserModelContextHost {
  BrowserModelContextHost::{ }
}

///|
pub impl ModelContextHost for BrowserModelContextHost with fn is_available(
  _self,
) {
  js_model_context_available()
}

///|
pub impl ModelContextHost for BrowserModelContextHost with fn register(
  _self,
  descriptor,
  execute,
  on_async_error,
) {
  let result : Ref[Result[() -> Unit, String]] = {
    val: Err("WebMCP registration did not complete synchronously"),
  }
  js_register_webmcp_tool(
    descriptor.to_webmcp_json().stringify(),
    fn(raw_json_str, js_done) {
      let parsed_args = match parse_json_opt(raw_json_str) {
        Some(v) => v
        None => {
          let f = @spec.Fault::validation(
            [
              {
                pointer: "",
                code: "input.invalid_json",
                message: "malformed JSON tool arguments",
              },
            ],
            code="input.invalid_json",
            message="malformed JSON tool arguments",
          )
          js_done(false, f.to_json().stringify())
          return
        }
      }
      execute(parsed_args, fn(res) {
        match res {
          Ok(out_json) => js_done(true, out_json.stringify())
          Err(fault) => js_done(false, fault.to_json().stringify())
        }
      })
    },
    fn(dispose) { result.val = Ok(dispose) },
    fn(err_msg) { result.val = Err(err_msg) },
    on_async_error,
  )
  result.val
}

///|
/// Production browser `FetchHost` enforcing same-origin URL resolution against
/// `location.origin`, `mode: "same-origin"`, and `credentials: "same-origin"`.
pub struct BrowserFetchHost {}

///|
/// Create a strict same-origin `BrowserFetchHost` backed by browser `fetch()`.
pub fn BrowserFetchHost::new() -> BrowserFetchHost {
  BrowserFetchHost::{ }
}

///|
pub impl FetchHost for BrowserFetchHost with fn fetch_json(
  _self,
  verb,
  url,
  headers,
  body,
  on_done,
) {
  let headers_json = Json::array(
    headers.map(p => Json::array([Json::string(p.0), Json::string(p.1)])),
  ).stringify()
  let (has_body, body_json) = match body {
    Some(j) => (true, j.stringify())
    None => (false, "")
  }
  js_fetch_json(
    verb.as_str(),
    url,
    headers_json,
    has_body,
    body_json,
    fn(status, has_json, text) {
      if !has_json {
        on_done(Ok((status, None)))
        return
      }
      on_done(Ok((status, parse_json_opt(text))))
    },
    fn(err_msg) { on_done(Err(err_msg)) },
  )
}

///|
fn parse_json_opt(raw : String) -> Json? {
  try @json.parse(raw) catch {
    _ => None
  } noraise {
    v => Some(v)
  }
}

///|
fn WebMcpRegistry::reserve_declarative_name(
  self : WebMcpRegistry,
  name : String,
) -> Result[Unit, String] {
  if !@core.is_wire_safe_tool_name(name) {
    return Err("declarative WebMCP tool name '\{name}' is not wire-safe")
  }
  if self.active_names.contains(name) || self.declared_form_names.contains(name) {
    return Err(
      "duplicate WebMCP tool name '\{name}' in document (already registered)",
    )
  }
  self.declared_form_names.insert(name)
  Ok(())
}

///|
fn WebMcpRegistry::release_declarative_name(
  self : WebMcpRegistry,
  name : String,
) -> Unit {
  self.declared_form_names.remove(name)
}

///|
fn WebMcpRegistry::track_declarative_handle(
  self : WebMcpRegistry,
  reserved_name : String?,
  cleanup : () -> Unit,
) -> ToolHandle {
  let reg_id = self.next_reg_id
  self.next_reg_id += 1
  let handle : ToolHandle = {
    disposed: { val: false, },
    dispose_fn: fn() {
      self.handles.remove(reg_id)
      if reserved_name is Some(n) {
        self.declared_form_names.remove(n)
      }
      cleanup()
    },
  }
  self.handles[reg_id] = handle
  handle
}

///|
fn parse_form_pairs_json(raw : String) -> Array[(String, String)] {
  guard parse_json_opt(raw) is Some(Array(items)) else { return [] }
  let out : Array[(String, String)] = []
  for item in items {
    if item is Array(pair) &&
      pair.length() == 2 &&
      pair[0] is String(k) &&
      pair[1] is String(v) {
      out.push((k, v))
    }
  }
  out
}

///|
/// Attach progressive enhancement + WebMCP declarative `SubmitEvent.agentInvoked` /
/// `respondWith` interception to a rendered `<form>` element in the DOM.
///
/// Tracks the returned `ToolHandle` inside `registry` so `registry.dispose_all()`
/// removes the listener, clears `toolname` attributes, and releases the reserved
/// declarative tool name cleanly on logout / tenant switch.
/// Renders both form-level alerts and per-field `Fault.field_errors` / `Fault.pointer`
/// feedback via `textContent` (never `innerHTML`).
pub fn[I, O, E] attach_declarative_form(
  registry : WebMcpRegistry,
  selector : String,
  spec : @spec.OpSpec[I, O, E],
  fetcher : &FetchHost,
  path_params~ : Map[String, String] = Map([]),
  csrf_token~ : () -> String? = () => None,
  idempotency_key~ : () -> String? = () => None,
  base_path~ : String = "",
  enhance_human_submit~ : Bool = true,
  require_csrf~ : Bool = true,
  on_result~ : (Result[O, @spec.Fault]) -> Unit = _ => (),
) -> Result[ToolHandle, String] {
  if !is_safe_same_origin_base(base_path) {
    return Err(
      "base_path must be empty or a normalized same-origin path prefix without '?', '#', '..', or trailing '/'",
    )
  }
  let mut reserved_name : String? = None
  if spec.webmcp is Some(wm) {
    if wm.auto_submit && spec.effect != ReadOnly {
      return Err(
        "WebMCP auto_submit=true is forbidden on non-ReadOnly operation '\{spec.name}'",
      )
    }
    if spec.input.contains_secret() || spec.output.contains_secret() {
      return Err(
        "WebMCP declarative form cannot project secret operation '\{spec.name}'",
      )
    }
    let name = wm.resolved_name(spec.name)
    match registry.reserve_declarative_name(name) {
      Ok(_) => reserved_name = Some(name)
      Err(msg) => return Err(msg)
    }
  }
  let expected_status : Int32 = match spec.http {
    Some(h) => h.success_status
    None => 200
  }

  let webmcp_attrs_json = match spec.webmcp {
    Some(wm) =>
      Json::object(
        Map([
          ("toolname", Json::string(wm.resolved_name(spec.name))),
          ("tooldescription", Json::string(wm.title.unwrap_or(spec.summary))),
          (
            "toolautosubmit",
            Json::boolean(wm.auto_submit && spec.effect == ReadOnly),
          ),
        ]),
      ).stringify()
    None => ""
  }

  let attach_res : Ref[Result[() -> Unit, String]] = {
    val: Err("form submit listener attachment did not complete synchronously"),
  }
  js_attach_form_submit(
    selector,
    webmcp_attrs_json,
    fn(pairs_json, agent_invoked, prevent_default, finish_agent, render_fault) {
      let pairs = parse_form_pairs_json(pairs_json)
      let decision = decide_form_submit(
        spec,
        pairs,
        path_params~,
        agent_invoked~,
        csrf_token?=csrf_token(),
        idempotency_key?=idempotency_key(),
        base_path~,
        enhance_human_submit~,
        require_csrf~,
      )
      match decision {
        NativeSubmit => ()
        RenderLocalFault(fault, respond_to_agent~) => {
          prevent_default()
          let fault_str = fault.to_json().stringify()
          render_fault(fault_str)
          if respond_to_agent {
            finish_agent(false, fault_str)
          }
          on_result(Err(fault))
        }
        InterceptFetch(verb~, url~, headers~, body~, respond_to_agent~) => {
          prevent_default()
          fetcher.fetch_json(verb, url, headers, body, fn(res) {
            match
              decode_server_response(
                spec.name,
                expected_status,
                spec.output,
                spec.effect,
                res,
              ) {
              Ok(out_val) => {
                render_fault("")
                if respond_to_agent {
                  finish_agent(true, spec.output.encode(out_val).stringify())
                }
                on_result(Ok(out_val))
              }
              Err(fault) => {
                let fault_str = fault.to_json().stringify()
                render_fault(fault_str)
                if respond_to_agent {
                  finish_agent(false, fault_str)
                }
                on_result(Err(fault))
              }
            }
          })
        }
      }
    },
    fn(remove_listener) { attach_res.val = Ok(remove_listener) },
    fn(err_msg) { attach_res.val = Err(err_msg) },
  )

  match attach_res.val {
    Err(msg) => {
      if reserved_name is Some(n) {
        registry.release_declarative_name(n)
      }
      Err(msg)
    }
    Ok(remove_listener) =>
      Ok(registry.track_declarative_handle(reserved_name, remove_listener))
  }
}
