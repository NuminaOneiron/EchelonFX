/**
 * Structured logging: human console output plus a machine-readable JSONL file
 * per run (artifacts/logs/<runId>.jsonl).
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { timestamp } from './util.ts';

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export class Logger {
  private jsonlPath: string | null = null;
  private stream: fs.WriteStream | null = null;
  quiet = false;
  verbose = false;
  noColor = false;
  /** Machine-output mode (--json): every console line routes to stderr so
   *  stdout carries nothing but the final JSON object written by the CLI's
   *  finish() — `harness ... --json | jq` stays pipeable for every command.
   *  The JSONL per-run file logging is unaffected. */
  jsonMode = false;

  constructor(jsonlDir: string | null, runId: string) {
    if (jsonlDir) {
      fs.mkdirSync(jsonlDir, { recursive: true });
      this.jsonlPath = path.join(jsonlDir, `${runId}.jsonl`);
      this.stream = fs.createWriteStream(this.jsonlPath, { flags: 'w' });
    }
  }

  private color(code: string, s: string): string {
    if (this.noColor) return s;
    return `\x1b[${code}m${s}\x1b[0m`;
  }

  log(level: LogLevel, msg: string, data?: unknown): void {
    const record = { ts: timestamp(), level, msg, data };
    if (this.stream) {
      this.stream.write(JSON.stringify(record) + '\n');
    }
    if (this.quiet && level !== 'error') return;
    if (level === 'debug' && !this.verbose) return;
    const prefix =
      level === 'error' ? this.color('31', 'error:') :
      level === 'warn' ? this.color('33', 'warn:') :
      level === 'debug' ? this.color('90', 'debug:') : '';
    const suffix = data !== undefined && (this.verbose || level !== 'info') ? ' ' + JSON.stringify(data) : '';
    (this.jsonMode ? process.stderr : process.stdout).write(`${prefix ? prefix + ' ' : ''}${msg}${suffix}\n`);
  }

  info(msg: string, data?: unknown): void { this.log('info', msg, data); }
  warn(msg: string, data?: unknown): void { this.log('warn', msg, data); }
  error(msg: string, data?: unknown): void { this.log('error', msg, data); }
  debug(msg: string, data?: unknown): void { this.log('debug', msg, data); }

  /** Step banner (printed once on the console; always recorded to JSONL). */
  step(msg: string): void {
    if (this.stream) {
      this.stream.write(JSON.stringify({ ts: timestamp(), level: 'info', msg: `== ${msg} ==` }) + '\n');
    }
    if (this.quiet) return;
    (this.jsonMode ? process.stderr : process.stdout).write(this.color('36', `\n== ${msg} ==\n`));
  }

  /** Close the JSONL stream and RESOLVE ONLY AFTER the stream has flushed.
   *  The former fire-and-forget end() let short-lived commands exit before
   *  the write buffer drained, leaving empty JSONL logs behind. */
  close(): Promise<void> {
    if (!this.stream) return Promise.resolve();
    const stream = this.stream;
    this.stream = null;
    return new Promise((resolve) => stream.end(() => resolve()));
  }

  get logFile(): string | null {
    return this.jsonlPath;
  }
}
