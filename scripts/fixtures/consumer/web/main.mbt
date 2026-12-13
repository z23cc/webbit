///|
extern "js" fn has_form(selector : String) -> Bool =
  #| selector => !!globalThis.document?.querySelector(selector)

///|
fn main {
  let host = @browser.BrowserModelContextHost::new()
  let registry = @browser.WebMcpRegistry::new(
    host as &@browser.ModelContextHost,
  )
  let spec = @api.get_book_spec()
  let selector = "form[data-webbit-op='\{spec.name}']"
  let fetch_host = @browser.BrowserFetchHost::new() as &@browser.FetchHost
  if has_form(selector) {
    let _ = @browser.attach_declarative_form(
      registry, selector, spec, fetch_host,
    )
  } else if registry.is_available() {
    let _ = registry.register_server_tool(spec, fetch_host, csrf_token=() => {
      None
    })
  }
}
