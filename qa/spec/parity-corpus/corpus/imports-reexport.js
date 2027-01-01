/* Parity corpus: re-exports do not bind locally — missingRef stays free. */
export { a } from "./mod.js";
export * from "./other.js";

export const local = 1;
export const out = local + missingRef;
