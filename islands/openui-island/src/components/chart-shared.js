import React from "react";

/*
 * What QuadrantChart and ParetoChart share. Both draw at their box's pixel width, not a scaled
 * viewBox, so 10.5 px type stays 10.5 px (see diagram-text.js).
 */

/** Width before the box has been measured, and in `node --test`. */
export const FALLBACK_WIDTH = 480;

/**
 * The box's own width, read before paint and again on every resize. Same
 * shape as Flow.js's `useAvailableWidth`, minus the host override.
 */
export function useChartWidth(ref) {
  const [width, setWidth] = React.useState(FALLBACK_WIDTH);
  React.useLayoutEffect(() => {
    const el = ref.current;
    if (!el) return undefined;
    const read = () => {
      const w = el.clientWidth;
      if (w > 0) setWidth((prev) => (Math.abs(prev - w) < 1 ? prev : w));
    };
    read();
    if (typeof ResizeObserver === "undefined") return undefined;
    const observer = new ResizeObserver(read);
    observer.observe(el);
    return () => observer.disconnect();
  }, [ref]);
  return width;
}

/** A finite number, or undefined. Streaming args arrive half-written. */
export function finite(value) {
  const n = typeof value === "number" ? value : typeof value === "string" && value.trim() !== "" ? Number(value) : NaN;
  return Number.isFinite(n) ? n : undefined;
}

/** "1,240", "12.5", "48k": short enough for a tick or a bar top. */
export function formatNumber(value) {
  const n = Number(value);
  if (!Number.isFinite(n)) return "";
  if (Math.abs(n) >= 10000) {
    return new Intl.NumberFormat("en", { notation: "compact", maximumFractionDigits: 1 }).format(n);
  }
  return new Intl.NumberFormat("en", { maximumFractionDigits: Math.abs(n) < 10 ? 2 : 1 }).format(n);
}

/** Cut a label to `maxChars`, ending in an ellipsis when cut. */
export function clipText(text, maxChars) {
  const s = String(text ?? "");
  if (s.length <= maxChars) return s;
  return `${s.slice(0, Math.max(1, maxChars - 1)).trimEnd()}…`;
}

/**
 * Ticks at 1, 2, 2.5 or 5 times a power of ten, about `count` of them from
 * `lo` to `hi`, with the ends rounded out to whole ticks. A range of one
 * value is widened by one either side so it still has room.
 */
export function niceTicks(lo, hi, count = 5) {
  if (!(hi > lo)) return { lo: lo - 1, hi: lo + 1, ticks: [lo - 1, lo, lo + 1] };
  const raw = (hi - lo) / Math.max(1, count);
  const power = 10 ** Math.floor(Math.log10(raw));
  const step = [1, 2, 2.5, 5, 10].map((m) => m * power).find((v) => v >= raw) ?? 10 * power;
  const a = Math.floor(lo / step) * step;
  const b = Math.ceil(hi / step) * step;
  const ticks = [];
  for (let v = a; v <= b + step / 1e6; v += step) ticks.push(Math.round(v / step) * step);
  return { lo: a, hi: b, ticks };
}

/*
 * Clock times: a log's "15:56:37" read onto one seconds scale and written back the way a reader
 * says them.
 */

// Hours 0 to 23; minutes and seconds 0 to 59.
const CLOCK_RE = /^([01]?\d|2[0-3]):([0-5]\d)(?::([0-5]\d)(?:\.(\d{1,3}))?)?$/;
const ISO_RE =
  /^(\d{4})-(\d{2})-(\d{2})[T ]([01]\d|2[0-3]):([0-5]\d)(?::([0-5]\d)(?:[.,](\d+))?)?\s*(Z|([+-])(\d{2}):?(\d{2})?)?$/i;

/**
 * `"HH:MM"`, `"HH:MM:SS"`, `"HH:MM:SS.sss"` as seconds of the day, or an ISO 8601 date-time.
 * An ISO time with a zone is the instant in seconds since 1970, with `offset` its zone's seconds
 * east of UTC; without a zone it is its wall clock, `offset` undefined.
 * `{ seconds, iso, offset }`, or undefined for anything else (numbers included).
 */
export function parseClockTime(value) {
  if (typeof value !== "string") return undefined;
  const s = value.trim();
  let m = CLOCK_RE.exec(s);
  if (m) {
    const hours = Number(m[1]);
    const seconds = hours * 3600 + Number(m[2]) * 60 + Number(m[3] ?? 0) + (m[4] ? Number(`0.${m[4]}`) : 0);
    return { seconds, iso: false };
  }
  m = ISO_RE.exec(s);
  if (m) {
    const day = Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3])) / 1000;
    const hours = Number(m[4]);
    if (!Number.isFinite(day)) return undefined;
    const time = hours * 3600 + Number(m[5]) * 60 + Number(m[6] ?? 0) + (m[7] ? Number(`0.${m[7]}`) : 0);
    let offset;
    if (m[8]) {
      offset = m[8].toUpperCase() === "Z" ? 0 : (m[9] === "-" ? -1 : 1) * (Number(m[10]) * 3600 + Number(m[11] ?? 0) * 60);
    }
    return { seconds: day + time - (offset ?? 0), iso: true, offset };
  }
  return undefined;
}

/** Tick steps a clock is read in: seconds, minutes, hours. */
const CLOCK_STEPS = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400];

/**
 * Clock ticks from `lo` to `hi` seconds at the smallest step in
 * `CLOCK_STEPS` (whole days past a day) whose rounded-out range,
 * `ceil(hi / step) - floor(lo / step)` intervals, is at most `count`.
 * `count` is a number, or a function of the step, for labels whose width
 * changes with the step. A range of one time is widened by 30 s either
 * side.
 */
export function clockTicks(lo, hi, count = 6) {
  let a0 = lo;
  let b0 = hi;
  if (!(b0 > a0)) {
    a0 -= 30;
    b0 += 30;
  }
  const limit = (s) => Math.max(1, typeof count === "function" ? count(s) : count);
  const intervals = (s) => Math.ceil(b0 / s - 1e-9) - Math.floor(a0 / s + 1e-9);
  let step = CLOCK_STEPS.find((s) => intervals(s) <= limit(s));
  if (step === undefined) {
    let days = 2;
    while (intervals(days * 86400) > limit(days * 86400) && days < 3650) days += 1;
    step = days * 86400;
  }
  const a = Math.floor(a0 / step) * step;
  const b = Math.ceil(b0 / step) * step;
  const ticks = [];
  for (let v = a; v <= b + step / 1e6; v += step) ticks.push(Math.round(v / step) * step);
  return { lo: a, hi: b, ticks, step };
}

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/**
 * Seconds as a clock: "15:57" or "15:57:12" (with ".250" when the time has
 * milliseconds), and "30 Nov 15:57" when `withDate`. A time past midnight
 * reads as the next day's clock.
 */
export function formatClock(value, { withSeconds = true, withDate = false } = {}) {
  const total = Math.round(Number(value) * 1000);
  if (!Number.isFinite(total)) return "";
  const dayMs = 86400000;
  const day = Math.floor(total / dayMs);
  const rest = total - day * dayMs;
  const pad = (n) => String(n).padStart(2, "0");
  const hh = Math.floor(rest / 3600000);
  const mm = Math.floor((rest % 3600000) / 60000);
  const ss = Math.floor((rest % 60000) / 1000);
  const ms = rest % 1000;
  let text = `${pad(hh)}:${pad(mm)}`;
  if (withSeconds) text += `:${pad(ss)}${ms ? `.${String(ms).padStart(3, "0")}` : ""}`;
  if (!withDate) return text;
  const date = new Date(day * dayMs);
  return `${date.getUTCDate()} ${MONTHS[date.getUTCMonth()]} ${text}`;
}
