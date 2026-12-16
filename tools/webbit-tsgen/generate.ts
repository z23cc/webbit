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
  const schema = asObject(node, where);
  rejectUnknownKeywords(schema, where);

  const anyOf = schema["anyOf"];
  if (Array.isArray(anyOf)) {
    if (anyOf.length === 0) {
      throw new IrError(`${where}.anyOf: must declare at least one branch`);
    }
    const branches = anyOf.map((branch, index) =>
      tsType(branch, `${where}.anyOf[${index}]`, depth + 1),
    );
    return [...new Set(branches)].join(" | ");
  }

  const enumValues = schema["enum"];
  if (Array.isArray(enumValues)) {
    if (enumValues.length === 0) {
      throw new IrError(`${where}.enum: must list at least one value`);
    }
    const members = enumValues.map((value, index) =>
      literalOf(value, `${where}.enum[${index}]`),
    );
    return [...new Set(members)].join(" | ");
  }

  const type = schema["type"];
  if (typeof type !== "string") {
    throw new IrError(`${where}: expected a string "type"`);
  }
  switch (type) {
    case "string":
      return "string";
    case "integer":
    case "number":
      return "number";
    case "boolean":
      return "boolean";
    case "null":
      return "null";
    case "array": {
      const items = schema["items"];
      if (items === undefined) {
        throw new IrError(`${where}: an array schema must declare "items"`);
      }
      const element = tsType(items, `${where}.items`, depth + 1);
      return element.includes("|") ? `readonly (${element})[]` : `readonly ${element}[]`;
    }
    case "object": {
      const properties = schema["properties"];
      const additional = schema["additionalProperties"];
      if (properties !== undefined) {
        const props = asObject(properties, `${where}.properties`);
        const keys = Object.keys(props);
        if (keys.length === 0) {
          // A closed object with no declared property accepts nothing at all.
          return "Readonly<Record<string, never>>";
        }
        const requiredRaw = schema["required"];
        const required = new Set<string>(
          Array.isArray(requiredRaw)
            ? requiredRaw.filter((key): key is string => typeof key === "string")
            : [],
        );
        const lines = keys.map((key) => {
          const member = tsType(props[key], `${where}.properties.${key}`, depth + 1);
          const name = isIdentifierKey(key) ? key : JSON.stringify(key);
          const optional = required.has(key) ? "" : "?";
          return `  readonly ${name}${optional}: ${member};`;
        });
        return `{\n${lines.join("\n")}\n}`;
      }
      if (additional === true) {
        // `@wb.map(...)` always declares a value schema, so an unconstrained
        // map can only come from a hand-written IR. Widening it to "any JSON"
        // would also leave its pointers unknowable, which is the one place the
        // generated type and the pointer unions could disagree.
        throw new IrError(
          `${where}: "additionalProperties": true declares an unconstrained map. ` +
            `Declare a value schema so the generated type and its pointers agree.`,
        );
      }
      if (additional !== undefined && additional !== false) {
        const value = tsType(additional, `${where}.additionalProperties`, depth + 1);
        return `{ readonly [key: string]: ${value} }`;
      }
      return "Readonly<Record<string, never>>";
    }
    default:
      throw new IrError(`${where}: unsupported JSON Schema type ${JSON.stringify(type)}`);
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
          return `/${escapePointerToken(segment.token)
            .replaceAll("\\", "\\\\")
            .replaceAll("`", "\\`")
            .replaceAll("${", "\\${")}`;
        case "index":
          return "/${number}";
        case "key":
          return "/${string}";
      }
    })
    .join("");
  return `\`${body}\``;
}

interface PointerSets {
  readonly readable: Set<string>;
  readonly writeOnly: Set<string>;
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
  rejectUnknownKeywords(schema, where);
  const secretHere = onSecretPath || schema["writeOnly"] === true;

  if (segments.length > 0) {
    const readable = !secretHere && !containsWriteOnly(schema);
    (readable ? into.readable : into.writeOnly).add(pointerType(segments));
  }

  const unwrapped = nullableBranch(schema);
  if (unwrapped !== null) {
    // A nullable wrapper addresses the same location as its inner schema.
    collectPointers(unwrapped, `${where}.anyOf`, segments, secretHere, into, depth + 1);
    return;
  }

  const anyOf = schema["anyOf"];
  if (Array.isArray(anyOf)) {
    anyOf.forEach((branch, index) => {
      collectPointers(
        branch,
        `${where}.anyOf[${index}]`,
        segments,
        secretHere,
        into,
        depth + 1,
      );
    });
    return;
  }

  const type = schema["type"];
  if (type === "array") {
    const items = schema["items"];
    if (items === undefined) {
      throw new IrError(`${where}: an array schema must declare "items"`);
    }
    collectPointers(
      items,
      `${where}.items`,
      [...segments, { kind: "index" }],
      secretHere,
      into,
      depth + 1,
    );
    return;
  }
  if (type === "object") {
    const properties = schema["properties"];
    if (properties !== undefined) {
      const props = asObject(properties, `${where}.properties`);
      for (const key of Object.keys(props)) {
        collectPointers(
          props[key],
          `${where}.properties.${key}`,
          [...segments, { kind: "literal", token: key }],
          secretHere,
          into,
          depth + 1,
        );
      }
      return;
    }
    // `additionalProperties: true` cannot reach here: `tsType` rejects an
    // unconstrained map before any pointer is collected.
    const additional = schema["additionalProperties"];
    if (additional !== undefined && additional !== false && additional !== true) {
      collectPointers(
        additional,
        `${where}.additionalProperties`,
        [...segments, { kind: "key" }],
        secretHere,
        into,
        depth + 1,
      );
    }
  }
}

function unionOrNever(members: ReadonlySet<string>): string {
  if (members.size === 0) return "never";
  return [...members].join(" | ");
}

function pascalCase(name: string): string {
  const parts = name.split(/[^A-Za-z0-9]+/).filter((part) => part !== "");
  if (parts.length === 0) return "";
  return parts
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join("");
}

/** Map each operation name to a collision-free TypeScript identifier stem. */
function identifierStems(operations: readonly OperationIr[]): Map<string, string> {
  const stems = new Map<string, string>();
  const taken = new Map<string, string>();
  for (const op of operations) {
    const stem = pascalCase(op.name);
    if (stem === "") {
      throw new IrError(
        `operation ${JSON.stringify(op.name)} has no alphanumeric characters to build a type name from`,
      );
    }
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
  push(`// service: ${ir.service.title} ${ir.service.version}`);
  if (options.source !== undefined) {
    push(`// source:  ${options.source}`);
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
    push(`/** ${op.summary.replaceAll("*/", "*\\/")} */`);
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
    const pointers: PointerSets = { readable: new Set(), writeOnly: new Set() };
    collectPointers(
      op.inputSchema,
      `operation ${op.name}.input_schema`,
      [],
      false,
      pointers,
    );
    // One location can only be on one side of the redaction boundary. A schema
    // that claims both (an `anyOf` with a secret branch and a plain one) is
    // ambiguous, and resolving it either way would be a guess.
    const bothSides = [...pointers.readable].filter((pointer) =>
      pointers.writeOnly.has(pointer),
    );
    if (bothSides.length > 0) {
      throw new IrError(
        `operation ${op.name}: ${bothSides.join(", ")} is declared both readable and ` +
          `write-only. Mark the whole location secret instead of one branch of it.`,
      );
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

  return out.join("\n") + "\n";
}
