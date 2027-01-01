/**
 * Shared error taxonomy. UsageError marks a caller mistake (bad flag value,
 * unknown group, missing explicit config path) and maps to the usage exit
 * code; EnvironmentError marks a broken environment the caller must fix
 * outside the harness (e.g. a corrupt backup archive) and maps to the
 * environment exit code, mirroring how CodebaseBehindError is classified;
 * every other error is an internal failure.
 *
 * Lives in its own module so config.ts and commands.ts can throw it without
 * importing the CLI entry point (which imports them in turn).
 */
export class UsageError extends Error {}

export class EnvironmentError extends Error {}
