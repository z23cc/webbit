// Turn a `Contract IR` document into one strict, dependency-free TypeScript
// module.
//
// Two rules shape everything here:
//  1. Never emit `any`, and never fall back to `unknown` for a schema this
//     generator does not understand. A silent `unknown` would hand a client a
//     type that compiles against a backend it no longer matches, which is the
//     exact drift the IR exists to catch. Unknown input fails the run.
//  2. Key every lookup by the operation's wire name as a string literal, so no
//     identifier sanitizing can ever collide two operations into one entry.

import {
  IrError,
  KNOWN_SCHEMA_KEYWORDS,
  isJsonObject,
  type ContractIr,
  type JsonObject,
  type JsonValue,
  type OperationIr,
} from "./ir.ts";

const MAX_SCHEMA_DEPTH = 32;

function asObject(value: JsonValue | undefined, where: string): JsonObject {
  if (!isJsonObject(value)) {
    throw new IrError(`${where}: expected a JSON Schema object`);
  }
  return value;
}

function rejectUnknownKeywords(schema: JsonObject, where: string): void {
  for (const keyword of Object.keys(schema)) {
    if (!KNOWN_SCHEMA_KEYWORDS.has(keyword)) {
      throw new IrError(
        `${where}: unsupported JSON Schema keyword ${JSON.stringify(keyword)}. ` +
          `Teach webbit-tsgen how to project it instead of widening the generated type.`,
      );
    }
  }
}

/**
 * One decision about what a schema node is, shared by both walkers.
 *
 * `tsType` and `collectPointers` have now disagreed about a schema three times
 * (an unconstrained map, a nullable-wrapped secret, a non-nullable `anyOf`).
 * Each was the same defect: two walkers judging one node independently. Every
 * rejection and every shape decision lives here, so a node either classifies
 * once for both of them or fails the run.
 */
type SchemaKind =
  | { readonly kind: "scalar"; readonly ts: string }
  | { readonly kind: "enum"; readonly ts: string }
  | { readonly kind: "nullable"; readonly inner: JsonObject }
  | { readonly kind: "array"; readonly items: JsonValue }
  | {
      readonly kind: "object";
      readonly props: JsonObject;
      readonly required: ReadonlySet<string>;
    }
  | { readonly kind: "map"; readonly value: JsonValue };

/** True for a node that addresses a single value rather than a subtree. */
function isLeafKind(kind: SchemaKind): boolean {
  return kind.kind === "scalar" || kind.kind === "enum";
}

function classify(node: JsonValue | undefined, where: string): SchemaKind {
  const schema = asObject(node, where);
  rejectUnknownKeywords(schema, where);

  const inner = nullableBranch(schema);
  if (inner !== null) return { kind: "nullable", inner };

  // Only `@wb.nullable(T)` emits `anyOf` (see `schema/primitives.mbt`). Any
  // other union would have to be projected as a TypeScript union, and a union
  // has no single pointer set: one branch could mark a location secret while
  // another leaves it readable, which is exactly how a `writeOnly` field used
  // to reach `ReadablePointer`. Reject it like `$ref`.
  if (Array.isArray(schema["anyOf"])) {
    throw new IrError(
      `${where}: only a nullable(T) "anyOf" is supported, not an arbitrary union. ` +
        `Declare one concrete schema so the generated type and its pointers agree.`,
    );
  }

  const enumValues = schema["enum"];
  if (Array.isArray(enumValues)) {
    if (enumValues.length === 0) {
      throw new IrError(`${where}.enum: must list at least one value`);
    }
    const members = enumValues.map((value, index) =>
      literalOf(value, `${where}.enum[${index}]`),
    );
    return { kind: "enum", ts: [...new Set(members)].join(" | ") };
  }

  const type = schema["type"];
  if (typeof type !== "string") {
    throw new IrError(`${where}: expected a string "type"`);
  }
  switch (type) {
    case "string":
      return { kind: "scalar", ts: "string" };
    case "integer":
    case "number":
      return { kind: "scalar", ts: "number" };
    case "boolean":
      return { kind: "scalar", ts: "boolean" };
    case "null":
      return { kind: "scalar", ts: "null" };
    case "array": {
      const items = schema["items"];
      if (items === undefined) {
        throw new IrError(`${where}: an array schema must declare "items"`);
      }
      return { kind: "array", items };
    }
    case "object": {
      const properties = schema["properties"];
      const additional = schema["additionalProperties"];
      // `@wb.map(...)` always declares a value schema and never declares
      // `properties`. Anything else is a hand-written IR describing an object
      // that is partly closed and partly open, which no single TypeScript type
      // models: the old code silently kept `properties` and dropped the rest.
      if (properties !== undefined && additional !== undefined && additional !== false) {
        throw new IrError(
          `${where}: declares both "properties" and an open "additionalProperties". ` +
            `Close the object with "additionalProperties": false or declare a map alone.`,
        );
      }
      if (properties !== undefined) {
        const props = asObject(properties, `${where}.properties`);
        const requiredRaw = schema["required"];
        const required = new Set<string>(
          Array.isArray(requiredRaw)
            ? requiredRaw.filter((key): key is string => typeof key === "string")
            : [],
        );
        return { kind: "object", props, required };
      }
      if (additional === true) {
        // Widening this to "any JSON" would also leave its pointers unknowable,
        // which is the one place the generated type and the pointer unions
        // could disagree.
        throw new IrError(
          `${where}: "additionalProperties": true declares an unconstrained map. ` +
            `Declare a value schema so the generated type and its pointers agree.`,
        );
      }
      if (additional !== undefined && additional !== false) {
        return { kind: "map", value: additional };
      }
      return { kind: "object", props: {}, required: new Set() };
    }
    default:
      throw new IrError(`${where}: unsupported JSON Schema type ${JSON.stringify(type)}`);
  }
}

/** The non-null branch of a `nullable(T)` wrapper, or `null` when not one. */
function nullableBranch(schema: JsonObject): JsonObject | null {
  const anyOf = schema["anyOf"];
  if (!Array.isArray(anyOf)) return null;
  const nonNull = anyOf.filter(
    (branch) =>
      !(
        branch !== null &&
        typeof branch === "object" &&
        !Array.isArray(branch) &&
        branch["type"] === "null"
      ),
  );
  if (nonNull.length !== 1 || nonNull.length === anyOf.length) return null;
  const only = nonNull[0];
  if (only === null || typeof only !== "object" || Array.isArray(only)) {
    return null;
  }
  return only;
}

function literalOf(value: JsonValue, where: string): string {
  switch (typeof value) {
    case "string":
      return JSON.stringify(value);
    case "number":
      return Number.isFinite(value) ? String(value) : "number";
    case "boolean":
      return String(value);
    default:
      throw new IrError(`${where}: enum values must be scalars`);
  }
}

function isIdentifierKey(key: string): boolean {
  return /^[A-Za-z_$][A-Za-z0-9_$]*$/.test(key);
}

function indentBy(text: string, pad: string): string {
  return text
    .split("\n")
    .map((line) => (line === "" ? line : pad + line))
    .join("\n");
}

/** Render a schema node as a TypeScript type. */
export function tsType(
  node: JsonValue | undefined,
  where: string,
  depth = 0,
): string {
  if (depth > MAX_SCHEMA_DEPTH) {
    throw new IrError(`${where}: schema nests deeper than ${MAX_SCHEMA_DEPTH} levels`);
  }
  const classified = classify(node, where);
  switch (classified.kind) {
    case "scalar":
    case "enum":
      return classified.ts;
    case "nullable": {
      const inner = tsType(classified.inner, `${where}.anyOf`, depth + 1);
      return `${inner} | null`;
    }
    case "array": {
      // Always `ReadonlyArray<T>`, never `readonly T[]`: the prefix form does
      // not nest, so `array(array(string))` produced the syntax error
      // `readonly readonly string[][]`.
      const element = tsType(classified.items, `${where}.items`, depth + 1);
      return `ReadonlyArray<${element}>`;
    }
    case "object": {
      const keys = Object.keys(classified.props);
      if (keys.length === 0) {
        // A closed object with no declared property accepts nothing at all.
        return "Readonly<Record<string, never>>";
      }
      const lines = keys.map((key) => {
        const member = tsType(
          classified.props[key],
          `${where}.properties.${key}`,
          depth + 1,
        );
        const name = isIdentifierKey(key) ? key : JSON.stringify(key);
        const optional = classified.required.has(key) ? "" : "?";
        return `  readonly ${name}${optional}: ${member};`;
      });
      return `{\n${lines.join("\n")}\n}`;
    }
    case "map": {
      const value = tsType(
        classified.value,
        `${where}.additionalProperties`,
        depth + 1,
      );
      return `{ readonly [key: string]: ${value} }`;
    }
  }
}

type PointerSegment =
  | { readonly kind: "literal"; readonly token: string }
  | { readonly kind: "index" }
  | { readonly kind: "key" };

function escapePointerToken(token: string): string {
  return token.replaceAll("~", "~0").replaceAll("/", "~1");
}

/** Render accumulated segments as a string-literal or template-literal type. */
function pointerType(segments: readonly PointerSegment[]): string {
  if (segments.every((segment) => segment.kind === "literal")) {
    const path = segments
      .map((segment) => escapePointerToken((segment as { token: string }).token))
      .map((token) => `/${token}`)
      .join("");
    return JSON.stringify(path);
  }
  const body = segments
    .map((segment) => {
      switch (segment.kind) {
        case "literal":
          return `/${templateChunk(escapePointerToken(segment.token))}`;
        case "index":
          return "/${number}";
        case "key":
          return "/${string}";
      }
    })
    .join("");
  return `\`${body}\``;
}

/**
 * Pointers are keyed by the TypeScript type that renders them and carry the
 * segments they came from. Comparing rendered text cannot decide whether two
 * pointers overlap: a wildcard pattern renders as a backtick template while an
 * all-literal pointer renders as a quoted string, and a literal `${` is escaped
 * inside the template. The segments are the only faithful view.
 */
interface PointerSets {
  readonly readable: Map<string, readonly PointerSegment[]>;
  readonly writeOnly: Map<string, readonly PointerSegment[]>;
}

/**
 * Mirror of `@schema.json_contains_write_only`, so the generator and the
 * MoonBit kernel agree on which locations a caller can read back.
 */
function containsWriteOnly(node: JsonValue | undefined): boolean {
  if (Array.isArray(node)) return node.some(containsWriteOnly);
  if (!isJsonObject(node)) return false;
  if (node["writeOnly"] === true) return true;
  return Object.values(node).some(containsWriteOnly);
}

/**
 * Collect every RFC 6901 pointer the schema can address, split by whether the
 * value can ever be read back.
 *
 * A location is readable only when no `writeOnly` sits anywhere on its path
 * *or* anywhere in its subtree. Both halves matter:
 *
 *  - A `.secret()` root object makes every pointer below it write-only.
 *  - `@wb.nullable(secret)` emits `anyOf: [{.., writeOnly: true}, null]` with
 *    no marker on the wrapper, and an object or array holding a secret field
 *    cannot be echoed back whole either. Judging those by the wrapper alone
 *    would put a redacted value in `ReadablePointer`.
 */
function collectPointers(
  node: JsonValue | undefined,
  where: string,
  segments: readonly PointerSegment[],
  onSecretPath: boolean,
  into: PointerSets,
  depth = 0,
): void {
  if (depth > MAX_SCHEMA_DEPTH) {
    throw new IrError(`${where}: schema nests deeper than ${MAX_SCHEMA_DEPTH} levels`);
  }
  const schema = asObject(node, where);
  const classified = classify(schema, where);
  const secretHere = onSecretPath || schema["writeOnly"] === true;

  // A `${string}` key segment matches a string *containing* `/`, so one such
  // pattern stands in for any number of segments. Emitting an intermediate
  // pointer under a wildcard would therefore admit paths the schema never
  // declares, and -- when a secret sits deeper -- would admit the secret too:
  // `/records/${string}/label` accepts `"/records/x/inner/label"`. Under a
  // wildcard, publish leaves only.
  const underWildcard = segments.some((segment) => segment.kind === "key");
  if (segments.length > 0 && (!underWildcard || isLeafKind(classified))) {
    const readable = !secretHere && !containsWriteOnly(schema);
    (readable ? into.readable : into.writeOnly).set(pointerType(segments), segments);
  }

  switch (classified.kind) {
    case "scalar":
    case "enum":
      return;
    case "nullable":
      // A nullable wrapper addresses the same location as its inner schema.
      collectPointers(
        classified.inner,
        `${where}.anyOf`,
        segments,
        secretHere,
        into,
        depth + 1,
      );
      return;
    case "array":
      collectPointers(
        classified.items,
        `${where}.items`,
        [...segments, { kind: "index" }],
        secretHere,
        into,
        depth + 1,
      );
      return;
    case "object":
      for (const key of Object.keys(classified.props)) {
        collectPointers(
          classified.props[key],
          `${where}.properties.${key}`,
          [...segments, { kind: "literal", token: key }],
          secretHere,
          into,
          depth + 1,
        );
      }
      return;
    case "map": {
      const keyed = [...segments, { kind: "key" } as const];
      // Once any part of a map's value is secret, the wildcard cannot separate
      // the secret from its readable siblings, because the one pattern that
      // would address them shares a prefix with the secret's. Publish the whole
      // keyed location as write-only and stop, which is conservative: a caller
      // can still address the value, and nothing inside it is ever called
      // readable.
      if (secretHere || containsWriteOnly(classified.value)) {
        into.writeOnly.set(pointerType(keyed), keyed);
        return;
      }
      collectPointers(
        classified.value,
        `${where}.additionalProperties`,
        keyed,
        secretHere,
        into,
        depth + 1,
      );
      return;
    }
  }
}

/** Whether one concrete (non-`key`) segment can match another. */
function segmentsAgree(a: PointerSegment, b: PointerSegment): boolean {
  if (a.kind === "literal" && b.kind === "literal") return a.token === b.token;
  if (a.kind === "index" && b.kind === "index") return true;
  // `${number}` against a literal matches only a literal that is itself digits.
  if (a.kind === "literal") return /^[0-9]+$/.test(a.token);
  if (b.kind === "literal") return /^[0-9]+$/.test(b.token);
  return false;
}

/**
 * Whether some pointer string matches both patterns.
 *
 * `key` renders as `${string}`, which matches a string containing `/`, so it
 * absorbs one *or more* segments; `index` renders as `${number}` and matches
 * exactly one. That makes this ordinary wildcard matching rather than a
 * position-by-position comparison, which would miss an overlap between
 * patterns of different lengths.
 */
function patternsOverlap(
  a: readonly PointerSegment[],
  b: readonly PointerSegment[],
  i = 0,
  j = 0,
): boolean {
  if (i === a.length && j === b.length) return true;
  if (i === a.length || j === b.length) return false;
  const sa = a[i]!;
  const sb = b[j]!;
  if (sa.kind === "key" || sb.kind === "key") {
    return (
      // each wildcard absorbs this segment and both advance
      patternsOverlap(a, b, i + 1, j + 1) ||
      // or one keeps absorbing further segments
      (sa.kind === "key" && patternsOverlap(a, b, i, j + 1)) ||
      (sb.kind === "key" && patternsOverlap(a, b, i + 1, j))
    );
  }
  return segmentsAgree(sa, sb) && patternsOverlap(a, b, i + 1, j + 1);
}

/**
 * Reject any readable pattern that could also match a write-only location.
 *
 * `collectPointers` already makes this unreachable by construction, so this is
 * a backstop against a future change reintroducing the overlap -- including the
 * case the construction rule exists for, a wildcard pattern that swallows a
 * deeper secret.
 */
function assertDisjointPointers(opName: string, pointers: PointerSets): void {
  for (const [readable, readableSegments] of pointers.readable) {
    for (const [secret, secretSegments] of pointers.writeOnly) {
      if (patternsOverlap(readableSegments, secretSegments)) {
        throw new IrError(
          `operation ${opName}: readable pointer ${readable} can also match the ` +
            `write-only pointer ${secret}. Mark the whole location secret ` +
            `instead of one part of it.`,
        );
      }
    }
  }
}

function unionOrNever(members: ReadonlyMap<string, unknown>): string {
  if (members.size === 0) return "never";
  return [...members.keys()].join(" | ");
}

function pascalCase(name: string): string {
  const parts = name.split(/[^A-Za-z0-9]+/).filter((part) => part !== "");
  if (parts.length === 0) return "";
  return parts
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join("");
}

/** The suffixes `generate` appends to a stem to name one operation's types. */
const STEM_SUFFIXES = ["Input", "Output", "FaultCode"] as const;

/**
 * Every name the fixed sections of the module declare at the top level.
 *
 * `is_wire_safe_tool_name` accepts names this generator cannot use verbatim: an
 * operation called `secret` would declare a second `SecretInput`, and one
 * starting with a digit would declare `2faVerifyInput`, which is not an
 * identifier. Both are legal to register, so they are the generator's problem.
 */
const RESERVED_TOP_LEVEL: ReadonlySet<string> = new Set([
  "WebbitJson",
  "Effect",
  "ReplayPolicy",
  "WriteOutcome",
  "ServiceInfo",
  "service",
  "Operations",
  "OpName",
  "Input",
  "Output",
  "FaultCode",
  "ReadablePointer",
  "WriteOnlyPointer",
  "InputPointer",
  "SecretInput",
  "ReconcileOp",
  "RevisionPointer",
  "HttpBinding",
  "McpBinding",
  "FaultDescriptor",
  "OpHandle",
  "operations",
  "opNames",
  "OpHandleOf",
]);

/** Map each operation name to a collision-free TypeScript identifier stem. */
function identifierStems(operations: readonly OperationIr[]): Map<string, string> {
  const stems = new Map<string, string>();
  const taken = new Map<string, string>();
  for (const op of operations) {
    const base = pascalCase(op.name);
    if (base === "") {
      throw new IrError(
        `operation ${JSON.stringify(op.name)} has no alphanumeric characters to build a type name from`,
      );
    }
    // Prefix before the uniqueness check, so `secret` and `op_secret` collide
    // loudly instead of one of them silently winning.
    const needsPrefix =
      /^[0-9]/.test(base) ||
      STEM_SUFFIXES.some((suffix) => RESERVED_TOP_LEVEL.has(`${base}${suffix}`));
    const stem = needsPrefix ? `Op${base}` : base;
    const clash = taken.get(stem);
    if (clash !== undefined) {
      throw new IrError(
        `operations ${JSON.stringify(clash)} and ${JSON.stringify(op.name)} ` +
          `both produce the type name ${stem}. Rename one operation.`,
      );
    }
    taken.set(stem, op.name);
    stems.set(op.name, stem);
  }
  return stems;
}

// U+2028 LINE SEPARATOR and U+2029 PARAGRAPH SEPARATOR. Built from code
// points rather than written literally: a raw one of these ends a line as far
// as the JavaScript lexer is concerned, so writing it into this file's own
// regular expressions would be the very bug these constants exist to prevent.
const LINE_SEP = String.fromCharCode(0x2028);
const PARA_SEP = String.fromCharCode(0x2029);
const ONE_LINE = new RegExp(`[\\r\\n${LINE_SEP}${PARA_SEP}]+`, "g");

/**
 * Collapse a value to one line before it goes into a `//` comment. A newline
 * would end the comment and hand the rest of the value to the compiler as code.
 */
function commentText(value: string): string {
  return value.replace(ONE_LINE, " ");
}

/**
 * Escape a string for the inside of a template literal. `JSON.stringify` covers
 * `\`, `\r`, `\n` and every other C0 control character in one pass; the three
 * remaining cases are template-literal-specific or are line terminators JSON
 * leaves raw.
 */
function templateChunk(text: string): string {
  return JSON.stringify(text)
    .slice(1, -1)
    .replaceAll("`", "\\`")
    .replaceAll("${", "\\${")
    .replaceAll(LINE_SEP, "\\u2028")
    .replaceAll(PARA_SEP, "\\u2029");
}

/**
 * Check the finished module for a duplicate top-level export.
 *
 * `RESERVED_TOP_LEVEL` is a hand list and will rot the moment a fixed section
 * gains an export. This reads the real output instead, so the rot surfaces as
 * a failed run rather than as a generated file that does not compile.
 */
function assertNoDuplicateDeclarations(source: string): void {
  const declared = new Map<string, number>();
  for (const match of source.matchAll(/^export (?:type|interface|const) (\w+)/gm)) {
    const name = match[1]!;
    declared.set(name, (declared.get(name) ?? 0) + 1);
  }
  const duplicates = [...declared]
    .filter(([, count]) => count > 1)
    .map(([name]) => name);
  if (duplicates.length > 0) {
    throw new IrError(
      `generated module declares ${duplicates.join(", ")} more than once. ` +
        `An operation name collides with a fixed export; extend RESERVED_TOP_LEVEL.`,
    );
  }
}

function literalArray(values: readonly string[]): string {
  return `[${values.map((value) => JSON.stringify(value)).join(", ")}]`;
}

export interface GenerateOptions {
  /** Shown in the banner so a reader can tell which surface produced the file. */
  readonly source?: string;
}

export function generate(ir: ContractIr, options: GenerateOptions = {}): string {
  const operations = [...ir.operations];
  const duplicate = operations.find(
    (op, index) => operations.findIndex((other) => other.name === op.name) !== index,
  );
  if (duplicate !== undefined) {
    throw new IrError(`contract IR declares ${JSON.stringify(duplicate.name)} twice`);
  }
  const stems = identifierStems(operations);
  const out: string[] = [];
  const push = (line = "") => out.push(line);

  push("// Generated by webbit-tsgen from a webbit Contract IR document.");
  push("// Do not edit: regenerate it from the running service instead.");
  push(
    `// service: ${commentText(ir.service.title)} ${commentText(ir.service.version)}`,
  );
  if (options.source !== undefined) {
    push(`// source:  ${commentText(options.source)}`);
  }
  push(`// ir_version: ${ir.irVersion}`);
  push();
  push("/** Any value a webbit dynamic-map field may hold. */");
  push("export type WebbitJson =");
  push("  | null");
  push("  | boolean");
  push("  | number");
  push("  | string");
  push("  | readonly WebbitJson[]");
  push("  | { readonly [key: string]: WebbitJson };");
  push();
  push("export type Effect = \"read_only\" | \"mutating\" | \"destructive\";");
  push("export type ReplayPolicy = \"optional\" | \"required\";");
  push("export type WriteOutcome = \"known\" | \"unknown\";");
  push();
  push("export interface ServiceInfo {");
  push("  readonly title: string;");
  push("  readonly version: string;");
  push("  readonly description: string;");
  push("  readonly serverUrl: string | null;");
  push("}");
  push();
  push("export const service: ServiceInfo = {");
  push(`  title: ${JSON.stringify(ir.service.title)},`);
  push(`  version: ${JSON.stringify(ir.service.version)},`);
  push(`  description: ${JSON.stringify(ir.service.description)},`);
  push(`  serverUrl: ${JSON.stringify(ir.service.serverUrl)},`);
  push("};");
  push();

  for (const op of operations) {
    const stem = stems.get(op.name)!;
    const at = `operation ${op.name}`;
    push(`/** ${commentText(op.summary).replaceAll("*/", "*\\/")} */`);
    push(`export type ${stem}Input = ${tsType(op.inputSchema, `${at}.input_schema`)};`);
    push();
    push(
      `export type ${stem}Output = ${tsType(op.outputSchema, `${at}.output_schema`)};`,
    );
    push();
    push(
      op.faultCatalog.length === 0
        ? `export type ${stem}FaultCode = never;`
        : `export type ${stem}FaultCode =\n` +
            op.faultCatalog
              .map((fault) => `  | ${JSON.stringify(fault.code)}`)
              .join("\n") +
            ";",
    );
    push();
  }

  push("/**");
  push(" * Every operation, keyed by its wire name. Index this instead of guessing a");
  push(" * generated identifier: the key is exactly the name the service dispatches on.");
  push(" */");
  push("export interface Operations {");
  for (const op of operations) {
    const stem = stems.get(op.name)!;
    const pointers: PointerSets = { readable: new Map(), writeOnly: new Map() };
    collectPointers(
      op.inputSchema,
      `operation ${op.name}.input_schema`,
      [],
      false,
      pointers,
    );
    assertDisjointPointers(op.name, pointers);
    // A revision pointer the caller cannot read back is useless, and one that
    // names no declared field is a typo. `App::verify` already rejects both,
    // so this only fires on a hand-written or tampered IR -- which is exactly
    // the case where a secret could otherwise reach `RevisionPointer`.
    if (op.revisionPointer !== null) {
      const literal = JSON.stringify(op.revisionPointer);
      if (!pointers.readable.has(literal)) {
        throw new IrError(
          `operation ${op.name}: revision_pointer ${literal} is not a readable input ` +
            `pointer. It must name a declared field the service can hand back.`,
        );
      }
    }
    const entry = [
      `readonly input: ${stem}Input;`,
      `readonly output: ${stem}Output;`,
      `readonly faultCode: ${stem}FaultCode;`,
      `readonly readablePointer: ${unionOrNever(pointers.readable)};`,
      `readonly writeOnlyPointer: ${unionOrNever(pointers.writeOnly)};`,
      `readonly reconcileOp: ${
        op.reconcileOps.length === 0
          ? "never"
          : op.reconcileOps.map((name) => JSON.stringify(name)).join(" | ")
      };`,
      `readonly revisionPointer: ${
        op.revisionPointer === null ? "null" : JSON.stringify(op.revisionPointer)
      };`,
      `readonly effect: ${JSON.stringify(op.effect)};`,
      `readonly replay: ${JSON.stringify(op.replay)};`,
    ].join("\n");
    push(`  readonly ${JSON.stringify(op.name)}: {`);
    push(indentBy(entry, "    "));
    push("  };");
  }
  push("}");
  push();
  push("export type OpName = keyof Operations;");
  push();
  push("export type Input<N extends OpName> = Operations[N][\"input\"];");
  push("export type Output<N extends OpName> = Operations[N][\"output\"];");
  push("export type FaultCode<N extends OpName> = Operations[N][\"faultCode\"];");
  push();
  push("/**");
  push(" * A pointer to an input field whose value the service can hand back, so it is");
  push(" * safe to echo in a diff, a log line or a retry prompt.");
  push(" */");
  push("export type ReadablePointer<N extends OpName> = Operations[N][\"readablePointer\"];");
  push();
  push("/**");
  push(" * A pointer to a `writeOnly` input field. The service redacts it and never");
  push(" * returns it, so assigning one of these to `ReadablePointer` is a type error.");
  push(" * `writeOnly` inherits down a subtree: under a secret object every pointer is");
  push(" * write-only.");
  push(" */");
  push("export type WriteOnlyPointer<N extends OpName> = Operations[N][\"writeOnlyPointer\"];");
  push();
  push("export type InputPointer<N extends OpName> =");
  push("  | ReadablePointer<N>");
  push("  | WriteOnlyPointer<N>;");
  push();
  push("/** A value bound for a write-only field, addressed by its own pointer. */");
  push("export interface SecretInput<N extends OpName> {");
  push("  readonly pointer: WriteOnlyPointer<N>;");
  push("  readonly value: WebbitJson;");
  push("}");
  push();
  push("/** The read operations to call when a keyed write's outcome is unresolved. */");
  push("export type ReconcileOp<N extends OpName> = Operations[N][\"reconcileOp\"];");
  push();
  push("/** The input pointer carrying the revision the caller last observed. */");
  push("export type RevisionPointer<N extends OpName> = Operations[N][\"revisionPointer\"];");
  push();
  push("export interface HttpBinding {");
  push("  readonly verb: string;");
  push("  readonly path: string;");
  push("  readonly successStatus: number;");
  push("  readonly pathParams: readonly string[];");
  push("}");
  push();
  push("export interface McpBinding {");
  push("  readonly toolName: string;");
  push("  readonly title: string | null;");
  push("}");
  push();
  push("export interface FaultDescriptor {");
  push("  readonly code: string;");
  push("  readonly category: string;");
  push("  readonly httpStatus: number;");
  push("  readonly retryable: boolean;");
  push("  readonly writeOutcome: WriteOutcome;");
  push("  readonly source: \"declared\" | \"standard\";");
  push("  readonly suggestedOps: readonly string[];");
  push("}");
  push();
  push("/**");
  push(" * Everything a cross-language `op_binding` ABI needs to drive one operation,");
  push(" * with `reconcileOps` and `revisionPointer` narrowed to literals so a caller");
  push(" * cannot pass a recovery step this operation never declared.");
  push(" */");
  push("export interface OpHandle<N extends OpName> {");
  push("  readonly name: N;");
  push("  readonly toolset: string;");
  push("  readonly summary: string;");
  push("  readonly effect: Operations[N][\"effect\"];");
  push("  readonly idempotent: boolean;");
  push("  readonly replay: Operations[N][\"replay\"];");
  push("  readonly reconcileOps: readonly ReconcileOp<N>[];");
  push("  readonly revisionPointer: RevisionPointer<N>;");
  push("  readonly access: { readonly kind: string; readonly scopes: readonly string[] };");
  push("  readonly http: HttpBinding | null;");
  push("  readonly mcp: McpBinding | null;");
  push("  readonly faults: readonly FaultDescriptor[];");
  push("}");
  push();
  push("export const operations = {");
  for (const op of operations) {
    push(`  ${JSON.stringify(op.name)}: {`);
    push(`    name: ${JSON.stringify(op.name)},`);
    push(`    toolset: ${JSON.stringify(op.toolset)},`);
    push(`    summary: ${JSON.stringify(op.summary)},`);
    push(`    effect: ${JSON.stringify(op.effect)},`);
    push(`    idempotent: ${op.idempotent},`);
    push(`    replay: ${JSON.stringify(op.replay)},`);
    push(`    reconcileOps: ${literalArray(op.reconcileOps)},`);
    push(
      `    revisionPointer: ${
        op.revisionPointer === null ? "null" : JSON.stringify(op.revisionPointer)
      },`,
    );
    push(
      `    access: { kind: ${JSON.stringify(op.access.kind)}, scopes: ${literalArray(
        op.access.scopes,
      )} },`,
    );
    if (op.http === null) {
      push("    http: null,");
    } else {
      push(
        `    http: { verb: ${JSON.stringify(op.http.verb)}, path: ${JSON.stringify(
          op.http.path,
        )}, successStatus: ${op.http.successStatus}, pathParams: ${literalArray(
          op.http.pathParams,
        )} },`,
      );
    }
    if (op.mcp === null) {
      push("    mcp: null,");
    } else {
      push(
        `    mcp: { toolName: ${JSON.stringify(op.mcp.toolName)}, title: ${JSON.stringify(
          op.mcp.title,
        )} },`,
      );
    }
    push("    faults: [");
    for (const fault of op.faultCatalog) {
      push(
        `      { code: ${JSON.stringify(fault.code)}, category: ${JSON.stringify(
          fault.category,
        )}, httpStatus: ${fault.httpStatus}, retryable: ${fault.retryable}, ` +
          `writeOutcome: ${JSON.stringify(fault.writeOutcome)}, source: ${JSON.stringify(
            fault.source,
          )}, suggestedOps: ${literalArray(fault.suggestedOps)} },`,
      );
    }
    push("    ],");
    push("  },");
  }
  push("} as const satisfies { readonly [N in OpName]: OpHandle<N> };");
  push();
  push("/** Narrow tuple of the operation names this contract declares, in IR order. */");
  push(`export const opNames = ${literalArray(operations.map((op) => op.name))} as const;`);
  push();
  push("export type OpHandleOf<N extends OpName> = (typeof operations)[N];");
  push();

  const source = out.join("\n") + "\n";
  assertNoDuplicateDeclarations(source);
  return source;
}
