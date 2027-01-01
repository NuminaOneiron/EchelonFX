const base = { a: 1, b: 2 };
const rest = { ...base, b: 3, ...{ c: 4 } };
const list = [1, ...[2, 3], ...(rest.c ? [4] : [])];
function take(first, ...others) {
  return first + others.length;
}
const out = take(list[0], ...list.slice(1));
export { out, rest };
