/* Parity corpus: default import binds the local name — never no-undef. */
import def from "./mod.js";

export const use = () => def(1);
