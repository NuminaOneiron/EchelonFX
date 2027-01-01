/* Parity corpus: nested template literals and a tagged template. */
export const msg = tag`outer ${`mid ${`deep ${x}`}`} end`;

function tag(parts) {
  return parts.join("|");
}
