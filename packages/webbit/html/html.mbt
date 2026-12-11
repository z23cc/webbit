///|
/// Opaque XSS-safe HTML fragment. Text nodes and attribute values are always
/// escaped; `el(...)` validates tag/attribute names, blocks inline `on*` event
/// handlers, and enforces an allowlist on URL attributes (`href`/`action`/`src`/etc.).
pub struct Html {
  priv chunks : Array[String]
}

///|
/// Render an `Html` value into a UTF-8 HTML string.
pub fn Html::render(self : Html) -> String {
  let sb = StringBuilder()
  for chunk in self.chunks {
    sb.write_string(chunk)
  }
  sb.to_string()
}

///|
/// Escape HTML special characters (`&`, `<`, `>`, `"`, `'`).
pub fn escape_html(s : String) -> String {
  let sb = StringBuilder()
  for ch in s {
    match ch {
      '&' => sb.write_string("&amp;")
      '<' => sb.write_string("&lt;")
      '>' => sb.write_string("&gt;")
      '"' => sb.write_string("&quot;")
      '\'' => sb.write_string("&#39;")
      _ => sb.write_char(ch)
    }
  }
  sb.to_string()
}

///|
/// Verify a URL is safe for `href`, `action`, `src`, or `formaction`:
/// allows relative paths starting with `/` (rejecting protocol-relative `//`
/// and `/\`), same-page `#...` anchors, or explicit `http://` / `https://` URLs.
/// Rejects `javascript:`, `data:`, `vbscript:`, control characters, and
/// leading/trailing whitespace.
pub fn is_safe_url(url : String) -> Bool {
  if url.length() == 0 {
    return false
  }
  if url.trim().to_owned() != url {
    return false
  }
  for ch in url {
    let code = ch.to_int()
    if code < 0x20 || code == 0x7f {
      return false
    }
  }
  if url.has_prefix("#") {
    return true
  }
  if url.has_prefix("/") {
    return !url.has_prefix("//") && !url.has_prefix("/\\")
  }
  let lower = url.to_lower()
  if lower.has_prefix("http://") {
    return url.length() > 7
  }
  if lower.has_prefix("https://") {
    return url.length() > 8
  }
  false
}

///|
fn is_ascii_alpha(ch : Char) -> Bool {
  (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
}

///|
fn is_ascii_alnum(ch : Char) -> Bool {
  is_ascii_alpha(ch) || (ch >= '0' && ch <= '9')
}

///|
fn is_valid_tag_name(tag : String) -> Bool {
  let chars = tag.to_array()
  if chars.length() == 0 || !is_ascii_alpha(chars[0]) {
    return false
  }
  for i = 1; i < chars.length(); i = i + 1 {
    let ch = chars[i]
    if !is_ascii_alnum(ch) && ch != '-' {
      return false
    }
  }
  true
}

///|
fn is_valid_attr_name(name : String) -> Bool {
  let chars = name.to_array()
  if chars.length() == 0 || !is_ascii_alpha(chars[0]) {
    return false
  }
  for i = 1; i < chars.length(); i = i + 1 {
    let ch = chars[i]
    if !is_ascii_alnum(ch) && ch != '-' && ch != '_' && ch != ':' {
      return false
    }
  }
  true
}

///|
fn is_void_element(tag_lower : String) -> Bool {
  match tag_lower {
    "area"
    | "base"
    | "br"
    | "col"
    | "embed"
    | "hr"
    | "img"
    | "input"
    | "link"
    | "meta"
    | "param"
    | "source"
    | "track"
    | "wbr" => true
    _ => false
  }
}

///|
fn is_url_attr(attr_lower : String) -> Bool {
  match attr_lower {
    "href" | "action" | "src" | "formaction" | "poster" | "cite" | "data" =>
      true
    _ => false
  }
}

///|
fn is_boolean_attr(attr_lower : String) -> Bool {
  match attr_lower {
    "required"
    | "selected"
    | "checked"
    | "disabled"
    | "readonly"
    | "multiple"
    | "hidden"
    | "novalidate"
    | "toolautosubmit" => true
    _ => false
  }
}

///|
/// Create an escaped text node.
pub fn text(s : String) -> Html {
  { chunks: [escape_html(s)], }
}

///|
/// Concatenate multiple `Html` nodes without adding a wrapper element.
pub fn fragment(children : Array[Html]) -> Html {
  let chunks : Array[String] = []
  for child in children {
    for c in child.chunks {
      chunks.push(c)
    }
  }
  { chunks, }
}

///|
/// Explicit escape hatch for pre-sanitized / static trusted HTML (such as
/// `<!DOCTYPE html>`). Never pass untrusted user input here.
pub fn raw_trusted(html : String) -> Html {
  { chunks: [html], }
}

///|
/// Create an HTML element with validated tag/attribute names, automatic text &
/// attribute escaping, URL-attribute allowlist (`href`/`action`/`src`/etc.),
/// and automatic blocking of inline `on*` event handler attributes.
pub fn el(
  tag : String,
  attrs~ : Array[(String, String)] = [],
  children~ : Array[Html] = [],
) -> Html {
  if !is_valid_tag_name(tag) {
    return { chunks: [], }
  }
  let tag_lower = tag.to_lower()
  let sb = StringBuilder()
  sb.write_char('<')
  sb.write_string(tag_lower)
  for pair in attrs {
    if !is_valid_attr_name(pair.0) {
      continue
    }
    let attr_lower = pair.0.to_lower()
    if attr_lower.has_prefix("on") {
      continue
    }
    if is_boolean_attr(attr_lower) && pair.1 == "" {
      sb.write_char(' ')
      sb.write_string(attr_lower)
      continue
    }
    let val = if is_url_attr(attr_lower) && !is_safe_url(pair.1) {
      "#"
    } else {
      pair.1
    }
    sb.write_char(' ')
    sb.write_string(attr_lower)
    sb.write_string("=\"")
    sb.write_string(escape_html(val))
    sb.write_char('"')
  }
  sb.write_char('>')
  if is_void_element(tag_lower) {
    return { chunks: [sb.to_string()], }
  }
  let chunks : Array[String] = [sb.to_string()]
  for child in children {
    for c in child.chunks {
      chunks.push(c)
    }
  }
  chunks.push("</\{tag_lower}>")
  { chunks, }
}
