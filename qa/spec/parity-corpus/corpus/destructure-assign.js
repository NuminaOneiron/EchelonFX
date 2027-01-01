/* Parity corpus: shorthand defaults in destructuring ASSIGNMENT position. */
let a;

({ a = 1 } = obj);

function g() {
  return a;
}
