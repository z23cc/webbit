///|
#derive(Debug, Eq)
pub(all) struct BookInput {
  id : String
}

///|
#derive(Debug, Eq)
pub(all) struct Book {
  title : String
}

///|
#derive(Debug, Eq)
pub(all) suberror CatalogError {
  BookNotFound
}

///|
pub impl @wb.IntoFault for CatalogError with fn fault(self) {
  match self {
    BookNotFound =>
      @wb.Fault::not_found(
        code="catalog.book_not_found",
        message="Book not found",
        hint="Check the book ID and try again",
      )
  }
}

///|
pub fn get_book_spec() -> @wb.OpSpec[BookInput, Book, CatalogError] {
  @wb.OpSpec::new(
    name="catalog_get_book",
    summary="Get a book by ID",
    effect=ReadOnly,
    idempotent=true,
    input=@wb.record(id => BookInput::{ id, }, b => {
      b.req("id", @wb.string(min_len=1), v => v.id)
    }),
    output=@wb.record(title => Book::{ title, }, b => {
      b.req("title", @wb.string(min_len=1), v => v.title)
    }),
    http=@wb.HttpBind::new(Get, "/books/{id}"),
    mcp=@wb.McpBind::default(),
    webmcp=@wb.WebMcpBind::default(),
    input_samples=[{ id: "field-guide", }],
    output_samples=[{ title: "Field Guide", }],
    error_samples=[BookNotFound],
  )
}
