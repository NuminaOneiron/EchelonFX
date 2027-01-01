async function load(id) {
  const rows = await fetchRows(id);
  return rows?.length ?? 0;
}
async function fetchRows(id) {
  return [id, id + 1];
}
const run = async (n) => (await load(n)) + 1;
export { run };
