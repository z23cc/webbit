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
) -> Unit =
  #| (descriptorJson, run, onOk, onErr) => {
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
  #|           run(payload, (ok, jsonText) => {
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
  #|           });
  #|         }),
  #|     };
  #|     const ret = ctx.registerTool(tool, { signal: controller.signal });
  #|     if (ret && typeof ret.catch === "function") {
  #|       ret.catch(() => {});
  #|     }
  #|     onOk(() => {
  #|       try {
  #|         controller.abort();
  #|       } catch (_e) {}
  #|     });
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
  #|   try {
  #|     if (
  #|       typeof url !== "string" ||
  #|       !url.startsWith("/") ||
  #|       url.startsWith("//") ||
  #|       url.startsWith("/\\")
  #|     ) {
  #|       onErr("BrowserFetchHost only permits same-origin relative URLs starting with '/'");
  #|       return;
  #|     }
  #|     const g = typeof globalThis !== "undefined" ? globalThis : null;
  #|     if (!g || typeof g.fetch !== "function") {
  #|       onErr("globalThis.fetch is unavailable");
  #|       return;
  #|     }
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
  #|     const init = {
  #|       method: verb,
  #|       credentials: "same-origin",
  #|       headers,
  #|     };
  #|     if (hasBody) {
  #|       init.body = bodyJson;
  #|     }
  #|     Promise.resolve(g.fetch(url, init))
  #|       .then((resp) =>
  #|         resp.text().then((text) => {
  #|           const status = resp.status | 0;
  #|           if (status === 204 || !text || text.trim() === "") {
  #|             onOk(status, false, "");
  #|             return;
  #|           }
  #|           try {
  #|             JSON.parse(text);
  #|             onOk(status, true, text);
  #|           } catch (_e) {
  #|             onOk(status, false, "");
  #|           }
  #|         }),
  #|       )
  #|       .catch((err) => {
  #|         onErr(err && err.message ? String(err.message) : String(err));
  #|       });
  #|   } catch (err) {
  #|     onErr(err && err.message ? String(err.message) : String(err));
  #|   }
  #| }

///|
extern "js" fn js_attach_form_submit(
  selector : String,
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
  #| (selector, onSubmit, onOk, onErr) => {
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
  #|     const renderAlert = (text) => {
  #|       if (typeof form.querySelector !== "function") return;
  #|       const alertEl = form.querySelector(".webbit-form-alert");
  #|       if (alertEl) {
  #|         alertEl.textContent = text;
  #|       }
  #|     };
  #|     const listener = (event) => {
  #|       const pairs = [];
  #|       if (typeof g.FormData === "function") {
  #|         try {
  #|           const fd = new g.FormData(form);
  #|           for (const entry of fd.entries()) {
  #|             if (typeof entry[1] === "string") {
  #|               pairs.push([String(entry[0]), entry[1]]);
  #|             }
  #|           }
  #|         } catch (_e) {}
  #|       } else if (Array.isArray(form.__webbitFields)) {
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
  #|         let parsed = null;
  #|         try {
  #|           parsed = JSON.parse(jsonText);
  #|         } catch (_e) {
  #|           parsed = { raw: jsonText };
  #|         }
  #|         if (ok) {
  #|           resolveAgent(parsed);
  #|         } else {
  #|           resolveAgent({ isError: true, fault: parsed });
  #|         }
  #|         resolveAgent = null;
  #|       };
  #|       onSubmit(JSON.stringify(pairs), agentInvoked, prevent, finish, renderAlert);
  #|     };
  #|     form.addEventListener("submit", listener);
  #|     onOk(() => {
  #|       try {
  #|         if (typeof form.removeEventListener === "function") {
  #|           form.removeEventListener("submit", listener);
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
pub struct BrowserModelContextHost {}

///|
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
) {
  let result : Ref[Result[() -> Unit, String]] = {
    val: Err("WebMCP registration did not complete synchronously"),
  }
  js_register_webmcp_tool(
    descriptor.to_webmcp_json().stringify(),
    fn(raw_json_str, js_done) {
      let parsed_args = try @json.parse(raw_json_str) catch {
        _ => {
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
      } noraise {
        v => v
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
  )
  result.val
}

///|
/// Production browser `FetchHost` enforcing same-origin relative URLs and
/// `credentials: "same-origin"`.
pub struct BrowserFetchHost {}

///|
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
      let parsed : Json? = try @json.parse(text) catch {
        _ => None
      } noraise {
        v => Some(v)
      }
      on_done(Ok((status, parsed)))
    },
    fn(err_msg) { on_done(Err(err_msg)) },
  )
}

///|
fn parse_form_pairs_json(raw : String) -> Array[(String, String)] {
  let parsed = try @json.parse(raw) catch {
    _ => return []
  } noraise {
    v => v
  }
  guard parsed is Array(items) else { return [] }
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
/// If `spec.webmcp` is `Some(wm)`, reserves its declarative tool name in `registry`
/// so imperative tools in the same document cannot collide with it, and releases
/// the reservation on `handle.dispose()`.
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
  on_result~ : (Result[O, @spec.Fault]) -> Unit = _ => (),
) -> Result[ToolHandle, String] {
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

  let attach_res : Ref[Result[() -> Unit, String]] = {
    val: Err("form submit listener attachment did not complete synchronously"),
  }
  js_attach_form_submit(
    selector,
    fn(pairs_json, agent_invoked, prevent_default, finish_agent, render_alert) {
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
      )
      match decision {
        NativeSubmit => ()
        RenderLocalFault(fault, respond_to_agent~) => {
          prevent_default()
          render_alert(fault.message)
          on_result(Err(fault))
          if respond_to_agent {
            finish_agent(false, fault.to_json().stringify())
          }
        }
        InterceptFetch(verb~, url~, headers~, body~, respond_to_agent~) => {
          prevent_default()
          fetcher.fetch_json(verb, url, headers, body, fn(res) {
            match res {
              Err(net_msg) => {
                let f = @spec.Fault::transient(
                  code="browser.network_error",
                  message=net_msg,
                )
                render_alert(f.message)
                on_result(Err(f))
                if respond_to_agent {
                  finish_agent(false, f.to_json().stringify())
                }
              }
              Ok((status, body_opt)) =>
                if status >= 200 && status < 300 {
                  let target = if status == 204 {
                    Json::object(Map([]))
                  } else {
                    match body_opt {
                      Some(j) => j
                      None => {
                        let f = @spec.Fault::internal(
                          "expected JSON response body for HTTP \{status}",
                          code="browser.invalid_response",
                        )
                        render_alert(f.message)
                        on_result(Err(f))
                        if respond_to_agent {
                          finish_agent(false, f.to_json().stringify())
                        }
                        return
                      }
                    }
                  }
                  match spec.output.decode(target) {
                    Ok(out_val) => {
                      render_alert("")
                      on_result(Ok(out_val))
                      if respond_to_agent {
                        finish_agent(
                          true,
                          spec.output.encode(out_val).stringify(),
                        )
                      }
                    }
                    Err(_) => {
                      let f = @spec.Fault::internal(
                        "server response did not match output schema for '\{spec.name}'",
                        code="browser.output_decode",
                      )
                      render_alert(f.message)
                      on_result(Err(f))
                      if respond_to_agent {
                        finish_agent(false, f.to_json().stringify())
                      }
                    }
                  }
                } else {
                  let f = parse_fault_json(status, body_opt)
                  render_alert(f.message)
                  on_result(Err(f))
                  if respond_to_agent {
                    finish_agent(false, f.to_json().stringify())
                  }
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
      Ok({
        disposed: { val: false, },
        dispose_fn: fn() {
          remove_listener()
          if reserved_name is Some(n) {
            registry.release_declarative_name(n)
          }
        },
      })
  }
}
