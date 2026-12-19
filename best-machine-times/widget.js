// Best start time for the washing machine and the dishwasher at Enemærket 6, priced as Min Strøm prices it:
// Danish day-ahead spot (DK1) x 1.25 VAT + the grid's time-of-use tariff + a fixed 0.106 kr/kWh (fitted to Min Strøm's hourly prices, Dec 2026).
const URL_ = "https://api.energidataservice.dk/dataset/DayAheadPrices?start=StartOfDay&limit=400&sort=TimeUTC%20asc&columns=TimeUTC,TimeDK,DayAheadPriceDKK&filter=%7B%22PriceArea%22:%5B%22DK1%22%5D%7D";
const STEP = 900000, DAY = 86400000, ZONE = "Europe/Copenhagen";
const FIXED = 0.106;   // kr/kWh incl. VAT on top of spot and tariff
const tariff = h => (h < 6 ? 0.216 : h >= 17 && h < 21 ? 0.71 : 0.339);   // winter tariff, kr/kWh incl. VAT: 00-06 low, 17-21 peak
const FULL = { maxWidth: "infinity", maxHeight: "infinity" }, LEFT = { maxWidth: "infinity", frameAlign: "leading" };
const dayAt = (year, month, day) => Date.UTC(year, month - 1, day) / DAY;
const FORMATS = new Map(), formatOf = (locale, options) => { const key = locale + JSON.stringify(options); if (!FORMATS.has(key)) FORMATS.set(key, new Intl.DateTimeFormat(locale, options)); return FORMATS.get(key); };
const dayOf = (when, zone) => {
  const date = new Date(when ?? NaN), p = {};
  if (isNaN(date)) return NaN;
  for (const { type, value } of formatOf("en-US", { timeZone: zone, year: "numeric", month: "numeric", day: "numeric" }).formatToParts(date)) p[type] = +value;
  return dayAt(p.year, p.month, p.day);
};
const minuteOf = when => { const p = {}; for (const { type, value } of formatOf("en-GB", { timeZone: ZONE, hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).formatToParts(new Date(when))) p[type] = +value; return p.hour * 60 + p.minute; };
const daysUntil = (when, now, zone) => dayOf(when, zone) - dayOf(now, zone);
const system = ({ ground = { light: "#FFFFFF", dark: "#1F1F1F" }, well = { light: "#F4F4F4", dark: "#2C2C2C" }, ink = { light: "#1A1A1A", dark: "#EFEFEF" }, gray = { light: "#1A1A1AB3", dark: "#EFEFEFB3" }, accent = ink, muted = { light: "#1A1A1A9E", dark: "#EFEFEF8C" } } = {}) => {
  const t = (s, font, weight, o = {}) => Text(String(s), { font, weight, color: ink, lineLimit: 1, ...o });
  return { ground, well, ink, gray, accent, muted, t, second: (s, font = 15, o = {}) => t(s, font, "regular", { color: gray, ...o }),
    round: (icon, label, action, args, o) => Button({ action, args }, Icon(icon, { label, font: 17, color: gray, width: 32, height: 32, ...o })),
    root: { containerBackground: { linear: [ground, ground] }, tint: accent, color: ink, lineGap: 3, padding: 4, ...FULL } }; };
const P = (light, dark) => ({ light, dark });
const { t, second, round, root, ink } = system({ ground: P("#A5DDFE", "#012A3E"), well: P("#7DCFFE", "#003A54"), ink: P("#012333", "#E5F4FE"), gray: P("#012333BF", "#E5F4FEB8"), accent: P("#024E6E", "#85D2FE"), muted: P("#012333B8", "#E5F4FE9E") });
const BLUE = P("#024E6E", "#85D2FE"), GREEN = P("#06603F", "#7CE6B8"), BASE = P("#01233340", "#E5F4FE40");
// Washer: about 2 h, any time in the next 24 h. Dishwasher: Eco 4.5 h, start after 20:00 and done by 06:30 (latest start 02:00).
const MACH = [{ name: "Dish", full: "Dishwasher", icon: "fork-knife", slots: 18, col: GREEN, night: true },
  { name: "Wash", full: "Washing machine", icon: "washing-machine", slots: 8, col: BLUE }];   // dishwasher on top
const parts = (ctx, ms) => { const o = { time: "", ap: "" };
  for (const { type, value } of formatOf(ctx.locale, { hour: ctx.units.hours === 12 ? "numeric" : "2-digit", minute: "2-digit", hour12: ctx.units.hours === 12, timeZone: ctx.timeZone }).formatToParts(ms)) { if (type === "dayPeriod") o.ap = value.trim(); else if (value.trim()) o.time += value; }
  return o; };
const tf = (ctx, ms) => { const o = parts(ctx, ms); return o.time + (o.ap ? " " + o.ap : ""); };
const tc = (ctx, ms) => { const o = parts(ctx, ms); return o.time + (o.ap ? o.ap[0].toLowerCase() : ""); };
const mean = a => a.reduce((x, y) => x + y, 0) / a.length;
const kr = v => v.toFixed(2) + " kr/kWh";

// Slots from now on; past the last published price, the price of the same quarter a day earlier stands in (marked est).
function slots(s, i0, count) {
  const out = [];
  for (let k = 0; k < count; k++) {
    const i = i0 + k;
    if (i < s.t.length) { out.push({ t: s.t[i], c: s.c[i], m: s.m[i], est: false }); continue; }
    const j = i - 96;
    if (j < 0 || j >= s.t.length) break;
    out.push({ t: s.t[0] + i * STEP, c: s.c[j], m: s.m[j], est: true });
  }
  return out;
}
const nightOf = x => dayOf(x.t, ZONE) + (x.m >= 1200 ? 1 : 0);   // the morning that a night start belongs to
const okStart = x => x.m >= 1200 || x.m <= 120;

function plan(ctx) {
  const s = ctx.state;
  if (!s.c || !s.t.length || s.c.length !== s.t.length) return null;
  const i0 = s.t.findIndex(x => x + STEP > ctx.now);
  if (i0 < 0) return null;
  const ext = slots(s, i0, 124), n = Math.min(s.t.length - i0, 96);
  if (n < 8) return null;
  const sl = ext.slice(0, n), avg = mean(sl.map(x => x.c));
  const nm = minuteOf(ctx.now), target = dayOf(ctx.now, ZONE) + (nm <= 120 ? 0 : 1);
  const res = MACH.map(m => { const k = m.slots; let best = null;
    for (let j = 0; j + k <= (m.night ? ext.length : n); j++) {
      const x = ext[j];
      if (m.night && !(okStart(x) && nightOf(x) === target)) continue;
      const w = ext.slice(j, j + k), a = mean(w.map(y => y.c));
      if (!best || a < best.avg) best = { j, avg: a, est: w.some(y => y.est) };
    }
    return best && { m, k, ...best, start: ext[best.j].t, end: ext[best.j].t + k * STEP }; });
  if (res.some(r => !r)) return null;
  const lo = sl.reduce((a, x) => (x.c < a.c ? x : a)), hi = sl.reduce((a, x) => (x.c > a.c ? x : a));
  return { sl, res, avg, lo, hi };
}
const isNow = (ctx, r) => r.j === 0 && r.start <= ctx.now;
const word = (ctx, r) => (isNow(ctx, r) ? "Now" : tc(ctx, r.start));
const clock = (ctx, r, font, apFont) => isNow(ctx, r) ? t("Now", font, "bold", { accentable: true, ...LEFT }) : HStack({ spacing: 3, align: "baseline", ...LEFT }, t(parts(ctx, r.start).time, font, "bold", { contentTransition: "numericText", accentable: true, minScale: 0.8 }), parts(ctx, r.start).ap ? second(parts(ctx, r.start).ap, apFont, { fixedSize: true }) : null);
const dayShort = (ctx, r) => { if (isNow(ctx, r)) return ""; const d = daysUntil(r.start, ctx.now, ctx.timeZone); return d <= 0 ? "Today" : d === 1 ? "Tmrw" : "Later"; };
const dayLong = (ctx, r) => { if (isNow(ctx, r)) return "Starts now"; const d = daysUntil(r.start, ctx.now, ctx.timeZone); return d <= 0 ? "Today" : d === 1 ? "Tomorrow" : "Later"; };
const below = (P_, r) => { const pct = P_.avg > 0.1 ? Math.round((1 - r.avg / P_.avg) * 100) : 0; return pct >= 1 ? " \u00B7 " + pct + "% below avg" : ""; };
const until = (ctx, P_, r) => "Until " + tf(ctx, r.end) + (r.est ? " \u00B7 estimate until 13:00" : below(P_, r));

const card = (ctx, r) => VStack({ align: "leading", spacing: 0, ...LEFT },   // small and medium
  t(isNow(ctx, r) ? r.m.name : r.m.name + " \u00B7 " + dayShort(ctx, r) + (r.est ? " ~" : ""), 15, "semibold", { color: r.m.col, ...LEFT }),
  clock(ctx, r, 28, 15));
const big = (ctx, P_, r) => VStack({ align: "leading", spacing: 0, height: 82, ...LEFT },   // large, extraLarge, extraWide
  HStack({ spacing: 6, maxWidth: "infinity" }, Icon(r.m.icon, { font: 17, style: "bold", color: r.m.col, label: r.m.full }), t(r.m.full, 15, "semibold", { color: r.m.col, ...LEFT }), second(dayLong(ctx, r), 15, { fixedSize: true })),
  HStack({ spacing: 8, align: "baseline", maxWidth: "infinity" }, clock(ctx, r, 34, 15), second(kr(r.avg), 15, { fixedSize: true })),
  second(until(ctx, P_, r), 15, { padding: { top: 2 }, ...LEFT }));
const chart = (P_, h) => Chart({ type: "bar", data: P_.sl.map((x, i) => { const w = P_.res.find(r => i >= r.j && i < r.j + r.k); return { x: String(i), y: x.c, color: w ? w.m.col : BASE }; }), barWidth: 0.9, xAxis: false, yAxis: false, height: h, maxWidth: "infinity", label: "Your price over the next 24 hours, cheapest cycle windows highlighted" });
const stats = (ctx, P_, title) => VStack({ align: "leading", spacing: 0, maxWidth: "infinity", height: title ? 128 : 96 },
  title ? t("Next 24 h", 17, "semibold", { height: 32, ...LEFT }) : null,
  [["Now", kr(P_.sl[0].c)], ["Lowest", kr(P_.lo.c) + " \u00B7 " + tf(ctx, P_.lo.t)], ["Highest", kr(P_.hi.c) + " \u00B7 " + tf(ctx, P_.hi.t)]].map(([a, b]) => HStack({ height: 32, maxWidth: "infinity" }, second(a, 15, LEFT), t(b, 15, "semibold", { monospacedDigit: true, fixedSize: true }))));
const foot = second("Your price incl. tariffs \u00B7 dishes done by 06:30", 13, { height: 16, ...LEFT });
const refresh = o => round("arrow-clockwise", "Refresh", "refresh", {}, { frameAlign: "topTrailing", ...o });

widget = {
  layout: 2,
  initialState: { t: [], h: [], c: null, m: null }, refreshMinutes: 60,
  async load(ctx) {
    const r = await fetch(URL_);
    if (!r.ok) throw new Error("HTTP " + r.status + " for day-ahead prices: " + (await r.text()).slice(0, 200));
    const rec = ((await r.json()).records || []).filter(x => typeof x.DayAheadPriceDKK === "number" && x.TimeUTC && x.TimeDK);
    if (rec.length < 96) throw new Error("Too few price records");
    const s = ctx.state;
    s.t = rec.map(x => Date.parse(x.TimeUTC + "Z")); s.h = rec.map(x => +x.TimeDK.slice(11, 13));
    s.m = rec.map(x => +x.TimeDK.slice(11, 13) * 60 + +x.TimeDK.slice(14, 16));
    s.c = rec.map((x, i) => Math.round((x.DayAheadPriceDKK / 1000 * 1.25 + tariff(s.h[i]) + FIXED) * 1000) / 1000);
  },
  timeline(ctx) { return [1, 2, 3, 4, 5, 6].map(k => ({ at: ctx.now + k * 3600000, state: {} })); },
  leftOut: { small: ["refresh"] },
  actions: { async refresh(ctx) { await widget.load(ctx); } },
  render(ctx) {
    const f = ctx.family, ch = ctx.height - 40, col = { ...root, align: "leading", spacing: 8, ...(f === "extraWide" ? { padding: 0 } : {}) }, P_ = plan(ctx);
    if (!P_) return VStack({ ...col, align: "center", spacing: 12 }, Icon("lightning", { font: 28, style: "duotone", color: ink, fill: BLUE, label: "Power prices" }), t(ctx.loadError ? "No prices" : "Loading", f === "small" ? 20 : 28, "bold", { minScale: 0.7 }));
    const [a, b] = P_.res;
    if (f === "small") return VStack({ ...col, spacing: 10 }, card(ctx, a), card(ctx, b));
    if (f === "medium") return HStack({ ...col, align: "top", spacing: 12 }, VStack({ align: "leading", spacing: 10, width: 150 }, card(ctx, a), card(ctx, b)),
      VStack({ spacing: 4, maxWidth: "infinity" }, HStack({ maxWidth: "infinity" }, Spacer(), refresh()), chart(P_, 78)));
    if (f === "extraWide") return HStack({ ...col, align: "top", spacing: 32 },
      VStack({ align: "leading", spacing: 8, width: 335 }, t("Best start", 17, "semibold", { height: 32, ...LEFT }), big(ctx, P_, a), big(ctx, P_, b), foot),
      VStack({ align: "leading", spacing: 8, width: 335 }, HStack({ height: 32, maxWidth: "infinity" }, t("Next 24 h", 17, "semibold", LEFT), refresh({ offset: { x: 0, y: -4 } })), chart(P_, ch - 32 - 96 - 24), stats(ctx, P_, false)));
    const head = HStack({ height: 32, maxWidth: "infinity" }, t("Best start", 17, "semibold", LEFT), refresh()), xl = f === "extraLarge";
    return VStack(col, head, big(ctx, P_, a), big(ctx, P_, b), chart(P_, ch - (xl ? 380 : 244)), foot, xl ? stats(ctx, P_, true) : null);
  },
  extraWide: ctx => widget.render(ctx),
  lockScreen: {
    circular: ctx => { const P_ = plan(ctx); return VStack({ spacing: 0 }, t("Dish", 13, "semibold", { color: "secondary" }), t(P_ ? word(ctx, P_.res[0]) : "\u2026", 15, "bold", { minScale: 0.6 })); },
    rectangular: ctx => { const P_ = plan(ctx); return VStack({ align: "leading", spacing: 0, ...LEFT }, t("Best start", 15, "semibold"), t("Dishwasher " + (P_ ? word(ctx, P_.res[0]) : "\u2026"), 15, "regular", { minScale: 0.7 }), t("Washer " + (P_ ? word(ctx, P_.res[1]) : "\u2026"), 15, "regular", { minScale: 0.7 })); },
    inline: ctx => { const P_ = plan(ctx); return Text(P_ ? "Dish " + word(ctx, P_.res[0]) + " \u00B7 Wash " + word(ctx, P_.res[1]) : "Machine start times"); },
  },
};
