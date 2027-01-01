/* Parity corpus: shorthand defaults in declaration destructuring. */
const { a = 1, b: c = 2, ...rest } = obj;

function f({ x = 3 } = {}) {
  return x + a + c + rest.len;
}
