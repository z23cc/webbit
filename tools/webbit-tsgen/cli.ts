#!/usr/bin/env bun
// Read a webbit `Contract IR` document and write one strict TypeScript module.
//
//   moon run --target native examples/issues/cmd/contract_ir -- taskdesk \
//     | bun run tools/webbit-tsgen/cli.ts - -o client/taskdesk.ts
//
// Reads a path or `-` for stdin, writes stdout or `-o <path>`.

import { generate } from "./generate.ts";
import { IrError, parseContractIr } from "./ir.ts";

const USAGE = `usage: webbit-tsgen <contract-ir.json|-> [-o <output.ts>]

Reads a webbit Contract IR document and writes a strict, dependency-free
TypeScript module describing every operation it declares.
`;

interface Options {
  readonly input: string;
  readonly output: string | null;
}

function parseArgs(argv: readonly string[]): Options | null {
  let input: string | null = null;
  let output: string | null = null;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "-h" || arg === "--help") return null;
    if (arg === "-o" || arg === "--output") {
      const value = argv[i + 1];
      if (value === undefined) {
        throw new IrError(`${arg} needs a path`);
      }
      output = value;
      i += 1;
      continue;
    }
    if (input !== null) {
      throw new IrError(`unexpected extra argument ${JSON.stringify(arg)}`);
    }
    input = arg;
  }
  if (input === null) return null;
  return { input, output };
}

async function readInput(path: string): Promise<string> {
  if (path === "-") return await Bun.stdin.text();
  return await Bun.file(path).text();
}

async function main(): Promise<number> {
  let options: Options | null;
  try {
    options = parseArgs(Bun.argv.slice(2));
  } catch (error) {
    process.stderr.write(`webbit-tsgen: ${(error as Error).message}\n\n${USAGE}`);
    return 2;
  }
  if (options === null) {
    process.stderr.write(USAGE);
    return 2;
  }

  const raw = await readInput(options.input);
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch (error) {
    process.stderr.write(
      `webbit-tsgen: ${options.input} is not valid JSON: ${(error as Error).message}\n`,
    );
    return 1;
  }

  let source: string;
  try {
    source = generate(parseContractIr(parsed), { source: options.input });
  } catch (error) {
    if (error instanceof IrError) {
      process.stderr.write(`webbit-tsgen: ${error.message}\n`);
      return 1;
    }
    throw error;
  }

  if (options.output === null) {
    process.stdout.write(source);
  } else {
    await Bun.write(options.output, source);
  }
  return 0;
}

process.exit(await main());
