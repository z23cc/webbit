# z23cc/webbit_browser

Experimental W3C WebMCP (`document.modelContext` / `navigator.modelContext`) and
progressive-enhancement browser bridge for `z23cc/webbit`.

> **Experimental `0.x` module**: Extracted out of `z23cc/webbit` in `0.3.0` so
> the core framework stays 100% free of `extern "js"` and platform exceptions
> while W3C WebMCP evolves independently.

## Usage

Import `"z23cc/webbit_browser@0.1.0"` alongside `"z23cc/webbit@0.3.0"` in a
browser module (`supported_targets = "+js"`):

```text
import {
  "z23cc/webbit_browser" @browser,
}
```

- **Multi-target core (`native` / `js` / `wasm-gc`)**: `ModelContextHost`,
  `FetchHost`, `ToolDescriptor`, `ToolHandle`, `WebMcpRegistry`,
  `build_op_http_request`, `decide_form_submit`, `parse_fault_json`.
- **JS-only DOM adapter (`--target js`, `dom_js.mbt`)**:
  - `BrowserModelContextHost::new()`
  - `BrowserFetchHost::new()`
  - `attach_declarative_form(registry, selector, spec, fetch_host)`

## License

Apache-2.0. See `LICENSE` in this module.
