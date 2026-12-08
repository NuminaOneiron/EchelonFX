#!/usr/bin/env -S bun run
/**
 * Harness CLI executable. Runs under Bun, or under Node.js >= 22.6 with
 * --experimental-strip-types. Node 22.18+/23.6+ enable stripping by default.
 */
import { main } from '../src/cli.ts';

main(process.argv.slice(2)).then(
  (code) => {
    process.exitCode = code;
  },
  (err) => {
    process.stderr.write(`fatal: ${(err as Error).stack ?? err}\n`);
    process.exitCode = 4;
  },
);
