///|
/// Machine-readable execution trace emitted for every invocation (redacted).
#derive(Debug, Eq)
pub struct TraceEvent {
  op_name : String
  subject : String?
  redacted_input : Json?
  succeeded : Bool
  replayed : Bool
  fault_code : String?
}

///|
pub(open) trait TraceSink {
  fn emit(Self, TraceEvent) -> Unit
}

///|
pub struct MemoryTraceSink {
  events : Array[TraceEvent]
}

///|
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
