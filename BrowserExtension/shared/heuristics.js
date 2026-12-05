// MacGet extension — pure logic, no browser APIs.
//
// Everything here is a plain function over plain data. That is the point: this
// is the part of the extension where the subtle bugs live (the capture policy,
// host-suffix matching, the burst limit), and keeping it free of `chrome`/
// `browser` access is what makes it testable under `node --test`.
//
// Loaded three ways, which is why it defines globals rather than using ES modules:
//   Chrome   — importScripts("heuristics.js") from the MV3 service worker
//   Firefox  — first entry in manifest background.scripts
//   Node     — require()d by test/, via the module.exports guard at the bottom

"use strict";

// ---- capture policy corpora -------------------------------------------------

/** Content types that are never a file download: pages, images, page assets. */
const SKIP_MIME = [
  "text/html", "application/xhtml+xml", "multipart/related", "message/rfc822",
  "text/css", "text/javascript", "application/json",
];

/** File types worth handing over even when the browser does not know the size yet. */
const FILE_EXTENSIONS = [
  "zip", "7z", "rar", "tar", "gz", "bz2", "xz", "zst",
  "dmg", "pkg", "iso", "img", "exe", "msi", "apk", "deb", "rpm", "bin", "appimage",
  "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
  "mp4", "mkv", "mov", "avi", "mp3", "flac", "wav", "epub",
];

/**
 * MIME subtypes (the part after the slash) that name an allowlisted file type
 * under a different spelling. Keyed by subtype only, so the table never spells
 * out a top-level type.
 */
const MIME_SUBTYPE_EXT = {
  "x-7z-compressed": "7z", "vnd.rar": "rar", "x-rar-compressed": "rar", "x-tar": "tar",
  "gzip": "gz", "x-gzip": "gz", "x-bzip2": "bz2", "x-xz": "xz", "zstd": "zst",
  "x-apple-diskimage": "dmg", "x-iso9660-image": "iso", "x-msdownload": "exe",
  "x-msi": "msi", "vnd.android.package-archive": "apk", "vnd.debian.binary-package": "deb",
  "x-debian-package": "deb", "x-rpm": "rpm", "msword": "doc",
  "vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
  "vnd.ms-excel": "xls", "vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
  "vnd.ms-powerpoint": "ppt", "vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
  "quicktime": "mov", "x-matroska": "mkv", "mpeg": "mp3", "x-flac": "flac", "x-wav": "wav",
  "epub+zip": "epub",
};

const DEFAULT_MIN_SIZE_BYTES = 1024 * 1024;

// ---- URL predicates ---------------------------------------------------------

/** Hostname of `url`, or "" when it does not parse. */
function hostnameOf(url) {
  try {
    return new URL(url).hostname;
  } catch (_) {
    return "";
  }
}

/**
 * Suffix-aware host match. `sub.bit.ly` matches `bit.ly`; `evil-bit.ly` does
 * not — the boundary dot is required, otherwise any host merely *ending* in the
 * listed string would be blocked.
 */
function matchesHost(host, list) {
  if (!host || !Array.isArray(list)) return false;
  const h = host.toLowerCase();
  return list.some((entry) => {
    if (!entry) return false;
    const e = String(entry).toLowerCase().replace(/^\.+/, "");
    return h === e || h.endsWith("." + e);
  });
}

/** Only http(s) is capturable — Macget cannot re-fetch blob:/data:/extension:. */
function isCapturable(url) {
  return /^https?:\/\//i.test(url || "");
}

/** True when the user has explicitly denylisted this host. */
function isDenied(host, denylist) {
  return matchesHost(host, denylist || []);
}

/**
 * Best-effort filename from a URL, for capture paths that have no download item
 * to read one from (context menus). Returns undefined rather than a guess when
 * the path has no usable last segment — Macget's own resolver is better at this
 * than we are, and an empty string would override it.
 */
function filenameFromUrl(url) {
  try {
    const path = new URL(url).pathname;
    const last = decodeURIComponent(path.split("/").filter(Boolean).pop() || "");
    return last && last !== "/" ? last : undefined;
  } catch (_) {
    return undefined;
  }
}

// ---- capture policy ---------------------------------------------------------

/** Lowercased MIME with parameters stripped: "Text/HTML; charset=x" -> "text/html". */
function normalizeMime(mime) {
  return String(mime || "").split(";")[0].trim().toLowerCase();
}

/** Lowercased extension of the URL's last path segment, or "". */
function urlExtension(url) {
  try {
    const last = new URL(url).pathname.split("/").filter(Boolean).pop() || "";
    const dot = last.lastIndexOf(".");
    return dot > 0 ? decodeURIComponent(last.slice(dot + 1)).toLowerCase() : "";
  } catch (_) {
    return "";
  }
}

/** True when the MIME names a file type on the allowlist. */
function mimeIsFileType(mime) {
  const subtype = mime.split("/")[1] || "";
  if (!subtype) return false;
  if (FILE_EXTENSIONS.includes(subtype)) return true;
  if (FILE_EXTENSIONS.includes(subtype.replace(/^x-/, ""))) return true;
  return Object.prototype.hasOwnProperty.call(MIME_SUBTYPE_EXT, subtype);
}

/**
 * Should this browser download be handed to MacGet? The whole capture policy in
 * one place: anything that is not clearly a real file download stays in the
 * browser. `item` is a downloads.DownloadItem; `cfg` carries `minSizeBytes`
 * (default 1 MB, 0 = any known size) and `denylist`.
 */
function captureDecision(item, cfg) {
  const no = (reason) => ({ capture: false, reason });
  if (!item) return no("invalid");
  if (item.state !== "in_progress") return no("not-in-progress");
  if (item.incognito) return no("incognito");
  if (item.byExtensionId) return no("other-extension");

  const url = item.finalUrl || item.url;
  if (!isCapturable(url)) return no("scheme");
  const config = cfg || {};
  if (isDenied(hostnameOf(url), config.denylist)) return no("denied");

  const mime = normalizeMime(item.mime);
  if (SKIP_MIME.includes(mime) || mime.startsWith("image/")) return no("not-a-file");

  const size = item.totalBytes > 0 ? item.totalBytes : (item.fileSize > 0 ? item.fileSize : 0);
  if (size > 0) {
    const min = Number.isFinite(config.minSizeBytes) && config.minSizeBytes >= 0
      ? config.minSizeBytes
      : DEFAULT_MIN_SIZE_BYTES;
    return size >= min ? { capture: true, reason: "ok" } : no("small");
  }
  if (FILE_EXTENSIONS.includes(urlExtension(url)) || mimeIsFileType(mime)) {
    return { capture: true, reason: "ok" };
  }
  return no("unknown-size");
}

// ---- burst limit and dedupe -------------------------------------------------

const DEDUPE_MS = 15000;
const BURST_WINDOW_MS = 10000;
const BURST_MAX = 25;

/**
 * Rate gate for handoffs. `state` is a plain `{ windowStart, count, recent }`
 * object the caller keeps in storage.session so it survives a worker restart.
 * A URL handed off in the last 15 s is a duplicate; past 25 handoffs in 10 s the
 * excess is skipped. Either way the download simply stays in the browser — the
 * gate never turns capture off. Returns a new state; never mutates the input.
 */
function burstGate(state, url, now) {
  const prev = state || {};
  const recent = {};
  for (const [u, ts] of Object.entries(prev.recent || {})) {
    if (now - ts <= DEDUPE_MS) recent[u] = ts;
  }
  let windowStart = Number.isFinite(prev.windowStart) ? prev.windowStart : now;
  let count = Number.isFinite(prev.count) ? prev.count : 0;
  if (now - windowStart > BURST_WINDOW_MS) {
    windowStart = now;
    count = 0;
  }
  if (Object.prototype.hasOwnProperty.call(recent, url)) {
    return { allow: false, reason: "duplicate", state: { windowStart, count, recent } };
  }
  if (count >= BURST_MAX) {
    return { allow: false, reason: "burst", state: { windowStart, count, recent } };
  }
  recent[url] = now;
  return { allow: true, reason: "ok", state: { windowStart, count: count + 1, recent } };
}

// ---- history ----------------------------------------------------------------

/**
 * Prepend `entry` to `list` and clamp to `cap`, newest first. Returns a new
 * array; never mutates the input, so callers can write it straight back to
 * storage without aliasing surprises.
 */
function pushHistory(list, entry, cap) {
  const limit = Number.isFinite(cap) && cap > 0 ? cap : 20;
  const next = [entry].concat(Array.isArray(list) ? list : []);
  return next.slice(0, limit);
}

// ---- display formatters -----------------------------------------------------

function formatBytes(n) {
  if (!Number.isFinite(n) || n <= 0) return "";
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = n;
  let i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i += 1;
  }
  const rounded = value >= 100 || i === 0 ? Math.round(value) : Math.round(value * 10) / 10;
  return `${rounded} ${units[i]}`;
}

/** Compact relative time for the recent-captures list. */
function relativeTime(then, now) {
  const delta = Math.max(0, (now || 0) - (then || 0));
  const sec = Math.floor(delta / 1000);
  if (sec < 45) return "just now";
  const min = Math.floor(sec / 60);
  if (min < 60) return `${Math.max(1, min)}m ago`;
  const hr = Math.floor(min / 60);
  if (hr < 24) return `${hr}h ago`;
  const day = Math.floor(hr / 24);
  return day < 7 ? `${day}d ago` : `${Math.floor(day / 7)}w ago`;
}

// Node test harness only; browsers ignore this and use the globals above.
if (typeof module !== "undefined" && module.exports) {
  module.exports = {
    SKIP_MIME,
    FILE_EXTENSIONS,
    DEFAULT_MIN_SIZE_BYTES,
    hostnameOf,
    matchesHost,
    isCapturable,
    isDenied,
    captureDecision,
    burstGate,
    filenameFromUrl,
    pushHistory,
    formatBytes,
    relativeTime,
  };
}
