/* Parity corpus: arrows with defaults, rest, and spread. */
export const f = (x = 1, ...rest) => x + rest.length;

export const g = (...xs) => f(...xs, 9);
