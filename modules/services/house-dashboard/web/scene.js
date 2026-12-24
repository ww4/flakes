/* The house as a cutaway model. Rooms light up with the watts they are using;
   pulses run from the service drop to whatever is on.
   x runs west to east, z north to south, 1 unit is about 3 ft. Positions
   inside a room are approximate. */
"use strict";
const ROOMS = {
  laundry: { name: "Laundry", box: [-6, -6, -2.2, -2.6], temp: "laundry" },
  dining: { name: "Dining", box: [-2.2, -6, 1.6, -2.6] },
  mudroom: { name: "Mudroom", box: [1.6, -6, 6, -2.6] },
  kitchen: { name: "Kitchen", box: [-6, -2.6, -1.6, 1.8] },
  bathroom: { name: "Bathroom", box: [-1.6, -2.6, 1.4, 1.8], mute: true },
  master: { name: "Master", box: [1.4, -2.6, 6, 0.2], temp: "master_bedroom" },
  kids: { name: "Kids", box: [1.4, 0.2, 6, 2.6], mute: true },
  living: { name: "Living room", box: [-6, 1.8, -0.2, 6], temp: "living_room" },
  hall: { name: "", box: [-0.2, 1.8, 1.4, 6], mute: true },
  playroom: { name: "Playroom", box: [1.4, 2.6, 6, 6], mute: true },
  camper: { name: "Camper", box: [-10.4, 0.4, -8.0, 5.4], outside: true },
};
// at: [x, y, z] of the middle of the base; size: [w, h, d]
const DEVICES = [
  { id: "living_room_minisplit", name: "Living room mini split", room: "living", group: "heat", at: [-4, 0.95, 1.98], size: [1.3, 0.36, 0.26], defrost: "living_room_mini_split_defrosting" },
  { id: "master_minisplit", name: "Master mini split", room: "master", group: "heat", at: [4.6, 0.95, -2.42], size: [1.3, 0.36, 0.26], defrost: "master_mini_split_defrosting" },
  { id: "camper", name: "Camper", room: "camper", group: "heat", at: null, defrost: "camper_mini_split_defrosting" },
  { id: "water_heater", name: "Water heater", room: "laundry", group: "water", at: [-5.4, 0, -5.4], size: [0.62, 1.35, 0.62], round: true },
  { id: "stove", name: "Stove and oven", room: "kitchen", group: "home", at: [-5.5, 0, -0.6], size: [0.75, 0.85, 0.85] },
  { id: "microwave", name: "Microwave", room: "kitchen", group: "home", at: [-5.5, 0.85, 0.5], size: [0.5, 0.35, 0.6] },
  { id: "kettle", name: "Kettle", room: "kitchen", group: "home", at: [-5.5, 0.85, 1.3], size: [0.26, 0.32, 0.26], round: true },
  { id: "toaster", name: "Toaster", room: "kitchen", group: "home", at: [-4.6, 0.85, 1.5], size: [0.42, 0.26, 0.28] },
  { id: "dishwasher", name: "Dishwasher", room: "kitchen", group: "home", at: [-5.5, 0, -1.5], size: [0.75, 0.82, 0.75] },
  { id: "island_outlets", name: "Island outlets", room: "kitchen", group: "home", at: [-3.5, 0, -0.4], size: [0.9, 0.8, 1.7] },
  { id: "kitchen_corner_outlets", name: "Kitchen corner outlets", room: "kitchen", group: "home", at: null },
  { id: "oven_outlet_right", name: "Behind-oven outlet", room: "kitchen", group: "home", at: null },
  { id: "dryer", name: "Dryer", room: "laundry", group: "home", at: [-4.4, 0, -5.5], size: [0.8, 0.9, 0.75] },
  { id: "washer", name: "Washer", room: "laundry", group: "home", at: [-3.5, 0, -5.5], size: [0.8, 0.9, 0.75] },
  { id: "kitchen_fridge_unit", name: "Kitchen fridge", room: "kitchen", group: "cold", at: [-2.1, 0, -2.1], size: [0.8, 1.5, 0.75], run: "kitchen_fridge_compressor" },
  { id: "dining_fridge", name: "Dining fridge", room: "dining", group: "cold", at: [-1.7, 0, -5.4], size: [0.75, 1.45, 0.75], temp: "dining_fridge" },
  { id: "laundry_freezer", name: "Laundry freezer", room: "laundry", group: "cold", at: [-2.7, 0, -3.8], size: [0.75, 0.75, 1.5] },
  { id: "dining_freezer", name: "Dining freezer", room: "dining", group: "cold", at: [0.4, 0, -5.45], size: [1.7, 0.75, 0.8] },
  { id: "mudroom_freezer", name: "Mudroom freezer", room: "mudroom", group: "cold", at: [3.6, 0, -3.1], size: [1.9, 0.8, 0.8] },
  { id: "pc_closet", name: "Network closet", room: "master", group: "rest", at: [1.9, 0, -0.4], size: [0.7, 1.2, 0.7] },
  { id: "master_bath_outlets_only", name: "Master and bath outlets", room: "master", group: "rest", at: null },
  { id: "unmonitored", name: "Everything else", room: null, group: "rest", at: null },
];
const GROUPS = {
  rest: ["Always on and other", "#56647a"], cold: ["Fridges and freezers", "#8a7be0"], heat: ["Heating", "#d97036"],
  water: ["Hot water", "#3f8fd6"], home: ["Kitchen and laundry", "#b08a1e"],
};

function makeScene(canvas, labels, onPick) {
  let renderer;
  try { renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true }); } catch (e) { return null; }
  const still = matchMedia("(prefers-reduced-motion: reduce)").matches;
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.shadowMap.enabled = true; renderer.shadowMap.type = THREE.PCFSoftShadowMap;
  renderer.toneMapping = THREE.ACESFilmicToneMapping; renderer.toneMappingExposure = 1.15;
  const scene = new THREE.Scene(), cam = new THREE.PerspectiveCamera(26, 1, 1, 200);
  const hemi = new THREE.HemisphereLight(0x9fb8e8, 0x1a1f2b, 1), sun = new THREE.DirectionalLight(0xbfd2ff, 1);
  sun.position.set(-14, 17, 9); sun.castShadow = true; sun.shadow.mapSize.set(2048, 2048); sun.shadow.bias = -0.0008; sun.shadow.normalBias = 0.04;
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
  const glow = (color, s) => { const p = new THREE.Sprite(new THREE.SpriteMaterial({ map: glowTex, color, blending: THREE.AdditiveBlending, depthWrite: false, transparent: true, toneMapped: false })); p.scale.setScalar(s); scene.add(p); return p; };

  // ground, fading out into the page
  const fc = document.createElement("canvas"); fc.width = fc.height = 256;
  const f2 = fc.getContext("2d"), fr = f2.createRadialGradient(128, 128, 50, 128, 128, 128);
  fr.addColorStop(0, "#fff"); fr.addColorStop(1, "#000"); f2.fillStyle = fr; f2.fillRect(0, 0, 256, 256);
  const ground = new THREE.Mesh(new THREE.CircleGeometry(21, 64), mat(0x35425a, { alphaMap: new THREE.CanvasTexture(fc), transparent: true }));
  ground.rotation.x = -Math.PI / 2; ground.position.y = -0.36; ground.receiveShadow = true; scene.add(ground);
  box(12.7, 0.35, 12.7, mat(0x4a5468), 0, -0.36, 0);

  // rooms
  const wallM = mat(0xc9cedb), lit = {};
  const wall = (x1, z1, x2, z2, h = 1.5) => { const t = 0.14; box(Math.abs(x2 - x1) + t, h, Math.abs(z2 - z1) + t, wallM, (x1 + x2) / 2, 0, (z1 + z2) / 2); };
  for (const [id, r] of Object.entries(ROOMS)) {
    const [x1, z1, x2, z2] = r.box, cx = (x1 + x2) / 2, cz = (z1 + z2) / 2;
    if (!r.outside) {
      const m = mat(0x7d7466, { emissive: 0xff9a45, emissiveIntensity: 0 });
      const f = new THREE.Mesh(new THREE.PlaneGeometry(x2 - x1, z2 - z1), m);
      f.rotation.x = -Math.PI / 2; f.position.set(cx, 0.01, cz); f.receiveShadow = true; f.userData.room = id; scene.add(f);
      lit[id] = { floor: m, mesh: f };
      if (!r.mute) { const l = new THREE.PointLight(0xffb066, 0, 7, 1.6); l.position.set(cx, 1.7, cz); scene.add(l); lit[id].light = l; }
    }
    r.anchor = new THREE.Vector3(cx, r.outside ? 2.1 : 0.2, cz + (r.outside ? 0 : 0.35));
  }
  // outer walls: low at the front (south) so the view in stays open
  wall(-6, -6, 6, -6, 1.75); wall(-6, -6, -6, 6, 1.5); wall(6, -6, 6, 6, 1.5); wall(-6, 6, 6, 6, 0.55);
  // inner walls, with gaps for doorways
  wall(-6, -2.6, -3.6, -2.6); wall(-2.5, -2.6, 0, -2.6); wall(1, -2.6, 6, -2.6);
  wall(-2.2, -6, -2.2, -3.7); wall(1.6, -6, 1.6, -3.7);
  wall(-1.6, -2.6, -1.6, 1.8); wall(1.4, -2.6, 1.4, -1.2); wall(1.4, -0.3, 1.4, 1.2);
  wall(1.4, 0.2, 6, 0.2); wall(1.4, 2.6, 6, 2.6); wall(-6, 1.8, -3, 1.8); wall(-1.6, 1.8, 0.4, 1.8); wall(1.4, 3.6, 1.4, 6);
  // counters and a little furniture for scale
  const counter = mat(0x6f665b), soft = mat(0x55637c);
  box(0.75, 0.85, 2.2, counter, -5.5, 0, 0.75); box(1.2, 0.85, 0.7, counter, -4.55, 0, 1.4);
  box(2.4, 0.42, 0.9, soft, -3.2, 0, 5.1); box(2.4, 0.85, 0.25, soft, -3.2, 0, 5.55);
  box(1.7, 0.4, 1.5, soft, 4.7, 0, -0.75); box(1.5, 0.4, 0.8, soft, 5, 0, 1.9); box(1.2, 0.5, 0.8, counter, -0.3, 0, -3.9);

  // camper, parked outside
  const camM = mat(0xb9c0cf), camW = mat(0x30394a, { emissive: 0xffb066, emissiveIntensity: 0 });
  box(2.3, 1.7, 4.6, camM, -9.2, 0.1, 2.9); box(2.36, 0.2, 4.66, mat(0x8794ad), -9.2, 0.55, 2.9);
  box(2.34, 0.5, 1.3, camW, -9.2, 1.0, 1.9); box(2.34, 0.5, 1.1, camW, -9.2, 1.0, 3.9); box(1.3, 0.5, 4.64, camW, -9.2, 1.0, 2.9);
  const wheel = mat(0x1b212c); box(2.4, 0.5, 0.55, wheel, -9.2, -0.33, 2.5); box(2.4, 0.5, 0.55, wheel, -9.2, -0.33, 3.3);

  // trees
  const treeM = mat(0x2c4348), trunk = mat(0x3b3230);
  for (const [x, z, s] of [[-8.2, -9.8, 1.15], [9.8, 6.2, 1.1], [11.6, 2.2, 1.5], [3, -10.8, 1.3], [-12.4, -2.2, 1.2]]) {
    box(0.2 * s, 0.7 * s, 0.2 * s, trunk, x, -0.36, z);
    for (let i = 0; i < 3; i++) { const c = new THREE.Mesh(new THREE.ConeGeometry((1.1 - i * 0.27) * s, 1.35 * s, 7), treeM); c.position.set(x, (0.75 + i * 0.72) * s, z); c.castShadow = true; scene.add(c); }
  }
  // pole and service drop
  const poleM = mat(0x54463c), PX = 10.4, PZ = -6.8;
  box(0.26, 5, 0.26, poleM, PX, -0.36, PZ); box(2, 0.16, 0.16, poleM, PX, 4.1, PZ); box(0.5, 0.75, 0.5, mat(0x8d97a8), PX - 0.35, 3.0, PZ);
  const meter = new THREE.Vector3(6.15, 1.9, -5.2);
  box(0.16, 2.3, 0.16, mat(0x8d97a8), 6.18, 0, -5.2);

  // appliances and the lines that feed them
  const flows = [], devs = {};
  const lineM = c => new THREE.LineBasicMaterial({ color: c, transparent: true, opacity: 0, toneMapped: false });
  function flow(curve, color, n) {
    const line = new THREE.Line(new THREE.BufferGeometry().setFromPoints(curve.getPoints(40)), lineM(color)); scene.add(line);
    const fl = { curve, line, dots: Array.from({ length: n }, () => glow(color, 0.4)), w: 0, phase: Math.random() }; flows.push(fl); return fl;
  }
  const drop = flow(new THREE.QuadraticBezierCurve3(new THREE.Vector3(PX - 0.6, 4.25, PZ), new THREE.Vector3(8.4, 2.4, -6.2), meter), 0xffd29a, 9);
  for (const d of DEVICES) {
    let end;
    if (d.at) {
      const m = mat(0x9aa4b6, { emissive: new THREE.Color(GROUPS[d.group][1]), emissiveIntensity: 0, roughness: 0.6 });
      let mesh;
      if (d.round) { mesh = new THREE.Mesh(new THREE.CylinderGeometry(d.size[0] / 2, d.size[0] / 2, d.size[1], 20), m); mesh.position.set(d.at[0], d.at[1] + d.size[1] / 2, d.at[2]); mesh.castShadow = true; scene.add(mesh); }
      else mesh = box(...d.size, m, ...d.at);
      const s = glow(GROUPS[d.group][1], 1); end = new THREE.Vector3(d.at[0], d.at[1] + d.size[1], d.at[2]); s.position.copy(end);
      devs[d.id] = { m, s };
    } else if (d.id === "camper") { end = new THREE.Vector3(-8.1, 1.75, 2.6); }
    if (end) {
      const mid = meter.clone().lerp(end, 0.5); mid.y = 2.5 + meter.distanceTo(end) * 0.13;
      devs[d.id] = Object.assign(devs[d.id] || {}, { flow: flow(new THREE.QuadraticBezierCurve3(meter, mid, end), new THREE.Color(GROUPS[d.group][1]).lerp(new THREE.Color(0xffffff), 0.12), 4) });
    }
  }
  renderer.shadowMap.autoUpdate = false; renderer.shadowMap.needsUpdate = true;

  // labels
  const tags = {};
  for (const [id, r] of Object.entries(ROOMS)) if (!r.mute) {
    const b = document.createElement("button"); b.className = "lab"; b.onclick = () => onPick(id); labels.append(b); tags[id] = b;
  }

  // power -> 0..1, log scale: 5 W is dark, 5 kW is full
  const level = w => Math.max(0, Math.min(1, Math.log10(Math.max(w, 1) / 5) / 3));
  let W = {}, target = {}, az = -0.32, azT = az, wide = 1, H = 1, WW = 1;
  function resize() {
    WW = canvas.clientWidth; H = canvas.clientHeight; if (!WW || !H) return;
    renderer.setSize(WW, H, false); cam.aspect = WW / H;
    const narrow = WW < 760;
    // Desktop: house right of the big number. Phone: house below it.
    if (narrow) cam.setViewOffset(WW, H, 0, -H * 0.17, WW, H); else cam.setViewOffset(WW, H, -WW * Math.min(0.1, 90 / WW), -H * 0.05, WW, H);
    wide = narrow ? 15.6 / cam.aspect / 0.5 * 1.52 : Math.max(41, 60 / cam.aspect);
    cam.updateProjectionMatrix(); dirty = true;
  }
  let dirty = true, seen = true, last = 0;
  const v = new THREE.Vector3();
  function place() {
    const el = 0.82;
    cam.position.set(Math.sin(az) * Math.cos(el) * wide, Math.sin(el) * wide, Math.cos(az) * Math.cos(el) * wide);
    const nx = WW < 760 ? -1.5 : -1; cam.lookAt(nx, 0, 0); cam.updateMatrixWorld();
    for (const id in tags) {
      v.copy(ROOMS[id].anchor).project(cam);
      tags[id].style.transform = `translate(${((v.x + 1) / 2 * WW).toFixed(1)}px,${((1 - v.y) / 2 * H).toFixed(1)}px) translate(-50%,-50%)`;
    }
  }
  function paint() {
    const room = {}; for (const d of DEVICES) if (d.room) room[d.room] = (room[d.room] || 0) + (W[d.id] || 0);
    for (const id in lit) { const k = level(room[id] || 0); lit[id].floor.emissiveIntensity = k * k * 0.42; if (lit[id].light) lit[id].light.intensity = k * k * 26; }
    camW.emissiveIntensity = level(room.camper || 0) * 2.2;
    for (const d of DEVICES) { const o = devs[d.id]; if (!o) continue; const w = W[d.id] || 0, k = w > 4 ? level(w) : 0;
      if (o.m) { o.m.emissiveIntensity = k * 1.5; o.s.material.opacity = k ? 0.3 + k * 0.6 : 0; o.s.scale.setScalar(0.9 + k * 2.6); }
      o.flow.w = w > 4 ? w : 0; o.flow.line.material.opacity = k ? 0.25 + k * 0.5 : 0; }
    drop.w = W.house || 0; drop.line.material.opacity = 0.75;
  }
  function frame(t) {
    requestAnimationFrame(frame);
    if (!seen || document.hidden || t - last < 30) return;
    const dt = Math.min(0.1, (t - last) / 1000); last = t;
    let moving = false;
    for (const k in target) { const a = W[k] || 0, b = target[k]; if (Math.abs(a - b) > 0.5) { W[k] = still ? b : a + (b - a) * Math.min(1, dt * 5); moving = true; } else W[k] = b; }
    if (Math.abs(az - azT) > 0.001) { az += (azT - az) * Math.min(1, dt * 9); dirty = true; }
    if (moving || dirty) paint();
    if (still && !moving && !dirty) return;
    for (const f of flows) {
      const k = level(f.w); if (!still) f.phase = (f.phase + dt * (0.06 + k * 0.5) / Math.max(1, f.curve.getLength() / 7)) % 1;
      f.dots.forEach((p, i) => { const u = (f.phase + i / f.dots.length) % 1; p.visible = f.w > 0; if (p.visible) { f.curve.getPoint(u, p.position); p.scale.setScalar(0.34 + k * 0.5); p.material.opacity = Math.min(1, u * 8, (1 - u) * 8); } });
    }
    if (dirty) place(); dirty = false;
    renderer.render(scene, cam);
  }
  // sideways drag turns the house; vertical still scrolls the page
  let px = null, moved = 0;
  canvas.onpointerdown = e => { px = e.clientX; moved = 0; };
  addEventListener("pointermove", e => { if (px === null) return; azT = Math.max(-1.1, Math.min(0.75, azT - (e.clientX - px) * 0.006)); moved += Math.abs(e.clientX - px); px = e.clientX; });
  addEventListener("pointerup", () => { px = null; }); addEventListener("pointercancel", () => { px = null; });
  const ray = new THREE.Raycaster();
  canvas.onclick = e => { if (moved > 6) return; const r = canvas.getBoundingClientRect();
    ray.setFromCamera(new THREE.Vector2((e.clientX - r.left) / r.width * 2 - 1, 1 - (e.clientY - r.top) / r.height * 2), cam);
    const h = ray.intersectObjects(Object.values(lit).map(l => l.mesh))[0]; if (h && !ROOMS[h.object.userData.room].mute) onPick(h.object.userData.room); };
  new ResizeObserver(resize).observe(canvas); new IntersectionObserver(x => { seen = x[0].isIntersecting; }).observe(canvas);
  resize(); requestAnimationFrame(frame);
  return {
    tags,
    set(watts) { target = { ...watts }; dirty = true; },
    // day: 0 night .. 1 full day
    daylight(d) { hemi.intensity = 0.5 + d * 1.35; sun.intensity = 0.55 + d * 1.9; sun.color.setHex(0xa9c1ff).lerp(new THREE.Color(0xffe6c4), d); dirty = true; },
  };
}
