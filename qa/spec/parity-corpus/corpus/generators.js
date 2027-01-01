/* Parity corpus: generators, delegation, and async functions. */
export function* seq(n) {
  for (let i = 0; i < n; i++) yield i;
}

export function* chain(n) {
  yield* seq(n);
}

export async function pull(it) {
  const v = await it.next();
  return v.done ? 0 : v.value;
}
