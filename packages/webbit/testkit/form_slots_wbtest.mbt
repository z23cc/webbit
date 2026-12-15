///|
test "WebMCP form contract requires skipped fields to have no control" {
  let spec : @spec.OpSpec[String, Unit, Unit] = @spec.OpSpec::new(
    name="slot_example",
    summary="Edit a field",
    effect=ReadOnly,
    input=@schema.object(b => {
      let field = b.req("revision", @schema.string(), x => x)
      r => r.get(field)
    }),
    output=@schema.empty_object(),
    webmcp=@spec.WebMcpBind::default(),
  )
  let form = "<form action=\"/edit\" data-webbit-op=\"slot_example\" toolname=\"slot_example\" tooldescription=\"Edit a field\">"
  let skip_fields = Set(["revision"])
  assert_eq(
    check_webmcp_form_contract(
      form + "</form>",
      spec,
      action="/edit",
      skip_fields~,
    ),
    [],
  )
  assert_eq(
    check_webmcp_form_contract(
      form + "<input type=\"hidden\" name=\"revision\" value=\"1\"></form>",
      spec,
      action="/edit",
      skip_fields~,
    ),
    ["hidden field 'revision' must not be rendered as a form control"],
  )

  assert_eq(
    check_webmcp_form_contract(
      form + "<button name=\"revision\" value=\"1\">Save</button></form>",
      spec,
      action="/edit",
      skip_fields~,
    ),
    ["hidden field 'revision' must not be rendered as a form control"],
  )
}

///|
test "WebMCP form contract rejects path parameters on named buttons" {
  let spec : @spec.OpSpec[String, Unit, Unit] = @spec.OpSpec::new(
    name="edit_item",
    summary="Edit an item",
    effect=Mutating,
    input=@schema.object(b => {
      let field = b.req("id", @schema.string(), x => x)
      r => r.get(field)
    }),
    output=@schema.empty_object(),
    http=@spec.HttpBind::new(Post, "/items/{id}"),
    webmcp=@spec.WebMcpBind::default(),
  )
  let html = "<form action=\"/items/example\" data-webbit-op=\"edit_item\" toolname=\"edit_item\" tooldescription=\"Edit an item\"><button name=\"id\" value=\"other\">Save</button></form>"
  assert_eq(check_webmcp_form_contract(html, spec, action="/items/example"), [
    "path parameter 'id' must not be rendered as a form control",
  ])
}
