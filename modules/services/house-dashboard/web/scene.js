/* The house as a cutaway model. Rooms light up with the watts they are using;
   appliances glow, brighter the more they draw.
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
  { id: "living_room_minisplit", name: "Living room mini split", short: "Mini split", room: "living", group: "heat", at: [1.1, 0.95, 8.3], size: [0.8, 0.36, 3.2], defrost: "living_room_mini_split_defrosting" },
  { id: "master_minisplit", name: "Master mini split", short: "Mini split", room: "master", group: "heat", at: [35.4, 0.95, 26.2], size: [0.8, 0.36, 2.9], defrost: "master_mini_split_defrosting" },
  // Still called "camper" in Home Assistant. The clamp moved to R11 (garage)
  // on 2026-12-20: a steady ~85 W resistive load, taken to be a heat tape.
  { id: "camper", name: "Garage heat tape", room: null, group: "heat", at: null },
  { id: "water_heater", name: "Water heater", room: "laundry", group: "water", at: [4.7, 0, 34.2], size: [1.95, 1.4, 1.95], round: true },
  { id: "stove", name: "Stove and oven", short: "Stove", room: "kitchen", group: "home", at: [1.85, 0, 29.65], size: [2.2, 0.88, 2.5] },
  { id: "microwave", below: true, name: "Microwave", room: "kitchen", group: "home", at: [12, 0.85, 31.5], size: [1.7, 0.36, 1.3] },
  { id: "kettle", below: true, name: "Kettle", room: "kitchen", group: "home", at: [6, 0.85, 19.9], size: [0.75, 0.34, 0.75], round: true },
  { id: "toaster", name: "Toaster", room: "kitchen", group: "home", at: [7.7, 0.85, 19.9], size: [1.2, 0.26, 0.9] },
  { id: "dishwasher", name: "Dishwasher", room: "kitchen", group: "home", at: [1.75, 0, 22.3], size: [2, 0.82, 2] },
  { id: "island_outlets", name: "Island outlets", short: "Island", room: "kitchen", group: "home", at: [6.75, 0, 26.9], size: [2, 0.85, 3.7] },
  { id: "kitchen_corner_outlets", name: "Kitchen corner outlets", short: "Corner outlets", room: "kitchen", group: "home", at: [2.3, 0.85, 20], size: [1.9, 0.4, 1.2] },
  { id: "oven_outlet_right", name: "Behind-oven outlet", room: "kitchen", group: "home", at: null },
  { id: "dryer", name: "Dryer", room: "laundry", group: "home", at: [2.05, 0, 36.7], size: [2.5, 0.9, 2.45] },
  { id: "washer", name: "Washer", room: "laundry", group: "home", at: [2.05, 0, 39.4], size: [2.5, 0.9, 2.45] },
  { id: "kitchen_fridge_unit", name: "Kitchen fridge", short: "Fridge", room: "kitchen", group: "cold", at: [9.95, 0, 31.05], size: [2.6, 1.4, 2.5], run: "kitchen_fridge_compressor" },
  { id: "dining_fridge", name: "Dining fridge", short: "Fridge", room: "dining", group: "cold", at: [11.8, 0, 34.7], size: [2.5, 1.42, 2.4], temp: "dining_fridge" },
  { id: "laundry_freezer", name: "Laundry freezer", short: "Freezer", room: "laundry", group: "cold", at: [8.9, 0, 38.5], size: [2, 0.8, 4] },
  { id: "dining_freezer", name: "Dining freezer", short: "Freezer", room: "dining", group: "cold", at: [11.75, 0, 38.6], size: [2.3, 0.8, 4] },
  { id: "mudroom_freezer", name: "Mudroom freezer", short: "Freezer", room: "mudroom", group: "cold", at: [32.6, 0, 34.1], size: [4.6, 0.8, 2.2] },
  { id: "pc_closet", name: "Network closet", room: "master", group: "rest", at: [26.4, 0.55, 30.8], size: [2.4, 0.85, 2.2] },
  { id: "master_bath_outlets_only", name: "Master and bath outlets", room: "master", group: "rest", at: null },
  { id: "unmonitored", name: "Everything else", room: null, group: "rest", at: null },
];
for (const d of DEVICES) if (d.at) { d.at = [SX(d.at[0]), d.at[1], SZ(d.at[2])]; d.size = [d.size[0] / S3, d.size[1], d.size[2] / S3]; }
const GROUPS = {
  rest: ["Always on and other", "#56647a"], cold: ["Fridges and freezers", "#8a7be0"], heat: ["Heating", "#d97036"],
  water: ["Hot water", "#3f8fd6"], home: ["Kitchen and laundry", "#b08a1e"],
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
      const m = mat(0x7d7466, { emissive: 0xff9a45, emissiveIntensity: 0 });
      const f = new THREE.Mesh(new THREE.PlaneGeometry(x2 - x1, z2 - z1), m);
      f.rotation.x = -Math.PI / 2; f.position.set(cx, 0.01, cz); f.receiveShadow = true; f.userData.room = id; scene.add(f);
      lit[id] = { floor: m, mesh: f };
      if (!r.mute) { const l = new THREE.PointLight(0xffb066, 0, 7, 1.6); l.position.set(cx, 1.7, cz); scene.add(l); lit[id].light = l; }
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
  const counter = mat(0x6f665b), soft = mat(0x55637c), white = mat(0xdfe5ee);
  block(0.75, 23.3, 2.75, 28.35, 0.85, counter); block(1, 24.4, 2.4, 26.9, 0.05, white, 0.84); block(0.75, 19.15, 2.75, 21.3, 0.85, counter);
  block(2.75, 19.15, 8.8, 21.1, 0.85, counter); block(8.8, 19.15, 10.8, 21.1, 1.45, counter);        // toaster run, pantry
  block(7.75, 25.05, 11.5, 27, 0.85, counter); block(11.3, 30.5, 12.9, 32.3, 0.85, counter);         // peninsula leg, microwave stand
  block(19.4, 24, 21.7, 28.8, 0.4, white); block(22.2, 26.8, 23.6, 28.8, 0.35, white); block(21.7, 19.3, 24.1, 21, 0.7, white);
  block(7, 5.7, 13.2, 8.3, 0.42, soft); block(30.6, 25.6, 35, 32.2, 0.4, soft); block(27.9, 9.4, 35.7, 13, 0.4, soft);
  block(19.4, 29.4, 24.2, 32.3, 0.06, mat(0x2a3040), 0.02);                                          // the stairwell
  const table = new THREE.Mesh(new THREE.CylinderGeometry(0.75, 0.75, 0.1, 28), counter); table.position.set(SX(18.2), 0.7, SZ(37)); table.castShadow = true; scene.add(table);
  block(17.8, 36.6, 18.6, 37.4, 0.65, counter);

  // trees
  const treeM = mat(0x2c4348), trunk = mat(0x3b3230);
  for (const [x, z, s] of [[9.6, -7.2, 1.25], [11.6, 2.2, 1.5], [2.4, -11.2, 1.2], [-11, 3.4, 1.15]]) {
    box(0.2 * s, 0.7 * s, 0.2 * s, trunk, x, -0.36, z);
    for (let i = 0; i < 3; i++) { const c = new THREE.Mesh(new THREE.ConeGeometry((1.1 - i * 0.27) * s, 1.35 * s, 7), treeM); c.position.set(x, (0.75 + i * 0.72) * s, z); c.castShadow = true; scene.add(c); }
  }
  // appliances: dull when idle, glowing in their group's color when running
  const devs = {};
  for (const d of DEVICES) {
    if (d.at) {
      const m = mat(0x8791a4, { emissive: new THREE.Color(GROUPS[d.group][1]), emissiveIntensity: 0, roughness: 0.6 });
      let mesh;
      if (d.round) { mesh = new THREE.Mesh(new THREE.CylinderGeometry(d.size[0] / 2, d.size[0] / 2, d.size[1], 20), m); mesh.position.set(d.at[0], d.at[1] + d.size[1] / 2, d.at[2]); mesh.castShadow = true; scene.add(mesh); }
      else mesh = box(...d.size, m, ...d.at);
      const s = glow(GROUPS[d.group][1], 1); s.position.set(d.at[0], d.at[1] + d.size[1], d.at[2]);
      devs[d.id] = { m, s };
    }
  }
  renderer.shadowMap.autoUpdate = false; renderer.shadowMap.needsUpdate = true;

  // labels
  const tags = {};
  for (const [id, r] of Object.entries(ROOMS)) if (!r.mute) {
    const b = document.createElement("button"); b.className = "lab"; b.onclick = () => onPick(id); labels.append(b); tags[id] = b;
  }

  const names = {};
  for (const d of DEVICES) if (d.at) { const b = document.createElement("div"); b.className = "lab dev"; b.hidden = true; labels.append(b); names[d.id] = b; }

  // power -> 0..1, log scale: 5 W is dark, 5 kW is full
  const level = w => Math.max(0, Math.min(1, Math.log10(Math.max(w, 1) / 5) / 3));
  let W = {}, target = {}, az = innerWidth < 760 ? 0.16 : 0.36, azT = az, az0 = az, mine = 1, mineT = 1, panX = 0, panZ = 0, wide = 1, zoom = 1, zoomT = 1, room3 = null, H = 1, WW = 1;
  function resize() {
    WW = canvas.clientWidth; H = canvas.clientHeight; if (!WW || !H) return;
    renderer.setSize(WW, H, false); cam.aspect = WW / H;
    const narrow = WW < 760;
    // Desktop: house right of the big number. Phone: house below it.
    if (narrow) cam.setViewOffset(WW, H, 0, -H * 0.15, WW, H); else cam.setViewOffset(WW, H, -WW * Math.min(0.1, 90 / WW), -H * 0.05, WW, H);
    wide = narrow ? 15.6 / cam.aspect / 0.5 * 1.13 : Math.max(39, 58 / cam.aspect);
    cam.updateProjectionMatrix(); dirty = true;
  }
  let dirty = true, seen = true, last = 0;
  const v = new THREE.Vector3(), look = new THREE.Vector3(), lookT = new THREE.Vector3();
  const put = (el, dy) => { el.style.transform = `translate(${((v.x + 1) / 2 * WW).toFixed(1)}px,${((1 - v.y) / 2 * H).toFixed(1)}px) translate(-50%,${dy})`; };
  // picking a room moves the camera in and names what is there
  function aim() {
    const b = room3 && ROOMS[room3].box;
    if (b) lookT.set((b[0] + b[2]) / 2, 0.4, (b[1] + b[3]) / 2 - (WW < 760 ? 1.1 : 0)); else lookT.set(0, 0, 0);
    lookT.x += panX; lookT.z += panZ;
    zoomT = b ? Math.max(b[2] - b[0], (b[3] - b[1]) * 1.1) / 12 * (WW < 760 ? 1.12 : 1.25) : 1;
  }
  function place() {
    const el = WW < 760 ? 0.98 : 0.82;
    const far = wide * zoom * mine;
    cam.position.set(look.x + Math.sin(az) * Math.cos(el) * far, look.y + Math.sin(el) * far, look.z + Math.cos(az) * Math.cos(el) * far);
    cam.lookAt(look); cam.updateMatrixWorld();
    for (const d of DEVICES) if (d.at && d.room === room3) { v.set(d.at[0], d.at[1] + d.size[1] + 0.15, d.at[2]).project(cam); put(names[d.id], d.below ? "75%" : "-100%"); }
    for (const id in tags) {
      v.copy(ROOMS[id].anchor).project(cam);
      put(tags[id], "-50%");
    }
  }
  function paint() {
    const room = {}; for (const d of DEVICES) if (d.room) room[d.room] = (room[d.room] || 0) + (W[d.id] || 0);
    for (const id in lit) { const k = level(room[id] || 0); lit[id].floor.emissiveIntensity = k * k * 0.42; if (lit[id].light) lit[id].light.intensity = k * k * 18; }
    for (const d of DEVICES) { const o = devs[d.id]; if (!o) continue; const w = W[d.id] || 0, k = w > 4 ? level(w) : 0;
      { o.m.emissiveIntensity = k * k * 1.3 + k * 0.5; o.s.material.opacity = k ? 0.3 + k * 0.7 : 0; o.s.scale.setScalar(0.8 + k * k * 5); } }
  }
  function frame(t) {
    requestAnimationFrame(frame);
    if (!seen || document.hidden || t - last < 30) return;
    const dt = Math.min(0.1, (t - last) / 1000); last = t;
    let moving = false;
    for (const k in target) { const a = W[k] || 0, b = target[k]; if (Math.abs(a - b) > 0.5) { W[k] = still ? b : a + (b - a) * Math.min(1, dt * 5); moving = true; } else W[k] = b; }
    if (Math.abs(az - azT) > 0.001) { az += (azT - az) * Math.min(1, dt * 9); dirty = true; }
    const e = still ? 1 : Math.min(1, dt * 6);
    if (Math.abs(mine - mineT) > 0.002) { mine += (mineT - mine) * e; dirty = true; }
    if (Math.abs(zoom - zoomT) > 0.002 || look.distanceTo(lookT) > 0.01) { zoom += (zoomT - zoom) * e; look.lerp(lookT, e); dirty = true; }
    if (moving || dirty) paint();
    if (!moving && !dirty) return; // nothing changed: the GPU rests
    if (dirty) place(); dirty = false;
    renderer.render(scene, cam);
  }
  // One finger sideways (or the mouse) spins the house all the way round, and
  // up and down still scrolls the page. Two fingers pinch to zoom and drag to move.
  let px = null, moved = 0, pinch = null;
  const view = () => { aim(); dirty = true; onView(Math.abs(mineT - 1) > 0.03 || panX || panZ || Math.abs(azT - az0) > 0.05); };
  const zoomBy = f => { mineT = Math.max(0.3, Math.min(1.25, mineT * f)); view(); };
  canvas.onpointerdown = e => { px = e.clientX; moved = 0; };
  addEventListener("pointermove", e => { if (px === null || pinch) return; azT -= (e.clientX - px) * 0.007; moved += Math.abs(e.clientX - px); px = e.clientX; view(); });
  addEventListener("pointerup", () => { px = null; }); addEventListener("pointercancel", () => { px = null; });
  const two = t => ({ d: Math.hypot(t[0].clientX - t[1].clientX, t[0].clientY - t[1].clientY), x: (t[0].clientX + t[1].clientX) / 2, y: (t[0].clientY + t[1].clientY) / 2 });
  const stage = canvas.parentElement; // the room labels sit over the canvas, so listen on both
  stage.addEventListener("touchstart", e => { if (e.touches.length === 2) { pinch = two(e.touches); moved = 99; e.preventDefault(); } }, { passive: false });
  stage.addEventListener("touchmove", e => {
    if (!pinch || e.touches.length !== 2) return; e.preventDefault();
    const n = two(e.touches), u = 2 * wide * zoom * mine * Math.tan(13 * Math.PI / 180) / H, dx = (n.x - pinch.x) * u, dy = (n.y - pinch.y) * u / 0.8, lim = q => Math.max(-6, Math.min(6, q));
    panX = lim(panX - dx * Math.cos(az) - dy * Math.sin(az)); panZ = lim(panZ + dx * Math.sin(az) - dy * Math.cos(az));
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
    reset() { mineT = 1; panX = panZ = 0; azT = az0 + Math.round((azT - az0) / (2 * Math.PI)) * 2 * Math.PI; az0 = azT; view(); },
    focus(id) { if (id === room3) return; room3 = id; panX = panZ = 0; mineT = 1; aim(); for (const d of DEVICES) if (d.at) names[d.id].hidden = d.room !== id; for (const k in tags) tags[k].hidden = !!id; dirty = true; },
    set(watts) { target = { ...watts }; dirty = true; },
    // day: 0 night .. 1 full day
    daylight(d) { hemi.intensity = 0.5 + d * 1.35; sun.intensity = 0.55 + d * 1.9; sun.color.setHex(0xa9c1ff).lerp(new THREE.Color(0xffe6c4), d); dirty = true; },
  };
}
