///|
async test "M18 discovery privacy accepts public operations without HTTP or MCP bindings" {
  let app : @wb.App[Unit] = @wb.App::new()
  let hidden = f6_spec("hidden", @wb.empty_object(), ())
  app.add(@wb.bind(hidden, @wb.Policy::require_scopes(["read"]), (_, _) => ()))

  let operations = [
    ("internal", None),
    ("web_only", Some(@wb.WebMcpBind::named("web_only"))),
  ]
  for (name, webmcp) in operations {
    let spec : @wb.OpSpec[Unit, Unit, @wb.PolicyError] = @wb.OpSpec::new(
      name~,
      summary="Read status",
      effect=ReadOnly,
      input=@wb.empty_object(),
      output=@wb.empty_object(),
      webmcp?,
      input_samples=[()],
      output_samples=[()],
    )
    app.add(@wb.bind(spec, @wb.Policy::public_unit(), (_, _) => ()))
  }

  let harness = @tk.TestHarness::new(app)
  assert_eq(harness.verify(), [])
  assert_true(
    @tk.check_discovery_privacy(
      harness,
      (),
      hidden_name="hidden",
      public_name="typo",
    )
    is Some(PrivacyLeak(_)),
  )
  let results : Array[@tk.ConformanceFailure?] = []
  for (public_name, _) in operations {
    results.push(
      @tk.check_discovery_privacy(
        harness,
        (),
        hidden_name="hidden",
        public_name~,
      ),
    )
  }
  assert_eq(results, [None, None])
}
