// Run at build time: node tandoor-kitchen-units.test.js <snippet.js>
const assert = require("node:assert/strict");
const src = require("node:fs").readFileSync(process.argv[2], "utf8");
const k = new Function(src + "\nreturn hlKitchen;")();
let n = 0;
const conv = (a, f, u, want) => { n++; assert.deepEqual(k.convert(a, f, u), want, `${a} ${u} x${f}`); };
const note = (s, f, want) => { n++; assert.equal(k.note(s, f), want, `${s} x${f}`); };

// up, exact
conv(2, 2, "tbsp", [0.25, "cup"]);
conv(4, 2, "tbsp", [0.5, "cup"]);
conv(4, 3, "tbsp", [0.75, "cup"]);
conv(8, 3, "tbsp", [1.5, "cups"]);
conv(1.5, 2, "tsp", [1, "tbsp"]);
conv(2, 3, "tsp", [2, "tbsp"]);
conv(4, 3, "tsp", [0.25, "cup"]);
conv(8, 2, "tsp", [1 / 3, "cup"]);
// not one measure: leave it alone
conv(3, 2, "tbsp", null);
conv(2.5, 2, "tbsp", null);
conv(2, 2, "tsp", null);
conv(1, 2, "tbsp", null);
conv(0.75, 2, "tbsp", null);
// down
conv(0.25, 0.5, "cup", [2, "tbsp"]);
conv(0.75, 0.5, "cup", [6, "tbsp"]);
conv(1, 0.5, "tbsp", [1.5, "tsp"]);
conv(0.5, 0.5, "cup", null);
conv(0.3333, 0.5, "cup", null);
conv(2.25, 0.5, "cups", null);
// as written, and units that are not ours
conv(4, 1, "tbsp", null);
conv(4, 2, "oz", null);
conv(4, 2, null, null);
conv(0, 2, "tbsp", null);
// notes
note("15 oz cans, undrained", 2, "15 oz cans, undrained");
note("bite-size; {{ scale(1.5) }} to {{ scale(2) }} lb", 1, "bite-size; 1 1/2 to 2 lb");
note("bite-size; {{ scale(1.5) }} to {{ scale(2) }} lb", 2, "bite-size; 3 to 4 lb");
note("{{ scale(2) }} tbsp if using bacon", 2, "1/4 cup if using bacon");
note("{{ scale(3) }} tbsp if using bacon", 2, "6 tbsp if using bacon");
note("{{scale(1.125)}} cups", 1, "1 1/8 cups");
note("{{ scale(1) }} stick, melted", 0.5, "1/2 stick, melted");
note("{{ scale(0.3333) }} cup", 2, "2/3 cup");
console.log(`tandoor-kitchen-units: ${n} cases passed`);
