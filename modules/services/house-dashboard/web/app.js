"use strict";
const $ = id => document.getElementById(id), SNAP = window.__SNAP;
const css = n => getComputedStyle(document.documentElement).getPropertyValue(n).trim();
const esc = s => String(s).replace(/[&<>]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;" }[c]));
const clock = t => new Date(t * 1000).toLocaleTimeString("en-US", { hour: "numeric", minute: "2-digit", timeZone: "America/New_York" });
const fmtW = w => w >= 1000 ? (w / 1000).toFixed(w >= 9950 ? 1 : 2) + " kW" : Math.round(w) + " W";
const money = x => "$" + x.toFixed(2);
// at: index into the day, or null for live. past: "2026-12-20" while a past day is
// up (then `at` is never null and `day` holds that day). N: steps in the day.
const S = { now: null, day: null, month: null, at: null, room: null, past: null, by: "day", of: null, months: null, used: {} };
// by: what the bars show, "day" or "month". of: the month whose use is listed,
// "2026-12"; used: { month: its energy by appliance }
let N = 288;
const dayName = (d, long) => new Date(d + "T12:00").toLocaleDateString("en-US", { weekday: long ? "long" : "short", month: long ? "long" : "short", day: "numeric" });
const BY = Object.fromEntries(DEVICES.map(d => [d.id, d]));
const house3d = window.THREE ? makeScene($("scene"), $("labels"), id => { S.room = S.room === id ? null : id; draw(); }, changed => { S.moved = changed; $("back").hidden = !S.room && !changed; $("stage").classList.toggle("near", !$("back").hidden); }) : null;

/* the recognized lights as watts per room */
const LAMPS = DEVICES.filter(d => d.lamps);
const lampWatts = on => Object.fromEntries(LAMPS.map(d => [d.id, d.lamps.reduce((s, k) => s + ((on || {})[k] || 0), 0)]));
/* the watts and temps for the moment being shown */
function moment() {
  if (S.at === null || !S.day) return { t: S.now.t, watts: tidy({ ...S.now.watts, ...lampWatts(S.now.lights) }), temps: S.now.temps, on: S.now.on };
  const pick = o => Object.fromEntries(Object.entries(o).map(([k, a]) => [k, a[S.at]]).filter(([, x]) => x !== null));
  return { t: S.day.start + S.at * S.day.step, watts: tidy(pick(S.day.watts)), temps: pick(S.day.temps), on: [] };
}
/* "Everything else" is house minus what is drawn by name (the toaster is
   detected inside the unclamped remainder, so it must not count twice). */
function tidy(w) {
  const o = "griddle" in w ? { ...w } : splitOutlet(w); let sum = 0;
  for (const d of DEVICES) if (d.id !== "unmonitored") sum += o[d.id] || 0;
  if (o.house != null) o.unmonitored = Math.max(0, o.house - sum); return o;
}
const nameList = a => a.length < 2 ? a.join("") : a.slice(0, -1).join(", ") + " and " + a[a.length - 1];

/* The hood and an electric griddle share one outlet. The hood never passes
   ~220 W; the griddle pulls about 1.5 kW. (server.py does this for the replay.) */
const GRIDDLE = 400;
function splitOutlet(w) { const x = w.oven_outlet_right; if (x == null) return w; return x > GRIDDLE ? { ...w, griddle: x, oven_outlet_right: 0 } : { ...w, griddle: 0 }; }

let shown = 0, tween;
function countTo(w) {
  cancelAnimationFrame(tween); const from = shown, t0 = performance.now();
  const put = x => { $("big").textContent = x >= 1000 ? (x / 1000).toFixed(2) : Math.round(x); $("bigunit").textContent = x >= 1000 ? "kW" : "W"; };
  const step = t => { const k = Math.min(1, (t - t0) / 450), e = 1 - (1 - k) ** 3; shown = from + (w - from) * e; put(shown); if (k < 1) tween = requestAnimationFrame(step); };
  if (S.at !== null || matchMedia("(prefers-reduced-motion: reduce)").matches) { shown = w; put(w); } else tween = requestAnimationFrame(step);
}

/* The vent hood's light is a steady 5 to 7 W on the hood's outlet (off reads
   under 3; Chris, 2026-12-24). The fan and the griddle drown it out, so while
   they run it keeps the state it had just before. */
function hoodLight() {
  const read = x => x == null || x >= 30 ? null : x >= 4, a = S.day && S.day.watts.oven_outlet_right, g = S.day && S.day.watts.griddle;
  if (S.at === null) { const now = S.now.watts.oven_outlet_right, on = read(now); if (on !== null) return on; }
  for (let i = S.at === null ? N : S.at; a && i >= 0; i--) { const on = g && g[i] ? null : read(a[i]); if (on !== null) return on; }
  return false;
}
function hoodSays(w) { // fan speeds measured 2026-12-13: low 111 W, medium 150, high 200
  return [w > 60 ? `fan on ${w < 130 ? "low" : w < 175 ? "medium" : "high"}` : "", hoodLight() ? "light on" : ""].filter(Boolean).join(", ");
}
const lightsOn = () => (S.at === null ? S.now.lights : S.day.lights && S.day.lights[S.at]) || {};
const LIGHT_NAMES = { sink: "over the sink", kitchen: "ceiling", bathroom: "lights", fan: "fan" }; // where a room has more than one
const lightsSay = d => nameList(d.lamps.filter(k => lightsOn()[k]).map(k => [LIGHT_NAMES[k], k === "bathroom" && lightsOn()[k] < 7 || k === "dining" && lightsOn()[k] < 30 ? "dim" : ""].filter(Boolean).join(" ")).filter(Boolean));
/* Which stove elements are in use, from the server: { small: share of the time on, ... } */
const stoveAt = () => (S.at === null ? S.now.stove : S.day.stove && S.day.stove[S.at]) || {};
function stoveSays() {
  const e = stoveAt(), n = (e.small ? 1 : 0) + (e.small2 ? 1 : 0), l = (e.large ? 1 : 0) + (e.large2 ? 1 : 0);
  return nameList([e.preheat > (e.oven || 0) ? "oven preheating" : e.oven || e.preheat ? "oven" : "", l === 2 ? "both large burners" : l ? "large burner" : "", n === 2 ? "both small burners" : n ? "small burner" : ""].filter(Boolean));
}
/* Heating or cooling? The living room unit reports its mode and the master
   follows it: the two never run against each other (Chris, 2026-12-24). The
   outdoor temperature only decides when that unit is off or on fan. A unit
   that is defrosting blows no air. */
function splitModes(m) {
  const out = m.temps.outdoors, guess = out == null || out < 65 ? "heat" : "cool", cooled = S.day && S.day.cooling, o = {};
  const told = S.at === null ? S.now.mode : cooled ? (cooled[S.at] ? "cool" : "heat") : null, way = told === "heat" || told === "cool" ? told : guess;
  for (const id of ["living_room_minisplit", "master_minisplit"]) o[id] = m.on.includes(BY[id].defrost) ? "defrost" : way;
  return o;
}
function daylight(t) {
  const n = S.past ? S.day : S.now; if (!n || !n.sunrise || !n.sunset) return 0.4;
  // the next rise and set, folded onto any day; good to a minute or two
  const D = 86400, s = ((t - n.sunrise) % D + D) % D, len = ((n.sunset - n.sunrise) % D + D) % D, e = 2400;
  if (s < len) return Math.min(1, 0.35 + Math.min(s, len - s) / 5400 * 0.65);
  return Math.max(0, 0.35 - Math.min(s - len, D - s) / e * 0.35);
}
const mix = (a, b, k) => "rgb(" + a.map((x, i) => Math.round(x + (b[i] - x) * k)).join(",") + ")";

function draw() {
  if (!S.now) return;
  const m = moment(), w = m.watts, live = S.at === null, H = w.house || 0;
  const stale = live && !SNAP && (S.now.age === null || S.now.age > 90 || Date.now() / 1000 - S.now.t > 90);
  $("when").textContent = SNAP && live ? "Snapshot, " + clock(m.t) : stale ? "No new readings since " + clock(m.t - (S.now.age || 0)) : live ? "Right now" : S.past ? dayName(S.past) + ", " + clock(m.t) : clock(m.t) + (m.t < S.day.midnight ? " yesterday" : " today");
  $("when").classList.toggle("warn", stale); $("live").hidden = live; $("run-h").textContent = live ? "Running now" : "Running at " + clock(m.t);
  if (w.house == null) { $("big").textContent = "–"; $("say").textContent = "No reading for this time."; } else countTo(H);
  const top = DEVICES.filter(d => d.id !== "unmonitored" && (w[d.id] || 0) > H * 0.12 && w[d.id] > 40).sort((a, b) => w[b.id] - w[a.id]).slice(0, 2);
  if (w.house != null) $("say").textContent = top.length ? "Mostly the " + nameList(top.map(d => d.name[0].toLowerCase() + d.name.slice(1))) + "." : "Only the small always-on things.";
  const rate = S.day ? S.day.rate : 0.124, facts = [["Costing", money(H / 1000 * rate) + "/h"]];
  if (m.temps.outdoors != null) facts.push(["Outside", Math.round(m.temps.outdoors) + "°"]);
  const spent = () => [(S.day.today.house || 0).toFixed(1) + " kWh", money((S.day.today.house || 0) * rate)];
  if (S.past) facts.push(["That day", ...spent()]);
  if (S.day && live) facts.push(["Today", ...spent()]);
  $("facts").innerHTML = facts.map(([a, ...b]) => `<div><dt>${a}</dt>${b.map(x => `<dd>${x}</dd>`).join("")}</div>`).join("");

  const d = daylight(m.t); $("stage").style.setProperty("--sky1", mix([8, 12, 24], [58, 86, 128], d)); $("stage").style.setProperty("--sky2", mix([24, 36, 62], [92, 112, 142], d));
  if (house3d) {
    house3d.set(w, splitModes(m), stoveAt()); house3d.hoodLight(hoodLight()); house3d.lights(lightsOn());
    // the Roku keeps no history, so the TV is only lit in the live view
    house3d.playing({ tv: S.at === null && S.now.tv, stereo: S.at === null ? S.now.on.includes("stereo_on") : S.day.stereo && S.day.stereo[S.at] }); house3d.daylight(d); house3d.focus(S.room); $("back").hidden = !S.room && !S.moved; $("stage").classList.toggle("near", !$("back").hidden);
    for (const v of DEVICES) if (v.at && v.room === S.room) { const x = w[v.id] || 0; house3d.names[v.id].innerHTML = v.id === "griddle" && x < 4 ? "" : `${v.short || v.name}${x >= 4 ? `<b><span>${fmtW(x)}</span></b>` : ""}`; house3d.names[v.id].classList.toggle("off", x < 4); }
    for (const [id, b] of Object.entries(house3d.tags)) {
      const r = ROOMS[id], x = DEVICES.reduce((s, v) => s + (v.room === id ? w[v.id] || 0 : 0), 0), t = r.temp && m.temps[r.temp], idle = x < 4 && !LAMPS.some(v => v.room === id && w[v.id]);
      b.innerHTML = `${r.name}<b>${t != null && t !== undefined && r.temp ? Math.round(t) + "° " : ""}<span>${!idle ? fmtW(x) : r.temp ? "" : "idle"}</span></b>`;
      b.className = "lab" + (S.room === id ? " sel" : "") + (idle ? " off" : ""); b.setAttribute("aria-pressed", S.room === id);
    }
  }
  running(m, live); cursor();
}

function spark(id, end) {
  const a = S.day && S.day.watts[id]; if (!a) return "<svg></svg>";
  const s = a.slice(Math.max(0, end - 36), end + 1).map(x => x || 0), M = Math.max(20, ...s);
  const p = s.map((x, i) => `${(i / 36 * 94).toFixed(1)},${(26 - x / M * 23).toFixed(1)}`), c = GROUPS[BY[id].group][1], e = p[p.length - 1].split(",");
  return `<svg viewBox="0 0 96 28" aria-hidden="true"><path d="M0,26 L${p.join(" L")} L${e[0]},26Z" fill="${c}" opacity=".22"/><path d="M${p.join(" L")}" fill="none" stroke="${c}" stroke-width="1.8" stroke-linejoin="round"/><circle cx="${e[0]}" cy="${e[1]}" r="2.6" fill="${c}"/></svg>`;
}
function onFor(id, end) {
  const a = S.day && S.day.watts[id]; if (!a || BY[id].group === "rest" || (a[end] || 0) < 20) return "";
  let i = end; while (i >= 0 && (a[i] || 0) > 8) i--;
  const min = (end - i) * 5; return i < 0 ? (S.past ? "on since midnight" : "on all day") : min < 5 ? "just started" : min < 60 ? `on for ${min} min` : `on for ${Math.floor(min / 60)} h ${min % 60} min`;
}
function running(m, live) {
  const end = S.at === null ? N : S.at, list = DEVICES.filter(d => !S.room || d.room === S.room).sort((a, b) => (m.watts[b.id] || 0) - (m.watts[a.id] || 0));
  const runs = d => (m.watts[d.id] || 0) >= (d.lamps ? 1 : 5), on = list.filter(runs), off = list.filter(d => !runs(d) && d.id !== "unmonitored" && d.id in m.watts);
  const air = splitModes(m);
  $("running").innerHTML = on.map(d => { const ice = d.defrost && m.on.includes(d.defrost);
    return `<li><i style="background:${GROUPS[d.group][1]}"></i><em>${d.name}<small>${ice ? "defrosting" : [d.id in air && m.watts[d.id] > 60 ? { heat: "heating", cool: "cooling" }[air[d.id]] : "", d.id === "stove" ? stoveSays() : d.id === "oven_outlet_right" ? hoodSays(m.watts[d.id]) : d.id === "master_bath_outlets_only" && lightsOn().sconces ? "sconces on" : d.lamps ? lightsSay(d) : "", onFor(d.id, end)].filter(Boolean).join(", ")}</small></em>${spark(d.id, end)}<strong>${fmtW(m.watts[d.id])}</strong></li>`; }).join("");
  $("quiet").textContent = off.length ? "Idle: " + off.map((d, i) => i ? d.name[0].toLowerCase() + d.name.slice(1) : d.name).join(", ") + "." : "";
  $("roomchip").hidden = !S.room; if (S.room) $("roomchip").textContent = ROOMS[S.room].name + " only. Show all";
}

/* ---- 24 h chart: the scrubber ---- */
const PAD = { l: 34, r: 8, t: 14, b: 22 };
let X, plotH;
function niceMax(v, steps) { for (const s of steps) if (v <= s * 5) return s; return steps[steps.length - 1]; }
function hours(x, top, h, every) {
  let out = ""; const D = S.day;
  for (let i = 0; i <= N; i++) { const t = new Date((D.start + i * D.step) * 1000); if (t.getMinutes() === 0 && t.getHours() % every === 0) {
    const hr = t.getHours(); out += `<text x="${x(i)}" y="${h - 5}" text-anchor="middle">${hr === 0 ? "midnight" : hr === 12 ? "noon" : (hr % 12) + (hr < 12 ? " am" : " pm")}</text>`; } }
  return out;
}
function scrubber() {
  const el = $("plot"), w = el.clientWidth, h = el.clientHeight, D = S.day; if (!w) return; plotH = h;
  const keys = Object.keys(GROUPS), sums = keys.map(() => new Float64Array((N + 1))), gap = new Uint8Array((N + 1));
  for (let i = 0; i <= N; i++) { const raw = {}; for (const k in D.watts) raw[k] = D.watts[k][i]; if (raw.house == null) { gap[i] = 1; continue; } const o = tidy(raw);
    for (const d of DEVICES) sums[keys.indexOf(d.group)][i] += o[d.id] || 0; }
  const M = Math.max(...Array.from({ length: (N + 1) }, (_, i) => sums.reduce((s, a) => s + a[i], 0))), st = niceMax(M, [250, 500, 1000, 2000, 3000, 5000]), y = v => h - PAD.b - v / Math.max(M * 1.04, st) * (h - PAD.b - PAD.t);
  X = i => PAD.l + i / N * (w - PAD.l - PAD.r);
  let s = `<svg viewBox="0 0 ${w} ${h}">`;
  for (let v = 0; v <= M * 1.04; v += st) s += `<line class="grid" x1="${PAD.l}" x2="${w - PAD.r}" y1="${y(v)}" y2="${y(v)}"/><text x="${PAD.l - 7}" y="${y(v) + 4}" text-anchor="end">${v / 1000}${v ? "" : " kW"}</text>`;
  const base = new Float64Array((N + 1));
  keys.forEach((k, g) => { let up = "", dn = ""; for (let i = 0; i <= N; i++) { const b = base[i], t = b + sums[g][i]; up += `${i ? "L" : "M"}${X(i).toFixed(1)},${y(t).toFixed(1)}`; dn = `L${X(i).toFixed(1)},${y(b).toFixed(1)}` + dn; base[i] = t; }
    s += `<path d="${up}${dn}Z" fill="${GROUPS[k][1]}" fill-opacity=".88" stroke="${css("--ground")}" stroke-width=".8"/>`; });
  s += hours(X, 0, h, w < 560 ? 6 : 3) + `<g id="cur"><line y1="${PAD.t - 8}" y2="${h - PAD.b}" stroke="${css("--ink")}" stroke-width="1.5"/><circle r="5" fill="${css("--lamp")}" stroke="${css("--ground")}" stroke-width="2"/></g></svg>`;
  el.innerHTML = s; S.top = Array.from(base, y); cursor();
}
function cursor() {
  const c = $("cur"); if (!c || !X) return; const i = S.at === null ? N : S.at;
  c.setAttribute("transform", `translate(${X(i)},0)`); c.lastChild.setAttribute("cy", S.top[i]);
  $("plot").setAttribute("aria-valuenow", i); $("plot").setAttribute("aria-valuetext", clock(S.day.start + i * S.day.step));
}
function scrubTo(i) { i = Math.max(0, Math.min(N, i)); S.at = i >= N && !S.past ? null : i; draw(); }
(() => { const el = $("plot"); let down = false;
  const slide = e => { if (!X) return; const r = el.getBoundingClientRect(); scrubTo(Math.round((e.clientX - r.left - PAD.l) / (r.width - PAD.l - PAD.r) * N)); };
  el.onpointerdown = e => { down = true; el.setPointerCapture(e.pointerId); slide(e); };
  el.onpointermove = e => { if (down) slide(e); }; el.onpointerup = el.onpointercancel = () => { down = false; };
  el.onkeydown = e => { const k = { ArrowLeft: -1, ArrowRight: 1, PageDown: -12, PageUp: 12 }[e.key]; if (k) { scrubTo((S.at === null ? N : S.at) + k); e.preventDefault(); } if (e.key === "End" || e.key === "Escape") scrubTo(N); };
  $("live").onclick = () => S.past ? openDay(null) : scrubTo(N); if (house3d) { $("zin").onclick = () => house3d.zoomBy(0.75); $("zout").onclick = () => house3d.zoomBy(1 / 0.75); } else $("zoom").hidden = true;
  $("back").onclick = () => { S.room = null; draw(); if (house3d) house3d.reset(); };
  $("roomchip").onclick = () => { S.room = null; draw(); }; })();

/* ---- today ---- */
function today() {
  const u = S.by === "month" && S.used[S.of]; if (S.by === "month" && !u) return;
  const T = u ? u.kwh : S.day.today, house = T.house || 0, rate = u ? u.rate : S.day.rate, most = u ? 15 : 9;
  let rows = DEVICES.filter(d => d.id !== "unmonitored").map(d => [d.name, T[d.id] || 0, d.group]);
  rows.push(["Everything else", Math.max(0, house - rows.reduce((s, r) => s + r[1], 0)), "rest"]);
  rows.sort((a, b) => b[1] - a[1]); const small = rows.slice(most); rows = rows.slice(0, most).filter(r => r[1] > 0.005);
  const rest = small.reduce((s, r) => s + r[1], 0); if (rest > 0.005) rows.push([small.filter(r => r[1] > 0.005).length + " smaller things", rest, "rest"]);
  const M = Math.max(...rows.map(r => r[1]), 0.01);
  $("todaysum").textContent = `${u ? Math.round(house) : house.toFixed(1)} kWh, ${money(house * rate)}`;
  $("today-h").textContent = u ? (S.of === thisMonth() ? "Used this month" : "Used in " + monthName(S.of)) : S.past ? "Used " + dayName(S.past) : "Used today";
  $("usednote").textContent = u && u.before ? `Measured by appliance since ${dayName(u.from)}. The days of the month before that used ${u.before.kwh} kWh, about ${money(u.before.cost)}.` : "";
  $("today").innerHTML = rows.map(([n, k, g]) => `<li><em>${n}</em><strong>${k.toFixed(k < 1 ? 2 : 1)} kWh</strong><span>${money(k * rate)}</span><u style="width:${(k / M * 100).toFixed(1)}%;background:${GROUPS[g][1]}"></u></li>`).join("");
}

/* ---- temperatures ---- */
const TEMPS = [["living_room", "Living room", "--heat"], ["master_bedroom", "Master", "--cold"], ["laundry", "Laundry", "--home"], ["outdoors", "Outside", "--water"]];
function temps() {
  const el = $("temps"), w = el.clientWidth, h = el.clientHeight, D = S.day, have = TEMPS.filter(([k]) => D.temps[k]); if (!w || !have.length) return;
  const all = have.flatMap(([k]) => D.temps[k].filter(x => x !== null)), lo = Math.floor(Math.min(...all) / 10) * 10, hi = Math.ceil(Math.max(...all) / 10) * 10;
  const x = i => 34 + i / N * (w - 34 - 40), y = v => h - PAD.b - (v - lo) / (hi - lo) * (h - PAD.b - 10);
  let s = `<svg viewBox="0 0 ${w} ${h}">`; for (let v = lo; v <= hi; v += 10) s += `<line class="grid" x1="34" x2="${w - 40}" y1="${y(v)}" y2="${y(v)}"/><text x="27" y="${y(v) + 4}" text-anchor="end">${v}°</text>`;
  const ends = [];
  for (const [k, , c] of have) { let p = "", pen = false; D.temps[k].forEach((v, i) => { if (v === null) { pen = false; return; } p += `${pen ? "L" : "M"}${x(i).toFixed(1)},${y(v).toFixed(1)}`; pen = true; }); s += `<path d="${p}" fill="none" stroke="${css(c)}" stroke-width="2" stroke-linejoin="round"/>`;
    const v = D.temps[k].filter(z => z !== null).pop(); ends.push([y(v), Math.round(v)]); }
  ends.sort((a, b) => a[0] - b[0]); let py = -99; for (const [e, v] of ends) { py = Math.max(e, py + 15); s += `<text class="v" x="${w - 34}" y="${py + 4}">${v}°</text>`; }
  el.innerHTML = s + hours(x, 0, h, 6) + `<line id="tcur" y1="6" y2="${h - PAD.b}" stroke="${css("--ink2")}" visibility="hidden"/></svg>`;
  $("tlegend").innerHTML = have.map(([, n, c]) => `<li><i class="ln" style="background:var(${c})"></i>${n}</li>`).join("");
  el.onpointermove = e => { const r = el.getBoundingClientRect(), i = Math.max(0, Math.min(N, Math.round((e.clientX - r.left - 34) / (w - 74) * N))), t = $("tcur");
    t.setAttribute("visibility", "visible"); t.setAttribute("x1", x(i)); t.setAttribute("x2", x(i));
    tip(e, `<b>${clock(D.start + i * D.step)}</b><br>` + have.map(([k, n]) => `${n} ${D.temps[k][i] == null ? "no reading" : D.temps[k][i].toFixed(1) + "°"}`).join("<br>")); };
  el.onpointerleave = () => { $("tcur").setAttribute("visibility", "hidden"); $("tip").hidden = true; };
}
function tip(e, html) { const t = $("tip"); t.innerHTML = html; t.hidden = false; const b = t.getBoundingClientRect();
  t.style.left = Math.max(8, Math.min(innerWidth - b.width - 8, e.clientX + 14)) + "px"; t.style.top = Math.max(8, e.clientY - b.height - 14) + "px"; }

/* ---- compressors ---- */
function cold() {
  const D = S.day, c = GROUPS.cold[1];
  $("cold").innerHTML = DEVICES.filter(d => d.group === "cold").map(d => {
    const a = D.watts[d.run || d.id]; if (!a) return "";
    const seen = a.filter(x => x !== null).length; if (seen < N / 2) return ""; // not measured by itself yet
    const on = a.map(x => x !== null && x > 25), n = on.filter(Boolean).length; let last = on.lastIndexOf(true), marks = "";
    on.forEach((o, i) => { if (o && !on[i - 1]) { let e = i; while (on[e + 1]) e++; marks += `<rect x="${i}" y="0" width="${e - i + 1}" height="22"/>`; } });
    let min = (N - last) * 5, ago = last < 0 ? "no run in 24 h" : min < 10 ? "running" : min < 90 ? `ran ${min} min ago` : `ran ${(min / 60).toFixed(1)} h ago`;
    const t = !S.past && d.temp && S.now.temps[d.temp], starts = on.filter((o, i) => o && !on[i - 1]).length;
    if (S.past) ago = last < 0 ? "no run that day" : starts === 1 ? "1 run" : starts + " runs";
    return `<li><p><em>${d.name}${t ? ` <b>${t.toFixed(0)}°</b>` : ""}</em><span class="${last < 0 ? "warn" : ""}">${ago}, on ${Math.round(n / seen * 100)}% of the day</span></p><svg viewBox="0 0 ${N + 1} 22" preserveAspectRatio="none" role="img" aria-label="${d.name} compressor runs over 24 hours"><rect width="${N + 1}" height="22" fill="${css("--panel")}"/><g fill="${c}">${marks}</g></svg></li>`; }).join("");
}

/* ---- the bars: 30 days, or every month there is ---- */
const thisMonth = () => new Date().toLocaleDateString("en-CA", { timeZone: "America/New_York" }).slice(0, 7);
const monthName = (m, short) => new Date(m + "-15T12:00").toLocaleDateString("en-US", { month: short ? "short" : "long", ...(short || m.slice(0, 4) !== thisMonth().slice(0, 4) ? { year: "numeric" } : {}) });
function bars() {
  const m = S.by === "month"; $("by-day").setAttribute("aria-pressed", !m); $("by-month").setAttribute("aria-pressed", m); $("est").hidden = m;
  $("barsay").textContent = m ? "Each month" : "This year"; $("ticksay").textContent = m ? "Same month the year before" : "Same weekday last year";
  if (m) byMonth(); else month();
}
function byMonth() {
  if (!S.months) return;
  const el = $("month"), D = S.months.months, w = el.clientWidth, h = el.clientHeight; if (!w) return;
  const M = Math.max(...D.map(d => Math.max(d.kwh, d.last_year || 0)), 100), st = niceMax(M, [250, 500, 1000]), bw = (w - 46) / D.length, y = v => h - 22 - v / M * (h - 34), now = thisMonth();
  let s = `<svg viewBox="0 0 ${w} ${h}">`; for (let v = 0; v <= M; v += st) s += `<line class="grid" x1="42" x2="${w}" y1="${y(v)}" y2="${y(v)}"/><text x="35" y="${y(v) + 4}" text-anchor="end">${v}</text>`;
  D.forEach((d, i) => { const x = 44 + i * bw, bb = Math.max(3, bw - (w < 560 ? 2 : 4)), up = d.month === S.of, t = y(d.kwh), r = Math.min(4, bb / 2, (h - 22 - t) / 2), mo = +d.month.slice(5);
    if (up) s += `<rect x="${x - 2}" y="4" width="${bb + 4}" height="${h - 4}" rx="5" fill="${css("--ink")}" fill-opacity=".13"/>`;
    if (d.kwh) s += `<path d="M${x},${h - 22}V${t + r}q0,${-r} ${r},${-r}h${bb - 2 * r}q${r},0 ${r},${r}V${h - 22}Z" fill="${css(up ? "--lamp" : "--day")}"/>`;
    if (d.last_year) s += `<line x1="${x - 1}" x2="${x + bb + 1}" y1="${y(d.last_year)}" y2="${y(d.last_year)}" stroke="${css("--ink")}" stroke-width="2"/>`;
    if (mo === 1 || (w < 560 ? mo === 7 : mo % 3 === 1)) s += `<text x="${x + bb / 2}" y="${h - 5}" text-anchor="middle"${mo === 1 ? ' class="v"' : ""}>${mo === 1 ? d.month.slice(0, 4) : new Date(d.month + "-15T12:00").toLocaleDateString("en-US", { month: "short" })}</text>`;
    if (d.detail) s += `<rect class="go" x="${x - 2}" y="0" width="${bw}" height="${h}" fill="transparent"/>`; });
  el.innerHTML = s + "</svg>";
  $("month-h").textContent = `Monthly use, last ${D.length} months`;
  const Y = D.filter(d => d.month.slice(0, 4) === now.slice(0, 4)), sum = (k, a) => a.reduce((q, d) => q + (d[k] || 0), 0), was = sum("last_year", Y), diff = Math.round((sum("kwh", Y.filter(d => d.last_year)) / was - 1) * 100);
  $("monthsum").textContent = `${now.slice(0, 4)} so far: ${sum("kwh", Y).toLocaleString()} kWh, about $${Math.round(sum("cost", Y)).toLocaleString()}.` + (was ? ` ${Math.abs(diff)}% ${diff >= 0 ? "more" : "less"} than the same days last year.` : "");
  const first = D.find(d => d.detail); $("monthhint").textContent = first ? `Pick a month to see it by appliance. Those readings start in ${monthName(first.month, true)}.` : "";
  const at = e => { const r = el.getBoundingClientRect(); return D[Math.floor((e.clientX - r.left - 42) / bw)]; };
  el.onclick = e => { const d = at(e); if (d && d.detail) showMonth(d.month); };
  el.onpointermove = e => { const d = at(e); if (!d) { $("tip").hidden = true; return; }
    tip(e, `<b>${monthName(d.month, true)}</b><br>${d.kwh.toLocaleString()} kWh, about ${money(d.cost)}${d.month === now ? `<br>So far, ${d.days} days posted` : ""}${d.last_year ? `<br>The year before ${d.last_year.toLocaleString()} kWh` : ""}${d.detail ? "" : "<br>No readings by appliance"}`); };
  el.onpointerleave = () => { $("tip").hidden = true; };
}
async function showMonth(m) {
  const list = $("today").closest("section"); S.by = "month"; S.of = m; bars(); if (S.used[m] && S.day) today(); else list.classList.add("busy");
  try {
    const ask = async p => { const r = await fetch("api/" + p, { signal: AbortSignal.timeout(60000) }); if (!r.ok) throw new Error(p + " " + r.status); return r.json(); };
    const [all, used] = await Promise.all([S.months || ask("months"), ask("used?month=" + m)]);
    S.months = all; S.used[m] = used;
  } catch (e) { console.error(e); if (!S.used[m]) { byDay(); $("monthhint").textContent = "Couldn't load the months. Try again in a moment."; } }
  list.classList.remove("busy"); if (S.by === "month") { bars(); if (S.day) today(); }
}
function byDay() { S.by = "day"; bars(); if (S.day) today(); }
$("by-day").onclick = byDay; $("by-month").onclick = () => showMonth(S.of || thisMonth());

function month() {
  if (!S.month) return;
  const el = $("month"), D = S.month.days, w = el.clientWidth, h = el.clientHeight; if (!w) return;
  const M = Math.max(...D.map(d => Math.max(d.kwh || d.clamps || 0, d.last_year || 0)), 10), st = niceMax(M, [5, 10, 20, 25, 50, 100]), bw = (w - 38) / D.length, y = v => h - 22 - v / M * (h - 34);
  let s = `<svg viewBox="0 0 ${w} ${h}">`; for (let v = 0; v <= M; v += st) s += `<line class="grid" x1="34" x2="${w}" y1="${y(v)}" y2="${y(v)}"/><text x="27" y="${y(v) + 4}" text-anchor="end">${v}</text>`;
  D.forEach((d, i) => { const x = 36 + i * bw, bb = Math.max(3, bw - 4), up = d.date === S.past;
    if (up) s += `<rect x="${x - 2}" y="4" width="${bb + 4}" height="${h - 4}" rx="5" fill="${css("--ink")}" fill-opacity=".13"/>`;
    if (!d.kwh && d.detail && d.clamps) s += `<rect x="${x + 0.75}" y="${y(d.clamps)}" width="${bb - 1.5}" height="${h - 22 - y(d.clamps)}" rx="3" fill="none" stroke="${css("--day")}" stroke-width="1.5"/>`;
    if (d.kwh) { const t = y(d.kwh), r = Math.min(4, bb / 2); s += `<path d="M${x},${h - 22}V${t + r}q0,${-r} ${r},${-r}h${bb - 2 * r}q${r},0 ${r},${r}V${h - 22}Z" fill="${css(up ? "--lamp" : "--day")}"/>`; }
    if (d.last_year) s += `<line x1="${x - 1}" x2="${x + bb + 1}" y1="${y(d.last_year)}" y2="${y(d.last_year)}" stroke="${css("--ink")}" stroke-width="2"/>`;
    if (i % (w < 560 ? 7 : 3) === 1) s += `<text x="${x + bb / 2}" y="${h - 5}" text-anchor="middle">${+d.date.slice(5, 7)}/${+d.date.slice(8)}</text>`; });
  D.forEach((d, i) => { if (d.detail) s += `<rect class="go" x="${36 + i * bw - 2}" y="0" width="${bw}" height="${h}" fill="transparent"/>`; });
  el.innerHTML = s + "</svg>";
  const first = D.find(d => d.detail); $("monthhint").textContent = first ? `Pick a day to replay it. Readings by circuit start ${dayName(first.date)}.` : "";
  const dayAt = e => { const r = el.getBoundingClientRect(); return D[Math.floor((e.clientX - r.left - 34) / bw)]; };
  el.onclick = e => { const d = dayAt(e); if (d && d.detail) openDay(d.date === S.past ? null : d.date, true); };
  const both = D.filter(d => d.kwh !== null && d.last_year !== null), a = both.reduce((q, d) => q + d.kwh, 0), b = both.reduce((q, d) => q + d.last_year, 0);
  $("month-h").textContent = "Daily use, last 30 days";
  $("monthsum").textContent = both.length ? `${Math.round(a)} kWh, about ${money(a * S.month.rate)}. ${Math.abs(Math.round((a / b - 1) * 100))}% ${a >= b ? "more" : "less"} than last year.` : "";
  el.onpointermove = e => { const d = dayAt(e); if (!d) { $("tip").hidden = true; return; }
    tip(e, `<b>${new Date(d.date + "T12:00").toLocaleDateString("en-US", { weekday: "short", month: "short", day: "numeric" })}</b><br>${d.kwh === null ? (d.detail ? `${d.clamps} kWh by the clamps, the meter isn't in yet` : "Not posted yet") : d.kwh + " kWh, " + money(d.kwh * S.month.rate)}<br>Last year ${d.last_year === null ? "no reading" : d.last_year + " kWh"}${d.temp != null ? `<br>Average ${d.temp}° outside` : ""}${d.detail ? "" : "<br>No readings by circuit"}`); };
  el.onpointerleave = () => { $("tip").hidden = true; };
}

$("legend").innerHTML = Object.values(GROUPS).map(([n, c]) => `<li><i style="background:${c}"></i>${n}</li>`).join("");
const slow = () => { if (S.day) { scrubber(); today(); temps(); if (S.now) cold(); } if (S.month || S.months) bars(); };
const get = async k => { const r = await fetch("api/" + k, { signal: AbortSignal.timeout(20000) }); if (!r.ok) throw new Error(k + " " + r.status); const j = await r.json(); if (k === "day") { S.today = j; if (S.past) return; N = 288; } S[k] = j; };
$("foot").textContent = `Dollar figures use one all-in rate of ${((SNAP ? SNAP.day.rate : 0.124) * 100).toFixed(1)}¢ per kWh, except in the monthly view, which uses the actual bill for the days a bill covers. Daily use comes from the Owen Electric meter and runs a day or two behind. Appliances that share a clamp are split by their signature, so those figures are close, not exact.`;

/* ---- another day ----
   The address carries the day (#2026-12-20), so Back works and it can be shared. */
const wanted = () => /^#\d{4}-\d\d-\d\d$/.test(location.hash) ? location.hash.slice(1) : null, KEPT = {};
function heading() {
  const D = S.month ? S.month.days.filter(d => d.detail).map(d => d.date) : [], i = S.past ? D.indexOf(S.past) : D.length;
  $("scrub-h").textContent = S.past ? dayName(S.past, true) : "Last 24 hours"; $("tonow").hidden = !S.past;
  $("prev").disabled = i < 1; $("next").disabled = !S.past; $("prev").onclick = () => openDay(D[i - 1]); $("next").onclick = () => openDay(D[i + 1] || null);
  $("plot").setAttribute("aria-valuemax", N); $("live").textContent = S.past ? "Back to today" : "Back to live";
}
function openDay(d, jump) { history.pushState(null, "", d ? "#" + d : location.pathname + location.search); show(d, jump); }
async function show(d, jump) {
  const busy = on => { for (const q of [".scrub", ".cols"]) document.querySelector(q).classList.toggle("busy", on); };
  if (d && !KEPT[d]) {
    busy(true);
    try { const r = await fetch("api/day?date=" + d, { signal: AbortSignal.timeout(20000) }); if (!r.ok) throw new Error("day " + r.status); const j = await r.json(); if (j.watts.house) { KEPT[d] = j; } } catch (e) { console.error(e); }
    busy(false);
    if (wanted() !== d) return; // clicked on meanwhile
    if (!KEPT[d]) { $("scrub-h").textContent = "Couldn't load " + dayName(d); setTimeout(heading, 4000); history.replaceState(null, "", location.pathname + location.search + (S.past ? "#" + S.past : "")); return; }
  }
  if (d) S.by = "day"; // a day was asked for: list that day's use
  const from = S.past; S.past = d; S.day = d ? KEPT[d] : S.today; N = S.day ? S.day.watts.house.length - 1 : 288;
  // the first past day opens at noon; from one day to the next the time stays
  S.at = !d ? null : from && S.at !== null ? Math.min(S.at, N) : S.at !== null ? new Date((S.today.start + S.at * S.today.step) * 1000).getHours() * 12 : Math.round(N / 2);
  heading(); slow(); draw();
  if (jump) $("plot").scrollIntoView({ block: "nearest", behavior: matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth" });
}
$("tonow").onclick = () => openDay(null); addEventListener("popstate", () => show(wanted()));

let rz; addEventListener("resize", () => { clearTimeout(rz); rz = setTimeout(slow, 120); });
if (SNAP) { Object.assign(S, SNAP); S.today = S.day; heading(); slow(); draw(); }
else {
  const tick = async (k, after) => { if (document.hidden) return; try { await get(k); after(); } catch (e) { console.error(e); if (!S.now) $("when").textContent = "Can't reach the house data. Retrying."; draw(); } };
  const all = () => { tick("now", () => { draw(); if (S.day) cold(); }); tick("day", () => { slow(); draw(); }); tick("month", () => { heading(); slow(); }); };
  all(); if (wanted()) show(wanted()); setInterval(() => tick("now", draw), 10000); setInterval(() => { if (S.at === null || S.past) tick("day", () => { slow(); draw(); }); }, 300000);
  // nothing is fetched while the page is in the background
  document.addEventListener("visibilitychange", () => { if (!document.hidden) all(); });
}
