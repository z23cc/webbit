///|
fn main {
  let host = @browser.BrowserModelContextHost::new()
  let registry = @browser.WebMcpRegistry::new(
    host as &@browser.ModelContextHost,
  )
  if registry.is_available() {
    let fetcher = @browser.BrowserFetchHost::new()
    let _ = registry.register_server_tool(
      @api.get_book_spec(),
      fetcher as &@browser.FetchHost,
      csrf_token=() => None,
    )
  }
}
