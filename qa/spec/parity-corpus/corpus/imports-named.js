/* Parity corpus: named import binds the LOCAL alias, not the exported
   name — `a` stays a free reference and must be reported. */
import { a as b } from "./mod.js";

export const out = b + a;
