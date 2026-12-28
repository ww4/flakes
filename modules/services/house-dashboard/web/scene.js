/* The house as a cutaway model. Appliances glow, brighter the more they draw;
   the rooms themselves only follow the daylight.
   Walls, doorways and windows are Chris's own SketchUp plan ("Hudson Lane",
   the furnished version), in FEET from its southwest corner: x east, y north.
   Appliances are from his photos and notes of 2026-12-24 where those are
   newer than the plan. S() turns feet into scene units (3 ft each, z south). */
"use strict";
const S3 = 3, SX = x => (x - 18.25) / S3, SZ = y => (21 - y) / S3;
// ft: [west, south, east, north]
const ROOMS = {
  laundry: { name: "Laundry", ft: [0.75, 32.9, 10.1, 40.9], temp: "laundry" },
  dining: { name: "Dining", ft: [10.5, 32.9, 21.9, 40.9] },
  mudroom: { name: "Mudroom", ft: [22.3, 32.9, 35.8, 40.9] },
  kitchen: { name: "Kitchen", ft: [0.75, 19.1, 19, 32.4] },
  bathroom: { name: "Bathroom", ft: [19, 19.1, 24.4, 28.9], mute: true },
  stairs: { name: "Basement stairs", ft: [19, 29.2, 28, 32.4], mute: true },
  master: { name: "Master", ft: [24.4, 19.1, 35.8, 32.4], temp: "master_bedroom" },
  kids: { name: "Kids", ft: [20, 9.3, 35.8, 18.8], mute: true },
  living: { name: "Living room", ft: [0.75, 5.4, 19.6, 18.8], temp: "living_room" },
  playroom: { name: "Playroom", ft: [20, 1.3, 35.8, 8.8], mute: true },
};
for (const r of Object.values(ROOMS)) r.box = [SX(r.ft[0]), SZ(r.ft[3]), SX(r.ft[2]), SZ(r.ft[1])];
// at: [x ft, height of the base, y ft] of the middle; size: [east-west ft, height, north-south ft]
// (heights are scene units, a counter is 0.85)
const DEVICES = [
  { id: "living_room_minisplit", face: "e", name: "Living room mini split", short: "Mini split", room: "living", group: "heat", at: [1.25, 0.95, 8.3], size: [1, 0.44, 3.6], defrost: "living_room_mini_split_defrosting" },
  { id: "master_minisplit", face: "w", name: "Master mini split", short: "Mini split", room: "master", group: "heat", at: [35.3, 0.95, 26.2], size: [1, 0.44, 3.4], defrost: "master_mini_split_defrosting" },
  { id: "camper", name: "Camper", room: null, group: "heat", at: null }, // parked outside until 2026-12-19; past days only
  { id: "garage_heat_tape", name: "Garage heat tape", room: null, group: "heat", at: null },
  { id: "water_heater", face: "e", name: "Water heater", room: "laundry", group: "water", at: [4.7, 0, 34.2], size: [1.95, 1.4, 1.95] },
  { id: "stove", face: "e", name: "Stove and oven", short: "Stove", room: "kitchen", group: "home", at: [1.85, 0, 29.65], size: [2.2, 0.88, 2.5] },
  { id: "microwave", face: "e", below: true, name: "Microwave", room: "kitchen", group: "home", at: [12, 0.85, 31.4], size: [1.5, 0.44, 2.1] },
  { id: "kettle", face: "n", name: "Kettle", room: "kitchen", group: "home", at: [6, 0.85, 20], size: [1, 0.44, 1] },
  { id: "toaster", below: true, face: "n", name: "Toaster", room: "kitchen", group: "home", at: [7.9, 0.85, 20], size: [1.5, 0.34, 1.1] },
  { id: "dishwasher", face: "e", name: "Dishwasher", room: "kitchen", group: "home", at: [1.75, 0, 22.3], size: [2, 0.82, 2] },
  { id: "island_outlets", face: "e", name: "Island outlets", short: "Island", room: "kitchen", group: "home", at: [6.75, 0, 26.9], size: [2, 0.85, 3.7] },
  { id: "kitchen_corner_outlets", face: "n", below: true, name: "Toaster oven", room: "kitchen", group: "home", at: [2.9, 0.85, 20.1], size: [2.2, 0.44, 1.5] },
  { id: "oven_outlet_right", face: "e", name: "Vent hood", room: "kitchen", group: "home", standby: 12, at: [1.75, 1.45, 29.65], size: [2, 0.95, 2.9] },
  // plugged into the same outlet as the hood; app.js tells them apart by watts
  { id: "griddle", face: "e", below: true, name: "Griddle", room: "kitchen", group: "home", at: [1.7, 0.85, 31.65], size: [1.7, 0.12, 1.15] },
  { id: "dryer", face: "e", name: "Dryer", room: "laundry", group: "home", at: [2.05, 0, 36.7], size: [2.5, 0.9, 2.45] },
  { id: "washer", face: "e", name: "Washer", room: "laundry", group: "home", at: [2.05, 0, 39.4], size: [2.5, 0.9, 2.45] },
  { id: "kitchen_fridge_unit", face: "w", name: "Kitchen fridge", short: "Fridge", room: "kitchen", group: "cold", at: [9.95, 0, 31.05], size: [2.6, 1.4, 2.5], run: "kitchen_fridge_compressor" },
  { id: "dining_fridge", face: "e", name: "Dining fridge", short: "Fridge", room: "dining", group: "cold", at: [11.8, 0, 34.7], size: [2.5, 1.42, 2.4], temp: "dining_fridge" },
  { id: "laundry_freezer", face: "w", name: "Laundry freezer", short: "Freezer", room: "laundry", group: "cold", at: [8.9, 0, 38.5], size: [2, 0.8, 4] },
  { id: "dining_freezer", face: "e", name: "Dining freezer", short: "Freezer", room: "dining", group: "cold", at: [11.75, 0, 38.6], size: [2.3, 0.8, 4] },
  { id: "mudroom_freezer", face: "n", name: "Mudroom freezer", short: "Freezer", room: "mudroom", group: "cold", at: [29.05, 0, 34.35], size: [6.2, 0.98, 2.6] },
  { id: "pc_closet", face: "s", name: "Network closet", room: "master", group: "rest", at: [26.2, 0.5, 30.75], size: [2.9, 1.15, 2.5] },
  { id: "master_bath_outlets_only", name: "Master and bath outlets", room: "master", group: "rest", at: null },
  // Lights count toward their own room. "lamps": the names the server gives what
  // it recognizes on the two lighting clamps. What it can't place there stays in
  // "Everything else". The hood light and the sconces are already in their outlets.
  { id: "kitchen_lights", name: "Kitchen lights", room: "kitchen", group: "rest", at: null, lamps: ["sink", "kitchen"] },
  { id: "dining_lights", name: "Dining room lights", room: "dining", group: "rest", at: null, lamps: ["dining"] },
  { id: "laundry_lights", name: "Laundry lights", room: "laundry", group: "rest", at: null, lamps: ["laundry"] },
  { id: "mudroom_lights", name: "Mudroom lights", room: "mudroom", group: "rest", at: null, lamps: ["mudroom"] },
  { id: "master_lights", name: "Master ceiling light", room: "master", group: "rest", at: null, lamps: ["bedroom"] },
  { id: "bathroom_lights", name: "Bathroom lights and fan", room: "bathroom", group: "rest", at: null, lamps: ["bathroom", "fan"] },
  { id: "unmonitored", name: "Everything else", room: null, group: "rest", at: null },
];
// The tree stands by the living room's west window, from late November to early
// January. No clamp of its own: the server spots its 220 W on the mains.
const TREE_UP = (m => m === 11 || m === 0 && new Date().getDate() <= 10 || m === 10 && new Date().getDate() >= 25)(new Date().getMonth());
if (TREE_UP) DEVICES.splice(3, 0, { id: "christmas_tree", face: "e", name: "Christmas tree", short: "Tree", room: "living", group: "rest", at: [3.4, 0, 12.2], size: [3.4, 2.1, 3.4] });
for (const d of DEVICES) if (d.at) { d.at = [SX(d.at[0]), d.at[1], SZ(d.at[2])]; d.size = [d.size[0] / S3, d.size[1], d.size[2] / S3]; }
const GROUPS = {
  rest: ["Always on and other", "#56647a"], cold: ["Fridges and freezers", "#8a7be0"], heat: ["Heating", "#d97036"],
  water: ["Hot water", "#3f8fd6"], home: ["Kitchen and laundry", "#b08a1e"],
};

const CABINET = 0x54342a, BUTCHER = 0xa47b55; // from the kitchen photos: dark cherry, butcher block
// What each appliance looks like. "hot" parts light up when it runs.
// handles: -1 on the left as you stand in front of it, 1 on the right
const fridge = handles => ({ W, H, D, box }) => { box(W, H, D, "body", 0, H / 2, 0); box(W * 1.01, 0.025, 0.03, "dark", 0, H * 0.68, D / 2); box(W * 1.01, 0.03, 0.03, "hot", 0, H * 0.985, D / 2);
  box(0.035, H * 0.2, 0.06, "dark", handles * W * 0.38, H * 0.82, D / 2 + 0.03); box(0.035, H * 0.3, 0.06, "dark", handles * W * 0.38, H * 0.48, D / 2 + 0.03); };
const chest = ({ W, H, D, box, disc }) => { box(W, H * 0.84, D, "body", 0, H * 0.42, 0); box(W * 1.02, 0.025, D * 1.02, "hot", 0, H * 0.855, 0); box(W * 1.03, H * 0.13, D * 1.04, "body", 0, H * 0.935, 0);
  box(W * 0.16, 0.05, 0.05, "dark", 0, H * 0.9, D / 2 + 0.03); disc(0.03, 0.03, "hot", W * 0.38, H * 0.15, D / 2, true); };
const split = ({ W, H, D, box, disc }) => { box(W, H, D * 0.72, "body", 0, H / 2, -D * 0.14); const lip = box(W, H * 0.62, D * 0.36, "body", 0, H * 0.66, D * 0.3); lip.rotation.x = -0.12;
  const l = box(W * 0.92, 0.035, D * 0.5, "hot", 0, H * 0.1, D * 0.34); l.rotation.x = 0.5; box(W, 0.02, 0.02, "dark", 0, H * 0.36, D * 0.49); disc(0.022, 0.02, "hot", W * 0.38, H * 0.6, D * 0.5, true); };
// These glow like a heating element.
const ELEMENTS = ["griddle", "stove", "toaster", "kettle", "kitchen_corner_outlets"];
const APPLIANCES = {
  stove: ({ W, H, D, box, disc, coil }) => { box(W, H, D, "body", 0, H / 2, 0); box(W * 0.98, 0.02, D * 0.84, "body", 0, H + 0.01, D * 0.05);
    for (const [el, x, z, q] of [["small", -0.23, 0.26, 0.115], ["large", 0.23, 0.26, 0.15], ["large2", -0.23, -0.12, 0.15], ["small2", 0.23, -0.12, 0.115]]) { disc(W * q * 1.25, 0.012, "steel", x * W, H + 0.024, z * D); for (const f of [1, 0.66, 0.32]) coil(W * q * f, 0.016, el, x * W, H + 0.04, z * D); }
    box(W, 0.3, D * 0.12, "body", 0, H + 0.15, -D * 0.44); box(W * 0.34, 0.1, 0.02, "dark", 0, H + 0.18, -D * 0.375); for (const x of [-0.4, -0.29, 0.29, 0.4]) disc(0.03, 0.04, "steel", x * W, H + 0.18, -D * 0.37, true);
    box(W * 0.66, H * 0.3, 0.02, "oven", 0, H * 0.5, D / 2 + 0.005); box(W * 0.8, 0.035, 0.06, "steel", 0, H * 0.78, D / 2 + 0.04); }, // as the cook faces it: big burners front right and back left
  // vent hood: a flat rim, four sloping sides, and a square chimney against the
  // wall up to the ceiling, on its plywood panel
  oven_outlet_right: ({ W, H, D, box, canopy, disc }) => { box(W * 0.98, H * 1.06, 0.04, "plywood", 0, H * 0.5, -D / 2 + 0.02);
    box(W, 0.07, D, "steel", 0, 0.035, 0); canopy([W, D, 0], [W * 0.29, D * 0.42, -D * 0.29], 0.3, "steel", 0.07); box(W * 0.29, H - 0.37, D * 0.42, "steel", 0, 0.37 + (H - 0.37) / 2, -D * 0.29);
    for (let i = 0; i < 4; i++) disc(0.018, 0.02, "hot", W * (0.3 + i * 0.045), 0.035, D / 2 + 0.005, true); for (const x of [-0.27, 0.27]) disc(0.075, 0.02, "lamp", x * W, -0.006, D * 0.12); },
  griddle: ({ W, H, D, box }) => { box(W, H * 0.6, D, "dark", 0, H * 0.3, 0); box(W * 0.94, 0.03, D * 0.9, "hot", 0, H * 0.72, 0); for (const x of [-0.5, 0.5]) box(0.05, 0.05, D * 0.5, "dark", x * W, H * 0.6, 0); },
  microwave: ({ W, H, D, box }) => { box(W, H, D, "body", 0, H / 2, 0); box(W * 0.62, H * 0.68, 0.02, "hot", -W * 0.14, H / 2, D / 2 + 0.005); box(W * 0.2, H * 0.84, 0.02, "dark", W * 0.35, H / 2, D / 2 + 0.005); box(0.03, H * 0.7, 0.04, "steel", W * 0.205, H / 2, D / 2 + 0.03); },
  toaster: ({ W, H, D, box }) => { box(W, H * 0.9, D, "steel", 0, H * 0.5, 0); box(W * 1.03, H * 0.16, D * 1.04, "dark", 0, H * 0.08, 0); for (const z of [-0.2, 0.2]) box(W * 0.74, 0.03, D * 0.17, "hot", 0, H * 0.96, z * D); box(0.05, 0.05, 0.08, "dark", W * 0.53, H * 0.6, 0); },
  kettle: ({ W, H, cone, disc, ring, box }) => { disc(W * 0.52, 0.05, "hot", 0, 0.025, 0); cone(W * 0.3, W * 0.46, H * 0.78, "steel", 0, 0.05 + H * 0.39, 0); disc(W * 0.28, 0.04, "dark", 0, H * 0.88, 0); ring(H * 0.27, 0.025, "dark", W * 0.45, H * 0.52, 0); box(0.09, 0.05, 0.06, "steel", -W * 0.4, H * 0.72, 0); },
  kitchen_corner_outlets: ({ W, H, D, box, disc }) => { box(W, H, D, "dark", 0, H / 2, 0); box(W * 0.66, H * 0.6, 0.02, "hot", -W * 0.12, H * 0.5, D / 2 + 0.005); box(W * 0.62, 0.03, 0.05, "steel", -W * 0.12, H * 0.86, D / 2 + 0.03); for (const y of [0.25, 0.5, 0.75]) disc(0.035, 0.03, "steel", W * 0.36, y * H, D / 2 + 0.01, true); },
  dishwasher: ({ W, H, D, box }) => { H = 0.8; box(W, H, D, "steel", 0, H / 2, 0); box(W * 1.02, 0.05, D * 1.04, "wood", 0, 0.825, 0); box(W * 0.94, 0.06, 0.02, "hot", 0, H * 0.92, D / 2 + 0.005); box(W * 0.8, 0.035, 0.06, "dark", 0, H * 0.8, D / 2 + 0.04); },
  // the island's outlets: a pressure cooker stands on it in Chris's photo
  island_outlets: ({ W, H, D, box, disc }) => { box(W * 0.97, 0.8, D * 0.94, "cab", 0, 0.4, 0); box(W, 0.05, D, "wood", 0, 0.825, 0); disc(0.15, 0.26, "steel", W * 0.28, H + 0.16, 0); disc(0.16, 0.035, "hot", W * 0.28, H + 0.29, 0); disc(0.15, 0.07, "dark", W * 0.28, H + 0.33, 0); },
  washer: ({ W, H, D, box, disc }) => { box(W, H, D, "body", 0, H / 2, 0); box(W, 0.18, D * 0.16, "body", 0, H + 0.09, -D * 0.42); disc(0.04, 0.04, "steel", W * 0.25, H + 0.1, -D * 0.33, true);
    box(W * 0.78, 0.02, D * 0.6, "hot", 0, H + 0.002, D * 0.08); box(W * 0.75, 0.035, D * 0.575, "body", 0, H + 0.012, D * 0.08); box(W * 0.2, 0.02, 0.04, "steel", 0, H + 0.03, D * 0.35); }, // closed lid; its seam lights up
  dryer: ({ W, H, D, box, disc }) => { box(W, H, D, "body", 0, H / 2, 0); box(W, 0.18, D * 0.16, "body", 0, H + 0.09, -D * 0.42); disc(0.045, 0.04, "steel", W * 0.25, H + 0.1, -D * 0.33, true);
    box(W * 0.66, H * 0.56, 0.02, "hot", 0, H * 0.53, D / 2); box(W * 0.61, H * 0.51, 0.045, "body", 0, H * 0.53, D / 2 + 0.005); box(0.04, H * 0.16, 0.05, "steel", W * 0.25, H * 0.53, D / 2 + 0.04); }, // square front door
  water_heater: ({ W, H, cone, disc, box }) => { cone(W / 2, W / 2, H, "steel", 0, H / 2, 0); disc(W * 0.51, 0.03, "dark", 0, H * 0.06, 0); disc(W * 0.51, 0.07, "hot", 0, H * 0.9, 0); disc(W * 0.42, 0.04, "steel", 0, H + 0.02, 0);
    for (const x of [-0.2, 0.2]) disc(0.035, 0.22, "copper", x * W, H + 0.12, 0); for (const y of [0.3, 0.65]) box(0.16, 0.2, 0.04, "hot", 0, y * H, W / 2); },
  // a shelf rack: two PC towers below, the row of external drives, the network switch on top
  pc_closet: ({ W, H, D, box, disc }) => {
    for (const x of [-0.5, 0.5]) for (const z of [-0.5, 0.5]) box(0.03, H, 0.03, "steel", x * W, H / 2, z * D);
    for (const y of [0.03, 0.6, 0.86]) box(W, 0.025, D, "steel", 0, y * H, 0);
    for (const x of [-0.25, 0.25]) { box(W * 0.36, H * 0.48, D * 0.86, "dark", x * W, H * 0.29, 0); disc(W * 0.135, 0.02, "hot", x * W, H * 0.2, D * 0.435, true); disc(W * 0.115, 0.03, "dark", x * W, H * 0.2, D * 0.435, true); disc(W * 0.04, 0.04, "steel", x * W, H * 0.2, D * 0.435, true); box(W * 0.24, 0.018, 0.02, "hot", x * W, H * 0.38, D * 0.435); box(W * 0.24, 0.02, 0.02, "steel", x * W, H * 0.45, D * 0.435); box(0.03, 0.03, 0.02, "ledA", (x + 0.13) * W, H * 0.49, D * 0.44); }
    for (let i = 0; i < 6; i++) { box(W * 0.11, H * 0.19, D * 0.7, "dark", W * (-0.4 + i * 0.16), H * 0.71, 0.02); box(0.028, 0.045, 0.02, i % 2 ? "ledA" : "ledB", W * (-0.4 + i * 0.16), H * 0.66, D * 0.37 + 0.025); }
    box(W * 0.92, H * 0.09, D * 0.62, "body", 0, H * 0.92, D * 0.1); for (let i = 0; i < 8; i++) { box(W * 0.075, 0.035, 0.02, "dark", W * (-0.37 + i * 0.105), H * 0.915, D * 0.415); box(0.022, 0.02, 0.022, i % 3 ? "ledB" : "ledA", W * (-0.37 + i * 0.105), H * 0.952, D * 0.415); }
    for (const x of [-0.3, 0.3]) box(0.02, 0.24, 0.02, "dark", x * W, H * 0.96 + 0.12, -D * 0.12); box(W * 0.7, 0.05, D * 0.16, "dark", 0, H * 0.97, -D * 0.12); }, // router with antennas
  kitchen_fridge_unit: fridge(1), dining_fridge: fridge(-1), // the kitchen one was turned to face the stove on 2026-12-27
  laundry_freezer: chest, dining_freezer: chest, mudroom_freezer: chest,
  living_room_minisplit: split, master_minisplit: split,
  christmas_tree: ({ W, H, cone, disc }) => { disc(0.2, 0.05, "wood", 0, 0.025, 0); disc(0.05, 0.25, "wood", 0, 0.15, 0); for (const [r1, r2, y] of [[0.34, 0.58, 0.42], [0.25, 0.49, 0.74], [0.16, 0.38, 1.06], [0.08, 0.27, 1.36], [0.02, 0.17, 1.62]]) cone(r1, r2, 0.42, "fir", 0, y, 0, 18);
    cone(0.03, 0.12, 0.1, "straw", 0, 1.86, 0); cone(0.03, 0.055, 0.17, "robe", 0, 1.97, 0); disc(0.035, 0.05, "face", 0, 2.08, 0); cone(0.012, 0.037, 0.04, "robe", 0, 2.12, 0); }, // the caroler on top
};

function makeScene(canvas, labels, onPick, onView) {
  let renderer;
  try { renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true }); } catch (e) { return null; }
  const still = matchMedia("(prefers-reduced-motion: reduce)").matches;
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.shadowMap.enabled = true; renderer.shadowMap.type = THREE.PCFSoftShadowMap;
  renderer.toneMapping = THREE.ACESFilmicToneMapping; renderer.toneMappingExposure = 1.15;
  const scene = new THREE.Scene(), cam = new THREE.PerspectiveCamera(26, 1, 1, 200);
  const hemi = new THREE.HemisphereLight(0x9fb8e8, 0x1a1f2b, 1), sun = new THREE.DirectionalLight(0xbfd2ff, 1);
  sun.position.set(12, 18, 10); sun.castShadow = true; sun.shadow.mapSize.set(2048, 2048); sun.shadow.bias = -0.0008; sun.shadow.normalBias = 0.04;
  Object.assign(sun.shadow.camera, { left: -17, right: 17, top: 17, bottom: -17, near: 1, far: 50 });
  scene.add(hemi, sun);
  const mat = (color, o) => new THREE.MeshStandardMaterial({ color, roughness: 0.85, ...o });
  const box = (w, h, d, m, x, y, z) => { const b = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), m); b.position.set(x, y + h / 2, z); b.castShadow = b.receiveShadow = true; scene.add(b); return b; };

  // glow sprite texture
  const gc = document.createElement("canvas"); gc.width = gc.height = 128;
  const g2 = gc.getContext("2d"), gr = g2.createRadialGradient(64, 64, 0, 64, 64, 64);
  gr.addColorStop(0, "rgba(255,255,255,1)"); gr.addColorStop(.18, "rgba(255,255,255,.5)"); gr.addColorStop(.5, "rgba(255,255,255,.12)"); gr.addColorStop(1, "rgba(255,255,255,0)");
  g2.fillStyle = gr; g2.fillRect(0, 0, 128, 128);
  const glowTex = new THREE.CanvasTexture(gc);
  const glow = (color, s) => { const p = new THREE.Sprite(new THREE.SpriteMaterial({ map: glowTex, color, blending: THREE.AdditiveBlending, depthWrite: false, depthTest: false, transparent: true, toneMapped: false })); p.scale.setScalar(s); scene.add(p); return p; };

  // ground, fading out into the page
  const fc = document.createElement("canvas"); fc.width = fc.height = 256;
  const f2 = fc.getContext("2d"), fr = f2.createRadialGradient(128, 128, 50, 128, 128, 128);
  fr.addColorStop(0, "#fff"); fr.addColorStop(1, "#000"); f2.fillStyle = fr; f2.fillRect(0, 0, 256, 256);
  const ground = new THREE.Mesh(new THREE.CircleGeometry(21, 64), mat(0x35425a, { alphaMap: new THREE.CanvasTexture(fc), transparent: true }));
  ground.rotation.x = -Math.PI / 2; ground.position.y = -0.36; ground.receiveShadow = true; scene.add(ground);
  const slab = mat(0x4a5468), block = (x1, y1, x2, y2, h, m, y = 0) => box((x2 - x1) / S3, h, (y2 - y1) / S3, m, SX((x1 + x2) / 2), y, SZ((y1 + y2) / 2));
  block(-0.5, 4.2, 19.3, 42.1, 0.35, slab, -0.36); block(19.3, 0, 37, 42.1, 0.35, slab, -0.36);

  // rooms
  const wallM = mat(0xc9cedb), lit = {};
  const wall = (x1, y1, x2, y2, h = 1.5) => { const t = 0.22; block(Math.min(x1, x2) - t, Math.min(y1, y2) - t, Math.max(x1, x2) + t, Math.max(y1, y2) + t, h, wallM); };
  for (const [id, r] of Object.entries(ROOMS)) {
    const [x1, z1, x2, z2] = r.box, cx = (x1 + x2) / 2, cz = (z1 + z2) / 2;
    {
      const m = mat(0x93805f);
      const f = new THREE.Mesh(new THREE.PlaneGeometry(x2 - x1, z2 - z1), m);
      f.rotation.x = -Math.PI / 2; f.position.set(cx, 0.01, cz); f.receiveShadow = true; f.userData.room = id; scene.add(f);
      lit[id] = { mesh: f };
    }
    r.anchor = new THREE.Vector3(cx, 0.2, cz + 0.35);
  }
  // outer walls: low on the south side so the view in stays open
  wall(0.5, 41.15, 36.05, 41.15, 1.75); wall(0.5, 5.2, 0.5, 41.15); wall(36.05, 1, 36.05, 35.4); wall(36.05, 38.4, 36.05, 41.15);
  wall(0.5, 5.2, 19.8, 5.2, 0.5); wall(19.8, 1, 36.05, 1, 0.5); wall(19.8, 1, 19.8, 5.2, 0.5);
  // inner walls; the ones cut low would hide a counter or the closet
  wall(0.5, 32.65, 6.1, 32.65, 0.8); wall(8.6, 32.65, 13, 32.65, 0.8); wall(15.8, 32.65, 36, 32.65);
  wall(10.3, 32.65, 10.3, 41); wall(22.1, 32.65, 22.1, 35.7); wall(22.1, 38.2, 22.1, 41);
  wall(19, 23.8, 19, 29.1); wall(19, 19, 19, 21); wall(24.4, 23.8, 24.4, 29.1); wall(24.4, 19, 24.4, 21);
  wall(19, 29.1, 24.4, 29.1); wall(24.4, 29.1, 28, 29.1, 0.55); wall(28, 29.1, 28, 32.6, 0.55);
  wall(0.5, 18.95, 11, 18.95, 0.8); wall(16.1, 18.95, 24.4, 18.95); wall(27.5, 18.95, 36, 18.95);
  wall(19.8, 12.3, 19.8, 18.95); wall(19.8, 8.7, 19.8, 9.4); wall(19.8, 9.05, 36, 9.05);
  // windows
  const glass = new THREE.MeshStandardMaterial({ color: 0xa9cdf2, emissive: 0x7fb0e6, emissiveIntensity: 0.35, transparent: true, opacity: 0.75, roughness: 0.2 });
  const pane = (x1, y1, x2, y2, y = 0.6, h = 0.8) => { block(x1, y1, x2, y2, h, glass, y).castShadow = false; };
  pane(0.2, 24.3, 0.8, 27); pane(0.2, 11, 0.8, 13.8); pane(12.8, 40.85, 16.7, 41.45, 0.75); pane(23.5, 40.85, 29.9, 41.45, 0.75);
  pane(35.75, 28.6, 36.35, 30.6); pane(35.75, 21.4, 36.35, 23.9); pane(35.75, 12.6, 36.35, 15.4);
  for (const [a, b] of [[6, 7.8], [7.95, 11.85], [12, 13.8]]) pane(a, 5.1, b, 5.3, 0.5);
  block(0.75, 33.1, 1.2, 34.8, 0.8, mat(0x5b6577), 0.5); // breaker panel: where the power comes in
  // counters, fixtures and a little furniture for scale
  const cab = mat(CABINET), top = mat(BUTCHER), oak = mat(0x8a5f3a), soft = mat(0x55637c), white = mat(0xdfe5ee), black = mat(0x1d2127, { roughness: 0.6 }), seam = mat(0x2a1a13);
  // a run of base cabinets under butcher block; doors: [side the doors face, count]
  const cabinets = (x1, y1, x2, y2, face, n) => {
    block(x1, y1, x2, y2, 0.8, cab); block(x1 - 0.06, y1 - 0.06, x2 + 0.06, y2 + 0.06, 0.05, top, 0.8);
    for (let i = 1; i < n; i++) { const f = i / n; if (face === "e") block(x2 - 0.02, y1 + (y2 - y1) * f - 0.05, x2 + 0.03, y1 + (y2 - y1) * f + 0.05, 0.7, seam, 0.05); else { const y = face === "n" ? y2 : y1; block(x1 + (x2 - x1) * f - 0.05, y - 0.03, x1 + (x2 - x1) * f + 0.05, y + 0.03, 0.7, seam, 0.05); } }
  };
  cabinets(0.75, 23.3, 2.75, 28.35, "e", 3); cabinets(0.75, 19.15, 2.75, 21.3, "e", 1); cabinets(2.75, 19.15, 8.8, 21.1, "n", 4); // sink run, corner, toaster run
  cabinets(0.75, 31, 2.75, 32.4, "e", 1); cabinets(11.2, 30.3, 12.9, 32.4, "s", 1); cabinets(7.75, 25.05, 11.5, 27, "n", 3);      // right of the stove, microwave stand, peninsula leg
  block(8.8, 19.15, 10.8, 21.1, 1.45, cab); block(9.77, 21.08, 9.85, 21.14, 1.35, seam, 0.05);                                  // tall pantry
  block(1, 24.4, 2.4, 26.9, 0.03, white, 0.84); block(1.15, 24.6, 2.25, 25.55, 0.012, mat(0xaab3c0), 0.866); block(1.15, 25.75, 2.25, 26.7, 0.012, mat(0xaab3c0), 0.866); block(0.9, 25.55, 1.1, 25.75, 0.3, black, 0.85); // double sink, faucet
  // living room, north wall: TV with the stereo shelf above, west of the kitchen opening
  // The TV leans back and the shelf is shallower than life, so both read from above.
  const tvM = mat(0x1b2330, { roughness: 0.75, emissive: 0x6fb4ff, emissiveIntensity: 0 }), stereoM = mat(0x2c333d, { emissive: 0xffa23a, emissiveIntensity: 0 });
  block(4.2, 18.75, 10, 19.15, 1.0, wallM);
  const tv = new THREE.Group(); tv.position.set(SX(7.2), 0.3, SZ(17.75)); tv.rotation.x = -0.5; scene.add(tv);
  for (const [w, h, d, m, z] of [[1.22, 0.7, 0.05, black, 0], [1.14, 0.62, 0.02, tvM, 0.025]]) { const p = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), m); p.position.set(0, 0.35, z); p.castShadow = true; tv.add(p); }
  const tvGlow = glow(0x6fb4ff, 2.4), stereoGlow = glow(0xffa23a, 0.9); tvGlow.position.set(SX(7.2), 0.7, SZ(17.4)); stereoGlow.position.set(SX(7.2), 1.12, SZ(18.4)); tvGlow.material.opacity = stereoGlow.material.opacity = 0;
  block(5.3, 18.2, 9.1, 18.75, 0.03, white, 0.99);
  const speaker = mat(0x3a241b); for (const x of [5.75, 8.65]) { block(x - 0.3, 18.2, x + 0.3, 18.72, 0.27, speaker, 1.02); for (const [y, q] of [[1.1, 0.07], [1.22, 0.038]]) { const c = new THREE.Mesh(new THREE.CylinderGeometry(q, q, 0.02, 20), black); c.rotation.x = Math.PI / 2; c.position.set(SX(x), y, SZ(18.18)); scene.add(c); } }
  block(6.35, 18.2, 8.05, 18.72, 0.12, black, 1.02); block(6.5, 18.15, 7.3, 18.22, 0.045, stereoM, 1.06); for (const x of [7.55, 7.8]) block(x - 0.07, 18.15, x + 0.07, 18.22, 0.045, mat(0x7d8794), 1.06);
  // wood stove, angled into the northwest corner, pipe up to its ceiling box
  const stove = new THREE.Group(); stove.position.set(SX(2.35), 0, SZ(17.2)); stove.rotation.y = Math.PI / 4; stove.scale.setScalar(0.74); scene.add(stove);
  const sb = (w, h, d, m, x, y, z) => { const p = new THREE.Mesh(new THREE.BoxGeometry(w, h, d), m); p.position.set(x, y + h / 2, z); p.castShadow = p.receiveShadow = true; stove.add(p); };
  sb(0.95, 0.03, 0.95, mat(0x59606c), 0, 0, 0.05); sb(0.66, 0.62, 0.6, black, 0, 0.2, 0); sb(0.74, 0.05, 0.68, black, 0, 0.8, 0); for (const x of [-0.27, 0.27]) for (const z of [-0.24, 0.24]) sb(0.06, 0.2, 0.06, black, x, 0, z);
  sb(0.44, 0.34, 0.03, mat(0x4a3a30, { roughness: 0.2 }), -0.02, 0.34, 0.31); sb(0.03, 0.14, 0.05, mat(0x9aa2ae), 0.25, 0.44, 0.32);
  const pipe = new THREE.Mesh(new THREE.CylinderGeometry(0.09, 0.09, 1.7, 20), black); pipe.position.set(0, 1.68, -0.12); pipe.castShadow = true; stove.add(pipe); sb(0.42, 0.13, 0.42, black, 0, 2.5, -0.12);
  block(19.3, 26.4, 24.1, 28.8, 0.4, white); block(19.7, 26.8, 23.7, 28.4, 0.02, mat(0x8f9bb0), 0.4); block(19.3, 24.3, 20, 25.8, 0.62, white); block(20, 24.5, 21.5, 25.6, 0.34, white); block(21.7, 19.3, 24.1, 21, 0.7, white);
  block(7, 5.7, 13.2, 8.3, 0.42, soft); block(30.6, 25.6, 35, 32.2, 0.4, soft); block(27.9, 9.4, 35.7, 13, 0.4, soft);
  block(19.4, 29.4, 24.2, 32.3, 0.06, mat(0x2a3040), 0.02);                                          // the stairwell
  const table = new THREE.Mesh(new THREE.CylinderGeometry(0.75, 0.75, 0.1, 28), oak); table.position.set(SX(18.2), 0.7, SZ(37)); table.castShadow = true; scene.add(table);
  block(17.8, 36.6, 18.6, 37.4, 0.65, oak);

  // trees
  const treeM = mat(0x2c4348), trunk = mat(0x3b3230);
  for (const [x, z, s] of [[9.6, -7.2, 1.25], [11.6, 2.2, 1.5], [2.4, -11.2, 1.2], [-11, 3.4, 1.15]]) {
    box(0.2 * s, 0.7 * s, 0.2 * s, trunk, x, -0.36, z);
    for (let i = 0; i < 3; i++) { const c = new THREE.Mesh(new THREE.ConeGeometry((1.1 - i * 0.27) * s, 1.35 * s, 7), treeM); c.position.set(x, (0.75 + i * 0.72) * s, z); c.castShadow = true; scene.add(c); }
  }
  // Air from the mini splits, drawn the way HVAC and wind diagrams do it: one
  // smooth, unbroken sheet that is colored at the louver and fades to nothing,
  // with fine lines gliding along it, all at one steady speed. Nothing starts or
  // stops in view. Warm air is pushed down and runs along the floor; cool air
  // is thrown out high and settles. A few hairlines carry on through the
  // doorways, just enough to show where the air goes.
  const DRIFT = { // plan feet, through real door openings
    living_room_minisplit: [
      [[8, 9.6], [12, 14], [13.6, 19], [14.2, 25], [14.4, 32.7], [16.5, 36.5]], [[9, 10], [11.5, 14.5], [12.4, 19], [10.8, 25], [7.6, 31], [6.4, 36.5]],
      [[9, 8.6], [14.5, 9.4], [19.9, 10.8], [25, 12.4], [30, 15]], [[9, 7.8], [14.5, 7.3], [19.9, 6.9], [25, 5.4], [31, 4.4]]],
    master_minisplit: [
      [[29.5, 25.4], [26.5, 23], [22, 22.4], [18, 22.4], [14, 23.6]], [[29.5, 24.6], [26.8, 21.5], [26, 18.9], [26.6, 15.4], [30.5, 13.2]]] };
  // The vent hood runs the same drawing backwards: air gathers from the room and
  // over the burners, brightening as it is pulled up into the canopy.
  function air(id, parent, W, D) {
    const inward = !DRIFT[id], u = { t: { value: 0 }, power: { value: 0 }, color: { value: new THREE.Color(0x8fd0ff) } };
    const shader = frag => new THREE.ShaderMaterial({ uniforms: u, transparent: true, depthWrite: false, side: THREE.DoubleSide,
      vertexShader: "attribute vec2 lane; varying vec2 q, L; void main(){ q = uv; L = lane; gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0); }",
      fragmentShader: `uniform float t, power; uniform vec3 color; varying vec2 q, L;
        void main(){ float side = 1.0 - pow(abs(q.y * 2.0 - 1.0), 2.0), a; ${frag} gl_FragColor = vec4(color, a * power);
          #include <colorspace_fragment>
        }` });
    // the sheet: soft across its width, strongest at the louver, faint broad bands moving outward
    const sheetM = inward ? shader("a = pow(side, 1.3) * pow(q.x, 1.5) * (1.0 - smoothstep(0.93, 1.0, q.x)) * (0.34 + 0.05 * sin(q.x * 16.0 - t * 5.0 + sin(q.y * 7.0) * 0.8));")
      : shader("a = pow(side, 1.3) * pow(1.0 - q.x, 1.25) * smoothstep(0.0, 0.04, q.x) * (0.46 + 0.05 * sin(q.x * 16.0 - t * 5.0 + sin(q.y * 7.0) * 0.8));");
    // a line: a long tail behind a soft head; two per lane so one is always in view
    const lineM = inward ? shader("float p = fract(q.x * L.y - t + L.x); a = side * pow(p, 1.6) * (1.0 - smoothstep(0.9, 1.0, p)) * smoothstep(0.0, 0.3, q.x) * (1.0 - smoothstep(0.94, 1.0, q.x)) * (0.25 + 0.6 * q.x);")
      : shader("float p = fract(q.x * L.y - t + L.x); a = side * pow(p, 1.6) * (1.0 - smoothstep(0.9, 1.0, p)) * smoothstep(0.0, 0.08, q.x) * pow(1.0 - q.x, 0.9) * 0.75;");
    const driftM = shader("float p = fract(q.x * L.y - t * 0.5 + L.x); a = side * pow(p, 1.4) * (1.0 - smoothstep(0.82, 1.0, p)) * smoothstep(0.0, 0.15, q.x) * smoothstep(1.0, 0.6, q.x) * 0.17;");
    const strip = (rows, m, holder) => { // rows of [left, right, along, lane, repeats]
      const pos = [], uv = [], lane = [], idx = []; let base = 0;
      for (const row of rows) { row.pts.forEach(([l, c], k) => { const f = k / (row.pts.length - 1); pos.push(...l, ...c); uv.push(f, 0, f, 1); lane.push(row.lane, row.rep, row.lane, row.rep); if (k) { const i = base + k * 2; idx.push(i - 2, i - 1, i, i - 1, i + 1, i); } }); base += row.pts.length * 2; }
      const g = new THREE.BufferGeometry(); g.setAttribute("position", new THREE.Float32BufferAttribute(pos, 3)); g.setAttribute("uv", new THREE.Float32BufferAttribute(uv, 2)); g.setAttribute("lane", new THREE.Float32BufferAttribute(lane, 2)); g.setIndex(idx);
      const mesh = new THREE.Mesh(g, m); mesh.renderOrder = 2; mesh.visible = false; mesh.frustumCulled = false; holder.add(mesh); return mesh;
    };
    // height above the unit's base along the throw; the unit hangs 0.95 up
    const THROW = { heat: [[0.02, 0], [-0.22, 0.35], [-0.42, 0.95], [-0.47, 1.9], [-0.48, 3.4]], cool: [[0.06, 0], [0.1, 0.6], [0.04, 1.4], [-0.16, 2.4], [-0.4, 3.6]] }, K = 40, sets = {};
    if (inward) { delete THROW.heat; THROW.cool = [[-0.42, 2.1], [-0.5, 1.4], [-0.5, 0.75], [-0.38, 0.15], [0.02, -0.42 * D]]; } // from the room, over the burners, up
    for (const way in THROW) {
      const c = new THREE.CatmullRomCurve3(THROW[way].map(([y, z]) => new THREE.Vector3(0, y, D / 2 + z)));
      const at = (x, f) => { const p = c.getPoint(f); const o = inward ? 1 - f : f; return [x * W * (inward ? 0.8 + o * 1.1 : 1 + f * 0.9), p.y, p.z - Math.abs(x) * o * o * 0.9]; }; // x: -0.5..0.5 across, spreading
      const sheet = []; const S2 = 14; // the sheet in slices, so it can bow at the edges
      for (let i = 0; i < S2; i++) sheet.push([i / S2 - 0.5, (i + 1) / S2 - 0.5]);
      const m1 = strip(sheet.map(([a, b]) => ({ lane: 0, rep: 1, pts: Array.from({ length: K + 1 }, (_, k) => [at(a, k / K), at(b, k / K)]) })), sheetM, parent);
      const uvA = m1.geometry.attributes.uv; sheet.forEach(([a, b], i) => { for (let k = 0; k <= K; k++) { const j = (i * (K + 1) + k) * 2; uvA.setY(j, a + 0.5); uvA.setY(j + 1, b + 0.5); } });
      const N = 9, m2 = strip(Array.from({ length: N }, (_, i) => { const x = (i + 0.5) / N - 0.5, w = 0.017; return { lane: (i * 0.382) % 1, rep: 1.15, pts: Array.from({ length: K + 1 }, (_, k) => { const f = k / K, l = at(x - w, f), r = at(x + w, f); l[1] += 0.02; r[1] += 0.02; return [l, r]; }) }; }), lineM, parent);
      sets[way] = [m1, m2];
    }
    const n = new THREE.Vector3(), drift = strip((DRIFT[id] || []).flatMap((path, j) => [-1, 1].map(o => { const c = new THREE.CatmullRomCurve3(path.map(([x, y]) => new THREE.Vector3(SX(x), 0.5, SZ(y))), false, "centripetal");
      return { lane: (j * 0.31 + o * 0.21 + 1) % 1, rep: 1, pts: Array.from({ length: 61 }, (_, k) => { const f = k / 60, p = c.getPointAt(f); c.getTangentAt(f, n); const at2 = s => [p.x - n.z * s, p.y, p.z + n.x * s], off = o * (0.12 + f * 0.1); return [at2(off - 0.035), at2(off + 0.035)]; }) }; })), driftM, scene);
    return { on: false, force: 0, power: 0, way: inward ? "cool" : "heat", u,
      step(dt) {
        this.power += ((this.on ? 1 : 0) - this.power) * Math.min(1, dt * 1.5); if (!this.on && this.power < 0.01) this.power = 0;
        for (const w in sets) for (const m of sets[w]) m.visible = this.power > 0 && w === this.way; drift.visible = this.power > 0;
        u.t.value += dt * (0.2 + this.force * 0.14); u.power.value = this.power * (0.75 + this.force * 0.25);
      } };
  }

  // appliances: dull when idle, glowing in their group's color when running
  const devs = {}, airs = [];
  const ledA = mat(0x0c1a12, { emissive: 0x35ff8a, emissiveIntensity: 2 }), ledB = mat(0x0c141f, { emissive: 0x3aa8ff, emissiveIntensity: 2 });
  for (const d of DEVICES) if (d.at) {
    const g = new THREE.Group(), color = new THREE.Color(GROUPS[d.group][1]); g.position.set(...d.at); scene.add(g);
    const parts = APPLIANCES[d.id], turned = d.face === "e" || d.face === "w";
    g.rotation.y = { s: 0, e: Math.PI / 2, n: Math.PI, w: -Math.PI / 2 }[d.face];
    const body = mat(0xc6cbd5, { emissive: color, emissiveIntensity: 0, roughness: 0.55 });          // the cabinet: a faint tint when on
    const hot = mat(0x20262f, { emissive: ELEMENTS.includes(d.id) ? 0xff4a14 : d.id === "pc_closet" ? 0x2f9dff : color, emissiveIntensity: 0, roughness: 0.4 });             // burners, windows, slots: these light up
    const el = d.id === "stove" ? Object.fromEntries(["small", "large", "small2", "large2", "oven"].map(e => [e, mat(0x20262f, { emissive: 0xff3d0c, emissiveIntensity: 0, roughness: 0.4 })])) : null;
    const lamp = mat(0x8d949e, { emissive: 0xffdfae, emissiveIntensity: 0 }); // the hood's own lights
    const M = { ...el, fir: mat(0x1f4a32), straw: mat(0xb8954a), robe: mat(0xb3202c), face: mat(0xe2b594), lamp, body, hot, dark: mat(0x272d37, { roughness: 0.5 }), steel: mat(0x9aa2ae, { roughness: 0.35 }), wood: mat(BUTCHER), cab: mat(CABINET), plywood: mat(0x9a7348), ledA, ledB, copper: mat(0xb0714a) };
    const add = (geo, m, x, y, z) => { const p = new THREE.Mesh(geo, M[m]); p.position.set(x, y, z); p.castShadow = p.receiveShadow = true; g.add(p); return p; };
    const [W, H, D] = turned ? [d.size[2], d.size[1], d.size[0]] : d.size;
    // front faces +z, width along x, y up from the base
    parts({ W, H, D,
      box: (w, h, t, m, x, y, z) => add(new THREE.BoxGeometry(w, h, t), m, x, y, z),
      disc: (rad, h, m, x, y, z, front) => { const p = add(new THREE.CylinderGeometry(rad, rad, h, 24), m, x, y, z); if (front) p.rotation.x = Math.PI / 2; return p; },
      cone: (r1, r2, h, m, x, y, z, sides = 20) => add(new THREE.CylinderGeometry(r1, r2, h, sides), m, x, y, z),
      // a four-sided frustum: [width, depth, z offset] at the bottom and the top
      canopy: ([bw, bd, bz], [tw, td, tz], h, m, y) => { const q = (w, d, z, yy) => [[-w / 2, yy, z + d / 2], [w / 2, yy, z + d / 2], [w / 2, yy, z - d / 2], [-w / 2, yy, z - d / 2]], B = q(bw, bd, bz, 0), T = q(tw, td, tz, h), v = [];
        for (let i = 0; i < 4; i++) { const j = (i + 1) % 4; v.push(...B[i], ...B[j], ...T[j], ...B[i], ...T[j], ...T[i]); }
        const geo = new THREE.BufferGeometry(); geo.setAttribute("position", new THREE.Float32BufferAttribute(v, 3)); geo.computeVertexNormals(); return add(geo, m, 0, y, 0); },
      coil: (rad, tube, m, x, y, z) => { const p = add(new THREE.TorusGeometry(rad, tube, 6, 28), m, x, y, z); p.rotation.x = Math.PI / 2; return p; },
      ring: (rad, tube, m, x, y, z) => add(new THREE.TorusGeometry(rad, tube, 8, 20), m, x, y, z),
    });
    const s = glow(GROUPS[d.group][1], 1); s.position.set(d.at[0], d.at[1] + H, d.at[2]);
    devs[d.id] = { body, hot, s, el };
    if (el) for (const [e, x, z, q] of [["small", -0.23, 0.26, 1], ["large", 0.23, 0.26, 1.35], ["large2", -0.23, -0.12, 1.35], ["small2", 0.23, -0.12, 1], ["oven", 0, 0.62, 1.7]]) { // a small halo per element
      const h = glow(0xff5a1e, q * 0.75), p = new THREE.Vector3(x * W, e === "oven" ? H * 0.5 : H + 0.06, z * D).applyEuler(g.rotation); h.position.copy(p.add(g.position)); el[e].halo = h; h.material.opacity = 0; }
    if (d.id.endsWith("minisplit")) { devs[d.id].air = air(d.id, g, W, D); airs.push(devs[d.id].air); }
    if (d.id === "christmas_tree") {
      // From Chris's photo (2026-12-24): white lights deep in the branches, small
      // colored ones out at the tips, glowing poinsettias over the upper half.
      const outer = y => Math.max(0.05, 0.6 * (1 - (y - 0.2) / 1.62)); // the tree's radius at a height
      const string = (n, y0, y1, depth, size, map, colors, o) => {
        const pos = [], col = [], c = new THREE.Color();
        for (let i = 0; i < n; i++) { const y = y0 + (y1 - y0) * Math.pow((i + 0.5) / n, 1.25), a = i * 2.39996 + n, q = outer(y) * depth; pos.push(Math.cos(a) * q, y, Math.sin(a) * q); c.setHex(colors[(i * 7) % colors.length]); col.push(c.r, c.g, c.b); }
        const geo = new THREE.BufferGeometry(); geo.setAttribute("position", new THREE.Float32BufferAttribute(pos, 3)); geo.setAttribute("color", new THREE.Float32BufferAttribute(col, 3));
        const p = new THREE.Points(geo, new THREE.PointsMaterial({ map, size, vertexColors: true, transparent: true, depthWrite: false, toneMapped: false, ...o })); p.renderOrder = 2; g.add(p); return p.material;
      };
      const fl = document.createElement("canvas"); fl.width = fl.height = 64; const fx = fl.getContext("2d"); fx.translate(32, 32);
      for (let ring = 0; ring < 2; ring++) for (let i = 0; i < 6; i++) { fx.save(); fx.rotate((i + ring / 2) * Math.PI / 3); fx.fillStyle = ring ? "#fff" : "#c8c8c8"; fx.beginPath(); fx.ellipse(0, ring ? -11 : -17, ring ? 5 : 7, ring ? 10 : 14, 0, 0, 7); fx.fill(); fx.restore(); }
      const add2 = { blending: THREE.AdditiveBlending };
      const white = string(110, 0.26, 1.7, 1.0, 0.3, glowTex, [0xffd796, 0xffe3b4], { ...add2, depthTest: false });
      const tips = string(56, 0.24, 1.25, 1.13, 0.34, glowTex, [0xff2a2a, 0x28ff5a, 0x3a7bff, 0xffa21f, 0xff3fb0], add2);
      const flowers = string(19, 0.85, 1.66, 1.24, 0.21, new THREE.CanvasTexture(fl), [0xffffff], {});
      const halo = string(19, 0.85, 1.66, 1.24, 0.4, glowTex, [0xff2350], add2);
      const warm = new THREE.PointLight(0xffb45e, 0, 3.6, 1.4); warm.position.set(0, 0.8, 0.8); g.add(warm);
      devs[d.id].lit = on => { white.opacity = on ? 0.75 : 0; tips.opacity = on ? 1 : 0; halo.opacity = on ? 0.8 : 0; flowers.color.setHex(on ? 0xff3358 : 0x8c1c2c); warm.intensity = on ? 2.4 : 0; };
    }
    if (d.id === "oven_outlet_right") {
      // its light: a soft cone down to the cooktop, and real light on what is below
      const fall = 0.56, beam = new THREE.Mesh(new THREE.CylinderGeometry(0.3, 0.52, fall, 32, 1, true), new THREE.ShaderMaterial({ uniforms: { on: { value: 0 } }, transparent: true, depthWrite: false, side: THREE.DoubleSide, blending: THREE.AdditiveBlending,
        vertexShader: "varying float h; varying vec3 n, e; void main(){ h = uv.y; vec4 p = modelViewMatrix * vec4(position, 1.0); n = normalMatrix * normal; e = -p.xyz; gl_Position = projectionMatrix * p; }",
        fragmentShader: "uniform float on; varying float h; varying vec3 n, e; void main(){ float rim = abs(dot(normalize(n), normalize(e))); gl_FragColor = vec4(1.0, 0.85, 0.6, on * 0.5 * pow(h, 1.2) * pow(rim, 1.5)); }" }));
      beam.scale.set(W * 0.95, 1, D * 1.05); beam.position.set(0, -fall / 2, D * 0.08); beam.renderOrder = 3; beam.visible = false; g.add(beam);
      const shine = new THREE.PointLight(0xffd9a3, 0, 2.6, 1.5); shine.position.set(0, -0.08, D * 0.12); g.add(shine);
      devs[d.id].light = on => { beam.visible = on; beam.material.uniforms.on.value = on ? 1 : 0; lamp.emissiveIntensity = on ? 2.2 : 0; shine.intensity = on ? 1.6 : 0; }; devs[d.id].draw = air(d.id, g, W, D); airs.push(devs[d.id].draw); }
  }
  renderer.shadowMap.autoUpdate = false; renderer.shadowMap.needsUpdate = true;

  // labels
  const tags = {};
  for (const [id, r] of Object.entries(ROOMS)) if (!r.mute) {
    const b = document.createElement("button"); b.className = "lab"; b.onclick = () => onPick(id); labels.append(b); tags[id] = b;
  }

  const names = {};
  for (const d of DEVICES) if (d.at) { const b = document.createElement("div"); b.className = "lab dev"; b.hidden = true; labels.append(b); names[d.id] = b; }

  // Ceiling lights that can be told apart on the lighting clamp: a real light
  // for the room, a bright bulb, and a lift to the floor it stands over.
  const lamps = {};
  for (const [id, room, x, y, reach, strength, size] of [["sink", "kitchen", 3, 25.6, 3, 2.6, 0.8], ["kitchen", "kitchen", 10.5, 25.4, 5, 5, 1.1], ["bathroom", "bathroom", 21.8, 24.6, 2.9, 2.9, 0.8], ["bedroom", "master", 30, 24.6, 4.6, 5, 1.1],
    ["laundry", "laundry", 6.2, 37, 3.4, 3.6, 0.9], ["dining", "dining", 16.6, 37, 4, 4.6, 1.1], ["mudroom", "mudroom", 29, 37.2, 4.4, 4.4, 0.9]]) {
    const l = new THREE.PointLight(0xffd9a8, 0, reach, 1.3); l.position.set(SX(x), 1.75, SZ(y)); scene.add(l);
    const bulb = glow(0xffdfb4, size); bulb.position.copy(l.position); bulb.material.opacity = 0;
    lamps[id] = { l, bulb, strength, floor: lit[room].mesh.material };
  }

  // The two sconces over the master bed, on the wall shared with the mudroom.
  const brass = mat(0xa88a55), sconce = mat(0xd9d2c4, { emissive: 0xffd9a0, emissiveIntensity: 0 }), sconceGlow = [];
  for (const x of [31.4, 34.8]) { block(x - 0.12, 32.25, x + 0.12, 32.45, 0.16, brass, 1.02); block(x - 0.26, 31.85, x + 0.26, 32.3, 0.2, sconce, 1.12); const h = glow(0xffd9a0, 0.8); h.position.set(SX(x), 1.24, SZ(31.9)); h.material.opacity = 0; sconceGlow.push(h); }
  const bedside = new THREE.PointLight(0xffd3a0, 0, 2.6, 1.4); bedside.position.set(SX(33.1), 1.3, SZ(31.3)); scene.add(bedside);

  const media = {}; // the TV and stereo have no watts, only on or off
  for (const [id, name, x, y, z, below] of [["stereo", "Stereo", 7.2, 1.32, 18.4], ["tv", "TV", 7.2, 0.35, 17.2, true]]) { const b = document.createElement("div"); b.className = "lab dev"; b.hidden = true; labels.append(b); media[id] = { b, name, on: false, below, p: new THREE.Vector3(SX(x), y, SZ(z)) }; }

  // power -> 0..1, log scale: 5 W is dark, 5 kW is full
  const level = w => Math.max(0, Math.min(1, Math.log10(Math.max(w, 1) / 5) / 3));
  let W = {}, target = {}, modes = {}, elements = {}, az = innerWidth < 760 ? 0.16 : 0.36, azT = az, az0 = az, mine = 1, mineT = 1, panX = 0, panZ = 0, el = 0, elT = null, wide = 1, zoom = 1, zoomT = 1, room3 = null, H = 1, WW = 1;
  function resize() {
    WW = canvas.clientWidth; H = canvas.clientHeight; if (!WW || !H) return;
    renderer.setSize(WW, H, false); cam.aspect = WW / H;
    const narrow = WW < 760;
    // Desktop: house right of the big number. Phone: house below it.
    if (narrow) cam.setViewOffset(WW, H, 0, -H * 0.15, WW, H); else cam.setViewOffset(WW, H, -WW * Math.min(0.1, 90 / WW), -H * 0.05, WW, H);
    wide = narrow ? 15.6 / cam.aspect / 0.5 * 1.13 : Math.max(39, 58 / cam.aspect);
    cam.updateProjectionMatrix(); dirty = true;
  }
  let blink = 0, dirty = true, seen = true, last = 0;
  const v = new THREE.Vector3(), look = new THREE.Vector3(), lookT = new THREE.Vector3();
  const put = (el, dy) => { el.style.transform = `translate(${((v.x + 1) / 2 * WW).toFixed(1)}px,${((1 - v.y) / 2 * H).toFixed(1)}px) translate(-50%,${dy})`; };
  // picking a room moves the camera in and names what is there
  function aim() {
    const b = room3 && ROOMS[room3].box;
    if (b) lookT.set((b[0] + b[2]) / 2, 0.4, (b[1] + b[3]) / 2 - (WW < 760 ? 1.1 : 0)); else lookT.set(0, 0, 0);
    lookT.x += panX; lookT.z += panZ;
    zoomT = b ? Math.max(b[2] - b[0], (b[3] - b[1]) * 1.1) / 12 * (WW < 760 ? 1.12 : 1.25) : 1;
  }
  const el0 = () => WW < 760 ? 0.98 : 0.82; // how steeply the camera looks down
  function place() {
    if (elT === null) el = elT = el0(); 
    const far = wide * zoom * mine;
    cam.position.set(look.x + Math.sin(az) * Math.cos(el) * far, look.y + Math.sin(el) * far, look.z + Math.cos(az) * Math.cos(el) * far);
    cam.lookAt(look); cam.updateMatrixWorld();
    for (const d of DEVICES) if (d.at && d.room === room3) { v.set(d.at[0], d.at[1] + d.size[1] + 0.15, d.at[2]).project(cam); put(names[d.id], d.below ? "75%" : "-100%"); }
    if (room3 === "living") for (const k in media) { v.copy(media[k].p).project(cam); put(media[k].b, media[k].below ? "10%" : "-100%"); }
    for (const id in tags) {
      v.copy(ROOMS[id].anchor).project(cam);
      put(tags[id], "-50%");
    }
  }
  function paint() {
    // Room brightness is daylight only (Chris, 2026-12-24): power shows on the
    // appliances, and the lights that can be recognized light their rooms.
    for (const d of DEVICES) { const o = devs[d.id]; if (!o) continue; const w = W[d.id] || 0, k = w > (d.standby || 4) ? level(w) : 0;
      o.body.emissiveIntensity = k * k * 0.12 + k * (d.group === "cold" ? 0.45 : 0.1); o.hot.emissiveIntensity = k ? 0.8 + k * 1.3 : 0;
      o.s.material.opacity = k && !o.air ? 0.12 + k * 0.4 : 0; o.s.scale.setScalar(0.7 + k * k * 2.6);
      if (o.lit) { o.s.material.opacity = 0; o.lit(w > 50); }
      if (o.el) { o.s.material.opacity = 0; for (const e in o.el) { // "preheat" is the oven at full power
        const x = e === "oven" ? Math.max(elements.oven || 0, elements.preheat || 0) : elements[e] || 0, on = x > 0 ? 0.35 + 0.65 * Math.min(1, x * 1.6) : 0; o.el[e].emissiveIntensity = on * 1.5; o.el[e].halo.material.opacity = on * 0.6; } }
      if (o.draw) { const on = w > 60; if (on !== o.draw.on) { o.draw.on = on; if (still) o.draw.power = on ? 1 : 0; } o.draw.force = Math.min(1, w / 220); }
      if (o.air) { const way = modes[d.id], on = w > 60 && (way === "heat" || way === "cool");
        if (on !== o.air.on) { o.air.on = on; if (still) { o.air.power = on ? 1 : 0; } } o.air.force = k; if (on) o.air.way = way; o.air.u.color.value.setHex(way === "cool" ? 0x3aa8ff : 0xff4a14);
        o.hot.emissive.setHex(way === "cool" ? 0x3aa8ff : 0xff4a14); o.body.emissive.copy(o.hot.emissive); if (!on) o.hot.emissiveIntensity = 0; } }
  }
  function frame(t) {
    requestAnimationFrame(frame);
    if (!seen || document.hidden || t - last < 30) return;
    const dt = Math.min(0.1, (t - last) / 1000); last = t;
    let moving = false;
    for (const k in target) { const a = W[k] || 0, b = target[k]; if (Math.abs(a - b) > 0.5) { W[k] = still ? b : a + (b - a) * Math.min(1, dt * 5); moving = true; } else W[k] = b; }
    if (Math.abs(az - azT) > 0.001) { az += (azT - az) * Math.min(1, dt * 9); dirty = true; }
    const e = still ? 1 : Math.min(1, dt * 6);
    if (elT !== null && Math.abs(el - elT) > 0.001) { el += (elT - el) * Math.min(1, dt * 9); dirty = true; }
    if (Math.abs(mine - mineT) > 0.002) { mine += (mineT - mine) * e; dirty = true; }
    if (Math.abs(zoom - zoomT) > 0.002 || look.distanceTo(lookT) > 0.01) { zoom += (zoomT - zoom) * e; look.lerp(lookT, e); dirty = true; }
    if (moving || dirty) paint();
    let blowing = false;
    if (!still && t - blink > 260) { blink = t; for (const l of [ledA, ledB]) l.emissiveIntensity = (W.pc_closet || 0) > 20 ? (Math.random() < 0.25 ? 0.5 : 2.4) : 0; dirty = true; } // activity lights: four frames a second
    for (const a of airs) if (a.on || a.power) { a.step(still ? 0 : dt); blowing = !still; }
    if (!moving && !dirty && !blowing) return; // nothing changed: the GPU rests
    if (dirty) place(); dirty = false;
    renderer.render(scene, cam);
  }
  // One finger sideways spins the house all the way round, and
  // up and down still scrolls the page. Two fingers pinch to zoom and drag to move.
  let px = null, moved = 0, pinch = null;
  const view = () => { aim(); dirty = true; onView(Math.abs(mineT - 1) > 0.03 || panX || panZ || Math.abs(azT - az0) > 0.05 || (elT !== null && Math.abs(elT - el0()) > 0.03)); };
  const zoomBy = f => { mineT = Math.max(0.3, Math.min(1.25, mineT * f)); view(); };
  const perPx = () => 2 * wide * zoom * mine * Math.tan(13 * Math.PI / 180) / H, lim = q => Math.max(-6, Math.min(6, q));
  const slide = (dx, dy) => { const u = perPx(); dx *= u; dy *= u / 0.8; panX = lim(panX - dx * Math.cos(az) - dy * Math.sin(az)); panZ = lim(panZ + dx * Math.sin(az) - dy * Math.cos(az)); };
  // A mouse has no second finger, so it gets its own set: drag turns and tilts,
  // right-drag (or Shift) moves, the wheel zooms toward the pointer. Decided per
  // event, not per device, so a laptop with both a touch screen and a mouse works.
  let py = 0, move = false;
  canvas.onpointerdown = e => { px = e.clientX; py = e.clientY; moved = 0; move = e.pointerType === "mouse" && (e.button === 2 || e.shiftKey); if (e.pointerType === "mouse") e.preventDefault(); };
  canvas.oncontextmenu = e => e.preventDefault();
  addEventListener("pointermove", e => {
    if (px === null || pinch) return; const dx = e.clientX - px, dy = e.clientY - py; px = e.clientX; py = e.clientY; moved += Math.abs(dx) + (e.pointerType === "mouse" ? Math.abs(dy) : 0);
    if (move) slide(dx, dy); else { azT -= dx * 0.007; if (e.pointerType === "mouse") elT = Math.max(0.35, Math.min(1.45, elT + dy * 0.005)); }
    view(); });
  addEventListener("pointerup", () => { px = null; }); addEventListener("pointercancel", () => { px = null; });
  const cast = new THREE.Raycaster(), floor = new THREE.Plane(new THREE.Vector3(0, 1, 0), 0), under = new THREE.Vector3();
  canvas.parentElement.addEventListener("wheel", e => {
    // Fully zoomed out, scrolling down moves the page on to the charts.
    if (e.deltaY > 0 && mineT >= 1 || e.shiftKey) return;
    e.preventDefault();
    const step = Math.max(-60, Math.min(60, e.deltaY * (e.deltaMode === 1 ? 20 : 1))), was = mineT, f = Math.exp(step * (e.ctrlKey ? 0.01 : 0.0035)), r = canvas.getBoundingClientRect();
    mineT = Math.max(0.3, Math.min(1, mineT * f)); const k = 1 - mineT / was;
    if (k > 0) { cast.setFromCamera(new THREE.Vector2((e.clientX - r.left) / r.width * 2 - 1, 1 - (e.clientY - r.top) / r.height * 2), cam); if (cast.ray.intersectPlane(floor, under)) { panX = lim(panX + (under.x - look.x) * k); panZ = lim(panZ + (under.z - look.z) * k); } }
    else if (mineT > 0.97) panX = panZ = 0; else { panX *= 1 + k; panZ *= 1 + k; } // ease back to center on the way out
    view(); }, { passive: false });
  const two = t => ({ d: Math.hypot(t[0].clientX - t[1].clientX, t[0].clientY - t[1].clientY), x: (t[0].clientX + t[1].clientX) / 2, y: (t[0].clientY + t[1].clientY) / 2 });
  const stage = canvas.parentElement; // the room labels sit over the canvas, so listen on both
  stage.addEventListener("touchstart", e => { if (e.touches.length === 2) { pinch = two(e.touches); moved = 99; e.preventDefault(); } }, { passive: false });
  stage.addEventListener("touchmove", e => {
    if (!pinch || e.touches.length !== 2) return; e.preventDefault();
    const n = two(e.touches); slide(n.x - pinch.x, n.y - pinch.y);
    zoomBy(pinch.d / Math.max(20, n.d)); pinch = n;
  }, { passive: false });
  const lift = e => { if (e.touches.length < 2) { pinch = null; px = null; } };
  stage.addEventListener("touchend", lift); stage.addEventListener("touchcancel", lift);
  const ray = new THREE.Raycaster();
  canvas.onclick = e => { if (moved > 6) return; const r = canvas.getBoundingClientRect();
    ray.setFromCamera(new THREE.Vector2((e.clientX - r.left) / r.width * 2 - 1, 1 - (e.clientY - r.top) / r.height * 2), cam);
    const h = ray.intersectObjects(Object.values(lit).map(l => l.mesh))[0]; if (h && !ROOMS[h.object.userData.room].mute) onPick(h.object.userData.room); };
  new ResizeObserver(resize).observe(canvas); new IntersectionObserver(x => { seen = x[0].isIntersecting; }).observe(canvas);
  resize(); requestAnimationFrame(frame);
  return {
    tags, names, zoomBy,
    reset() { mineT = 1; panX = panZ = 0; elT = el0(); azT = az0 + Math.round((azT - az0) / (2 * Math.PI)) * 2 * Math.PI; az0 = azT; view(); },
    focus(id) { if (id === room3) return; room3 = id; panX = panZ = 0; mineT = 1; aim(); for (const d of DEVICES) if (d.at) names[d.id].hidden = d.room !== id; for (const k in tags) tags[k].hidden = !!id; for (const k in media) media[k].b.hidden = id !== "living"; dirty = true; },
    playing(state) { for (const k in media) { const m = media[k]; m.on = !!state[k]; m.b.innerHTML = m.name + (m.on ? `<b><span>${k === "tv" ? "playing" : "on"}</span></b>` : ""); m.b.classList.toggle("off", !m.on); }
      tvM.emissiveIntensity = media.tv.on ? 1.1 : 0; tvGlow.material.opacity = media.tv.on ? 0.32 : 0; stereoM.emissiveIntensity = media.stereo.on ? 2.6 : 0; stereoGlow.material.opacity = media.stereo.on ? 0.55 : 0; dirty = true; },
    lights(on) {
      const over = on.sconces ? 1 : 0; sconce.emissiveIntensity = over * 1.6; bedside.intensity = over * 1.5; for (const h of sconceGlow) h.material.opacity = over * 0.7;
      const lift = new Map(); for (const k in lamps) { const p = lamps[k], is = !on[k] ? 0 : k === "bathroom" ? Math.min(1.4, 0.12 + on[k] / 16) : k === "dining" ? 0.1 + 0.95 * on[k] / 38.4 : 1; // both have a dimmer
        p.l.intensity = is * p.strength; p.bulb.material.opacity = Math.min(0.85, is * 0.75); lift.set(p.floor, (lift.get(p.floor) || 0) + is * 0.09); }
      for (const [m, x] of lift) { m.emissive.setHex(0xffb870); m.emissiveIntensity = x; } dirty = true; },
    hoodLight(on) { devs.oven_outlet_right.light(on); dirty = true; },
    set(watts, splitModes, stove) { target = { ...watts }; modes = splitModes; elements = stove || {}; dirty = true; },
    // day: 0 night .. 1 full day
    daylight(d) { hemi.intensity = 0.8 + d * 1.25; sun.intensity = 0.55 + d * 1.9; sun.color.setHex(0xa9c1ff).lerp(new THREE.Color(0xffe6c4), d); dirty = true; },
  };
}
