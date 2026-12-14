///|
/// Machine-readable execution trace emitted for every invocation (redacted).
#derive(Debug, Eq)
pub struct TraceEvent {
  op_name : String
  tenant : String?
  subject : String?
  redacted_input : Json?
  succeeded : Bool
  replayed : Bool
  fault_code : String?
  cause_code : String?
}

///|
/// Construct a `TraceEvent` recording an operation invocation outcome.
/// `cause_code` preserves the handler fault code if claim release also fails.
pub fn TraceEvent::new(
  op_name~ : String,
  tenant? : String,
  subject? : String,
  redacted_input? : Json,
  succeeded~ : Bool,
  replayed~ : Bool = false,
  fault_code? : String,
  cause_code? : String,
) -> TraceEvent {
  {
    op_name,
    tenant,
    subject,
    redacted_input,
    succeeded,
    replayed,
    fault_code,
    cause_code,
  }
}

///|
/// Sink interface receiving redacted `TraceEvent` records after every invocation.
pub(open) trait TraceSink {
  fn emit(Self, TraceEvent) -> Unit
}

///|
/// In-memory `TraceSink` capturing emitted `TraceEvent` records for tests and inspection.
pub struct MemoryTraceSink {
  events : Array[TraceEvent]
}

///|
/// Create an empty `MemoryTraceSink`.
pub fn MemoryTraceSink::new() -> MemoryTraceSink {
  { events: [], }
}

///|
pub impl TraceSink for MemoryTraceSink with fn emit(self, event) {
  self.events.push(event)
}

///|
fn emit_trace(sink : &TraceSink?, event : TraceEvent) -> Unit {
  if sink is Some(s) {
    s.emit(event)
  }
}
