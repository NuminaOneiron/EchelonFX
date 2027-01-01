/* Parity corpus: namespace import binds the namespace object. */
import * as ns from "./mod.js";

export const v = ns.x();
