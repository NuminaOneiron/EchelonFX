const src = { a: { b: [{ c: 5 }] } };
const v1 = src?.a?.b?.[0]?.c;
const v2 = src?.x?.y?.z ?? "missing";
const call = src?.a?.b?.[0];
const v3 = call?.c?.toFixed?.(1);
export { v1, v2, v3 };
