/**
 * Utility helpers: fs walking, hashing, JSON I/O, ids, time.
 * Node built-ins only -- zero npm dependencies.
 */
import * as fs from 'node:fs';
import * as path from 'node:path';
import { createHash } from 'node:crypto';

export function sha256(data: string | Buffer): string {
  return createHash('sha256').update(data).digest('hex');
}

export function contextHash(line: string): string {
  return sha256(line.trim()).slice(0, 12);
}

export function exists(p: string): boolean {
  try {
    fs.accessSync(p);
    return true;
  } catch {
    return false;
  }
}

export function isFile(p: string): boolean {
  try {
    return fs.statSync(p).isFile();
  } catch {
    return false;
  }
}

export function isDir(p: string): boolean {
  try {
    return fs.statSync(p).isDirectory();
  } catch {
    return false;
  }
}

export function readFileText(p: string): string {
  return fs.readFileSync(p, 'utf8');
}

export function readJson<T>(p: string): T {
  return JSON.parse(readFileText(p)) as T;
}

export function writeJson(p: string, value: unknown): void {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, JSON.stringify(value, null, 2) + '\n', 'utf8');
}

export function writeText(p: string, text: string): void {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, text, 'utf8');
}

export function ensureDir(p: string): void {
  fs.mkdirSync(p, { recursive: true });
}

/** Walk a directory tree, returning all file paths (relative if base given). */
export function walkFiles(root: string, opts: { relative?: boolean } = {}): string[] {
  const out: string[] = [];
  if (!isDir(root)) return out;
  const visit = (dir: string) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) visit(full);
      else if (entry.isFile()) out.push(opts.relative ? path.relative(root, full) : full);
    }
  };
  visit(root);
  return out.sort();
}

export function copyFile(src: string, dest: string): void {
  ensureDir(path.dirname(dest));
  fs.copyFileSync(src, dest);
}

export function timestamp(compact = false): string {
  const d = new Date();
  const p = (n: number, w = 2) => String(n).padStart(w, '0');
  if (compact) {
    return `${d.getUTCFullYear()}${p(d.getUTCMonth() + 1)}${p(d.getUTCDate())}-${p(d.getUTCHours())}${p(d.getUTCMinutes())}${p(d.getUTCSeconds())}`;
  }
  return d.toISOString();
}

export function makeRunId(group: string): string {
  const safe = group.replace(/[^A-Za-z0-9_-]+/g, '_').slice(0, 40);
  return `${safe}_${timestamp(true)}_${Math.random().toString(36).slice(2, 6)}`;
}

export function normalizeSlashes(p: string): string {
  return p.split(path.sep).join('/');
}

/** Format bytes for humans. */
export function humanBytes(n: number): string {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KiB`;
  return `${(n / (1024 * 1024)).toFixed(1)} MiB`;
}
