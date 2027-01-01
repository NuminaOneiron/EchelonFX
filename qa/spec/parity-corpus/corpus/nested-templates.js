const who = "world";
const outer = `hello ${`nested ${who.toUpperCase()} ${1 + 2}`} end`;
const chained = `${`a${`b${who}c`}d`} ${who}`;
export { outer, chained };
