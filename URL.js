// =====================================================================
// 短链接服务（Cloudflare Worker，module 格式，单文件）
//
// 绑定：
//   LINKS   KV 命名空间（必填）—— 短链数据、哈希索引、点击统计、会话吊销
//   CLICKS  Analytics Engine 数据集（可选）—— 点击明细，绑定了才写
//
// 环境变量（机密用 secret_text，普通配置用 plain_text）：
//   ADMIN_PASS               管理后台密码（必填，机密）
//   SESSION_SECRET           会话签名密钥（机密，建议设置；不设则用 ADMIN_PASS 签名）
//   ADMIN_PATH               后台路径，默认 /admin
//   CAPTCHA_ENABLED          是否开启 Turnstile 人机验证：true/false
//   TURNSTILE_SITE_KEY       Turnstile 站点密钥（公开）
//   TURNSTILE_SECRET_KEY     Turnstile 机密密钥（机密）
//   BLOCK_AI_CRAWLERS        是否服务端硬阻断已知 AI 爬虫：true/false
//   LONG_DOMAIN_BLACKLIST    长链接域名黑名单，逗号或换行分隔，含子域名
//                            （别名：DOMAIN_BLACKLIST、LONG_URL_DOMAIN_BLACKLIST）
//   SUFFIX_BLACKLIST         短链后缀黑名单，逗号或换行分隔
//                            （别名：SHORT_SUFFIX_BLACKLIST、SHORT_LINK_SUFFIX_BLACKLIST）
//   ALLOW_PRIVATE_TARGETS    是否允许缩短 localhost/内网 IP 链接：true/false，默认 false
//
// KV 数据布局：
//   <key>              -> 长链接，metadata: {createdAt, expiresAt?, pwSalt?, pwHash?, pwPlain?, url, urlFull}（pwPlain 供后台显示密码）
//   <sha512(长链接)>   -> key（去重索引，128 位十六进制）
//   SYS_STATS_<key>    -> 点击数（近似值，内存聚合后批量落盘）
//   SYS_REVOKED_<nonce>-> 已退出会话的吊销标记（带 TTL）
// =====================================================================

// ==================== 配置 ====================
const ADMIN_SESSION_COOKIE = "__Host-admin_session";
const ADMIN_SESSION_TTL_MS = 60 * 60 * 1000; // 会话 1 小时
const ADMIN_LOGIN_WINDOW_MS = 5 * 60 * 1000;
const ADMIN_LOGIN_MAX_FAILURES = 3;
const ADMIN_LOGIN_LOCKOUT_MS = 15 * 60 * 1000;
const ADMIN_MUTATION_WINDOW_MS = 60 * 1000;
const ADMIN_MUTATION_MAX_REQUESTS = 60;
const PUBLIC_CREATE_WINDOW_MS = 60 * 1000;
const PUBLIC_CREATE_MAX_REQUESTS = 10;
const LINK_PASSWORD_WINDOW_MS = 5 * 60 * 1000;
const LINK_PASSWORD_MAX_FAILURES = 5;
const LINK_PASSWORD_LOCKOUT_MS = 15 * 60 * 1000;
const ADMIN_LIST_CACHE_TTL_MS = 4000;
const MAX_BODY_BYTES = 4096;
const MAX_URL_LENGTH = 4096;
const MAX_KEY_LENGTH = 32;
const KEY_PATTERN = /^[a-zA-Z0-9_-]{1,32}$/;

function isTruthyEnv(v) {
  if (typeof v !== "string") return false;
  const s = v.trim().toLowerCase();
  return s === "true" || s === "1" || s === "yes" || s === "y" || s === "on";
}

function splitEnvList(raw) {
  return String(raw || "")
    .split(/\r?\n|,/)
    .map((l) => String(l || "").split("#")[0].trim())
    .filter((l) => l.length > 0);
}

function normalizeAdminPath(p) {
  let v = (typeof p === "string" ? p : "").trim();
  if (!v) v = "/admin";
  if (!v.startsWith("/")) v = "/" + v;
  while (v.length > 1 && v.endsWith("/")) v = v.slice(0, -1);
  if (v === "/") v = "/admin";
  return v;
}

function normalizeHostRule(rule) {
  let r = String(rule || "").trim().toLowerCase();
  if (!r) return "";
  r = r.replace(/^https?:\/\//, "");
  r = r.split("/")[0].split(":")[0];
  r = r.replace(/^\*\./, "").replace(/^\./, "").replace(/\.$/, "");
  return r;
}

let __configCache = null;
function buildConfig(env) {
  const rawDomainBlacklist =
    (typeof env.LONG_DOMAIN_BLACKLIST === "string" && env.LONG_DOMAIN_BLACKLIST) ||
    (typeof env.DOMAIN_BLACKLIST === "string" && env.DOMAIN_BLACKLIST) ||
    (typeof env.LONG_URL_DOMAIN_BLACKLIST === "string" && env.LONG_URL_DOMAIN_BLACKLIST) || "";
  const rawSuffixBlacklist =
    (typeof env.SUFFIX_BLACKLIST === "string" && env.SUFFIX_BLACKLIST) ||
    (typeof env.SHORT_SUFFIX_BLACKLIST === "string" && env.SHORT_SUFFIX_BLACKLIST) ||
    (typeof env.SHORT_LINK_SUFFIX_BLACKLIST === "string" && env.SHORT_LINK_SUFFIX_BLACKLIST) || "";
  const signature = [
    env.ADMIN_PASS, env.SESSION_SECRET, env.ADMIN_PATH, env.CAPTCHA_ENABLED,
    env.TURNSTILE_SITE_KEY, env.TURNSTILE_SECRET_KEY, env.BLOCK_AI_CRAWLERS,
    rawDomainBlacklist, rawSuffixBlacklist, env.ALLOW_PRIVATE_TARGETS,
  ].join("\u0000");
  if (__configCache && __configCache.signature === signature) return __configCache.config;

  const adminPass = typeof env.ADMIN_PASS === "string" ? env.ADMIN_PASS.trim() : "";
  const sessionSecret = typeof env.SESSION_SECRET === "string" && env.SESSION_SECRET.trim()
    ? env.SESSION_SECRET.trim() : adminPass;
  const adminBase = normalizeAdminPath(typeof env.ADMIN_PATH === "string" ? env.ADMIN_PATH : "");
  const config = {
    adminPass,
    sessionSecret,
    adminBase,
    adminApiBase: adminBase + "/api",
    captchaEnabled: isTruthyEnv(env.CAPTCHA_ENABLED),
    turnstileSiteKey: typeof env.TURNSTILE_SITE_KEY === "string" ? env.TURNSTILE_SITE_KEY.trim() : "",
    turnstileSecretKey: typeof env.TURNSTILE_SECRET_KEY === "string" ? env.TURNSTILE_SECRET_KEY.trim() : "",
    blockAiCrawlers: isTruthyEnv(env.BLOCK_AI_CRAWLERS),
    allowPrivateTargets: isTruthyEnv(env.ALLOW_PRIVATE_TARGETS),
    domainBlacklist: splitEnvList(rawDomainBlacklist).map(normalizeHostRule).filter(Boolean),
    suffixBlacklist: new Set(splitEnvList(rawSuffixBlacklist).map((r) => r.replace(/^\/+/, "").toLowerCase()).filter(Boolean)),
  };
  __configCache = { signature, config };
  return config;
}

const SECURITY_HEADERS = {
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "X-Frame-Options": "DENY",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
  "Content-Security-Policy": "default-src 'self'; base-uri 'none'; object-src 'none'; frame-ancestors 'none'; form-action 'self'; script-src 'self' 'unsafe-inline' https://challenges.cloudflare.com; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self' https://challenges.cloudflare.com; frame-src https://challenges.cloudflare.com; font-src 'self' data:",
};

function jsonResponse(data, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...SECURITY_HEADERS, "content-type": "application/json;charset=UTF-8", "cache-control": "no-store", ...extraHeaders },
  });
}
function jsonError(message, status, extraHeaders = {}) {
  return jsonResponse({ error: message }, status, extraHeaders);
}

// ==================== 限速（单 isolate 内存，防刷的硬防线请另配 Cloudflare 速率限制规则） ====================
const __rate = new Map();

function getClientIp(request) {
  return String(request.headers.get("CF-Connecting-IP") || "unknown").trim() || "unknown";
}

function rateEntry(key, windowMs, now) {
  let item = __rate.get(key);
  if (!item || (now - item.windowStart >= windowMs && item.lockedUntil <= now)) {
    item = { windowStart: now, windowMs, count: 0, lockedUntil: 0 };
    __rate.set(key, item);
  }
  if (__rate.size > 2000) {
    for (const [k, v] of __rate) {
      if (v.lockedUntil <= now && now - v.windowStart >= Math.max(v.windowMs, ADMIN_LOGIN_LOCKOUT_MS)) __rate.delete(k);
    }
  }
  return item;
}

// 计数型限速：每次调用都计数，超限拒绝（公开创建、管理操作）
function consumeRateLimit(key, windowMs, max) {
  const now = Date.now();
  const item = rateEntry(key, windowMs, now);
  item.count++;
  if (item.count > max) {
    return { allowed: false, retryAfter: Math.max(1, Math.ceil((item.windowStart + windowMs - now) / 1000)) };
  }
  return { allowed: true, retryAfter: 0 };
}

// 失败型限速：只查锁定状态，失败时另行记录（登录、链接密码）
function checkRateLock(key) {
  const now = Date.now();
  const item = __rate.get(key);
  if (item && item.lockedUntil > now) {
    return { allowed: false, retryAfter: Math.ceil((item.lockedUntil - now) / 1000) };
  }
  return { allowed: true, retryAfter: 0 };
}

function recordRateFailure(key, windowMs, maxFailures, lockoutMs) {
  const now = Date.now();
  const item = rateEntry(key, windowMs, now);
  item.count++;
  if (item.count >= maxFailures) item.lockedUntil = now + lockoutMs;
}

function clearRateLimit(key) {
  __rate.delete(key);
}

// ==================== 加密 / 会话 ====================
function base64UrlEncode(bytes) {
  let binary = "";
  const arr = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  for (let i = 0; i < arr.length; i++) binary += String.fromCharCode(arr[i]);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function base64UrlDecode(text) {
  const s = String(text || "").replace(/-/g, "+").replace(/_/g, "/");
  const padded = s + "=".repeat((4 - (s.length % 4)) % 4);
  const binary = atob(padded);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) out[i] = binary.charCodeAt(i);
  return out;
}

let __hmacKeyCache = null;
async function hmacSha256(keyText, message) {
  if (!__hmacKeyCache || __hmacKeyCache.keyText !== keyText) {
    const key = await crypto.subtle.importKey(
      "raw", new TextEncoder().encode(keyText),
      { name: "HMAC", hash: "SHA-256" }, false, ["sign"]
    );
    __hmacKeyCache = { keyText, key };
  }
  return new Uint8Array(await crypto.subtle.sign("HMAC", __hmacKeyCache.key, new TextEncoder().encode(message)));
}

function timingSafeEqual(a, b) {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

function constantTimeStringEqual(a, b) {
  const aa = new TextEncoder().encode(String(a));
  const bb = new TextEncoder().encode(String(b));
  const max = Math.max(aa.length, bb.length);
  let diff = aa.length ^ bb.length;
  for (let i = 0; i < max; i++) {
    diff |= (aa[i % (aa.length || 1)] || 0) ^ (bb[i % (bb.length || 1)] || 0);
  }
  return diff === 0;
}

async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function sha512Hex(text) {
  const digest = await crypto.subtle.digest("SHA-512", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(digest)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

function randomHex(bytes) {
  const arr = new Uint8Array(bytes);
  crypto.getRandomValues(arr);
  return Array.from(arr).map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function createAdminSession(cfg, existingNonce) {
  const exp = Date.now() + ADMIN_SESSION_TTL_MS;
  const nonce = existingNonce || base64UrlEncode(crypto.getRandomValues(new Uint8Array(18)));
  const payload = "v1." + exp + "." + nonce;
  const sig = base64UrlEncode(await hmacSha256(cfg.sessionSecret, payload));
  return { token: payload + "." + sig, exp, nonce };
}

// 有操作就续期：每次已登录的管理 API 请求都把会话延长一个 TTL（闲置满 TTL 才过期）
async function renewSession(cfg, session) {
  const { token, exp } = await createAdminSession(cfg, session.nonce);
  return {
    exp,
    headers: {
      "Set-Cookie": sessionCookie(token),
      "X-Session-Expires-At": String(exp),
    },
  };
}

async function withRenewedSession(cfg, session, response) {
  const { headers } = await renewSession(cfg, session);
  const renewed = new Response(response.body, response);
  for (const [k, v] of Object.entries(headers)) renewed.headers.set(k, v);
  return renewed;
}

function getCookie(request, name) {
  const raw = request.headers.get("Cookie") || "";
  for (const part of raw.split(";")) {
    const idx = part.indexOf("=");
    if (idx < 0) continue;
    if (part.slice(0, idx).trim() === name) return part.slice(idx + 1).trim();
  }
  return "";
}

const __revokedNonces = new Map(); // nonce -> exp（本 isolate 内的吊销记录，KV 里还有一份跨 isolate 的）

async function verifyAdminSession(cfg, env, request) {
  const token = getCookie(request, ADMIN_SESSION_COOKIE);
  if (!token || !cfg.sessionSecret) return null;
  const parts = token.split(".");
  if (parts.length !== 4 || parts[0] !== "v1") return null;
  const exp = Number(parts[1]);
  if (!Number.isFinite(exp) || exp <= Date.now()) return null;
  if (!/^[A-Za-z0-9_-]{16,64}$/.test(parts[2]) || !/^[A-Za-z0-9_-]{40,64}$/.test(parts[3])) return null;
  try {
    const expected = await hmacSha256(cfg.sessionSecret, parts.slice(0, 3).join("."));
    if (!timingSafeEqual(expected, base64UrlDecode(parts[3]))) return null;
  } catch {
    return null;
  }
  const nonce = parts[2];
  if (__revokedNonces.has(nonce)) return null;
  try {
    if (await env.LINKS.get("SYS_REVOKED_" + nonce)) {
      __revokedNonces.set(nonce, exp);
      return null;
    }
  } catch { /* KV 读失败时只靠内存吊销记录 */ }
  return { exp, nonce };
}

function sessionCookie(token, maxAge = Math.floor(ADMIN_SESSION_TTL_MS / 1000)) {
  return ADMIN_SESSION_COOKIE + "=" + token + "; Max-Age=" + maxAge + "; Path=/; Secure; HttpOnly; SameSite=Strict";
}
function clearSessionCookie() {
  return ADMIN_SESSION_COOKIE + "=; Max-Age=0; Path=/; Secure; HttpOnly; SameSite=Strict";
}

function sameOrigin(request) {
  const origin = request.headers.get("Origin");
  if (!origin) return true; // 非浏览器请求无 Origin；浏览器跨站 POST 必带 Origin
  try { return new URL(origin).origin === new URL(request.url).origin; } catch { return false; }
}

// ==================== 通用校验 ====================
async function readJsonBody(request, maxBytes = MAX_BODY_BYTES) {
  const declared = request.headers.get("Content-Length");
  if (declared !== null) {
    const n = Number(declared);
    if (!Number.isFinite(n) || n < 0 || n > maxBytes) throw new Error("BODY_TOO_LARGE");
  }
  const buf = await request.arrayBuffer();
  if (buf.byteLength > maxBytes) throw new Error("BODY_TOO_LARGE");
  try { return JSON.parse(new TextDecoder().decode(buf)); } catch { throw new Error("INVALID_JSON"); }
}

function bodyErrorResponse(e) {
  return e && e.message === "BODY_TOO_LARGE"
    ? jsonError("请求体过大", 413)
    : jsonError("无效的请求体", 400);
}

function isPlainObject(v) {
  return !!v && typeof v === "object" && !Array.isArray(v);
}

function reservedShortKey(key, cfg) {
  const k = String(key || "").toLowerCase();
  const adminFirstSegment = cfg.adminBase.split("/")[1] || "";
  return new Set([
    "admin", "api", "assets", "robots.txt", "favicon.ico", "favicon.svg", "sitemap.xml",
    adminFirstSegment.toLowerCase(),
  ]).has(k);
}

function isHostBlocked(host, rules) {
  const h = String(host || "").toLowerCase().replace(/\.$/, "");
  if (!h) return false;
  return rules.some((r) => r && (h === r || h.endsWith("." + r)));
}

function isPrivateHost(hostname) {
  let h = String(hostname || "").toLowerCase().replace(/\.$/, "");
  if (h.startsWith("[") && h.endsWith("]")) h = h.slice(1, -1);
  if (!h || h === "localhost" || h.endsWith(".localhost") || h.endsWith(".local") || h.endsWith(".internal") || h.endsWith(".home.arpa")) return true;
  if (h === "::1" || h === "::" || h.startsWith("fe80:") || h.startsWith("fc") && h.includes(":") || h.startsWith("fd") && h.includes(":")) return true;
  if (h.startsWith("::ffff:")) h = h.slice(7);
  const m = h.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
  if (m) {
    const [a, b] = [Number(m[1]), Number(m[2])];
    if (a === 0 || a === 10 || a === 127) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 169 && b === 254) return true;
    if (a === 100 && b >= 64 && b <= 127) return true;
  }
  return false;
}

// 校验长链接，返回 { normalized } 或 { error, status }
function validateTargetUrl(raw, cfg, requestHost) {
  if (typeof raw !== "string" || !raw.trim()) return { error: "链接不能为空", status: 400 };
  const trimmed = raw.trim();
  if (trimmed.length > MAX_URL_LENGTH) return { error: "链接过长", status: 413 };
  let urlObj;
  try { urlObj = new URL(trimmed); } catch { return { error: "链接格式错误", status: 400 }; }
  if (urlObj.protocol !== "http:" && urlObj.protocol !== "https:") {
    return { error: "仅支持 http/https 链接", status: 400 };
  }
  if (urlObj.username || urlObj.password) {
    return { error: "链接不能包含账号密码", status: 400 };
  }
  const host = urlObj.hostname.toLowerCase().replace(/\.$/, "");
  if (!host) return { error: "链接格式错误", status: 400 };
  if (requestHost && host === String(requestHost).toLowerCase().split(":")[0]) {
    return { error: "不能缩短本站链接", status: 400 };
  }
  if (!cfg.allowPrivateTargets && isPrivateHost(host)) {
    return { error: "此长链接域名无法使用", status: 403 };
  }
  if (cfg.domainBlacklist.length && isHostBlocked(host, cfg.domainBlacklist)) {
    return { error: "此长链接域名无法使用", status: 403 };
  }
  return { normalized: urlObj.href };
}

function validateCustomKey(key, cfg) {
  if (!KEY_PATTERN.test(key)) return { error: "后缀只能包含字母、数字、_ 和 -，最长 32 位", status: 400 };
  if (reservedShortKey(key, cfg)) return { error: "该后缀为系统保留路径，不可使用", status: 409 };
  if (cfg.suffixBlacklist.has(key.toLowerCase())) return { error: "该后缀不可用（黑名单）", status: 403 };
  return null;
}

function randomKey(len = 6) {
  const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
  const out = [];
  const limit = 256 - (256 % chars.length);
  while (out.length < len) {
    const arr = crypto.getRandomValues(new Uint8Array(Math.max(16, len * 2)));
    for (const x of arr) {
      if (x >= limit) continue;
      out.push(chars[x % chars.length]);
      if (out.length >= len) break;
    }
  }
  return out.join("");
}

const AI_CRAWLER_NEEDLES = [
  "claude-searchbot", "claudebot", "anthropic-ai", "gptbot", "oai-searchbot",
  "google-extended", "bytespider", "ccbot", "amazonbot", "meta-externalagent",
  "applebot-extended", "perplexitybot", "cohere-ai", "ai2bot", "diffbot",
];
function isAiCrawler(request) {
  const ua = String(request.headers.get("User-Agent") || "").toLowerCase();
  return !!ua && AI_CRAWLER_NEEDLES.some((x) => ua.includes(x));
}

// ==================== 短链元数据 ====================
function truncateForMetadata(url) {
  const enc = new TextEncoder();
  if (enc.encode(url).length <= 600) return { preview: url, full: true };
  let preview = url.slice(0, 600);
  while (preview && enc.encode(preview).length > 600) preview = preview.slice(0, -16);
  return { preview, full: false };
}

function makeMetadata({ createdAt, expiresAt, pwSalt, pwHash, pwPlain, url, maxVisits, autoDelete, deadStatus, deadAt }) {
  const { preview, full } = truncateForMetadata(url);
  const meta = { createdAt: createdAt || 0, url: preview, urlFull: full };
  if (expiresAt) meta.expiresAt = expiresAt;
  if (maxVisits) meta.maxVisits = maxVisits;
  if (autoDelete) meta.autoDelete = 1;
  if (deadStatus) { meta.deadStatus = deadStatus; meta.deadAt = deadAt || Date.now(); }
  if (pwSalt && pwHash) {
    meta.pwSalt = pwSalt; meta.pwHash = pwHash;
    if (pwPlain) meta.pwPlain = pwPlain; // 后台列表显示用（仅管理员可见）
  }
  return meta;
}

function readMetaFields(meta) {
  const m = isPlainObject(meta) ? meta : {};
  const num = (v) => { const n = typeof v === "number" ? v : Number(v); return Number.isFinite(n) && n > 0 ? n : 0; };
  return {
    createdAt: num(m.createdAt),
    expiresAt: num(m.expiresAt),
    hasPassword: !!(m.pwSalt && m.pwHash),
    pwSalt: typeof m.pwSalt === "string" ? m.pwSalt : "",
    pwHash: typeof m.pwHash === "string" ? m.pwHash : "",
    pwPlain: typeof m.pwPlain === "string" ? m.pwPlain : "",
    urlPreview: typeof m.url === "string" ? m.url : "",
    urlFull: m.urlFull === true,
    maxVisits: Math.floor(num(m.maxVisits)),
    autoDelete: m.autoDelete === 1 || m.autoDelete === true,
    deadStatus: Math.floor(num(m.deadStatus)),
    deadAt: num(m.deadAt),
  };
}

async function hashLinkPassword(password) {
  const pwSalt = randomHex(16);
  const pwHash = await sha256Hex(pwSalt + ":" + password);
  return { pwSalt, pwHash };
}

async function verifyLinkPassword(password, fields) {
  if (!fields.pwSalt || !fields.pwHash) return false;
  const candidate = await sha256Hex(fields.pwSalt + ":" + password);
  return constantTimeStringEqual(candidate, fields.pwHash);
}

// 哈希索引维护：只删指向自己的，只写空位或指向自己的
async function removeHashIndex(env, longUrl, key) {
  const candidates = new Set([longUrl]);
  try { candidates.add(new URL(longUrl).href); } catch { /* 旧数据可能不是合法 URL */ }
  for (const candidate of candidates) {
    const hash = await sha512Hex(candidate);
    if ((await env.LINKS.get(hash)) !== key) continue;
    // 若还有另一个无密码、无有效期的 key 指向同一长链接，把去重索引转给它，而不是直接删掉
    let successor = null;
    try {
      const index = await buildAdminIndex(env);
      for (const it of index) {
        if (it.name === key || it.hasPassword || it.expiresAt || it.maxVisits || it.autoDelete) continue;
        if (it.urlFull && it.urlPreview === candidate) { successor = it.name; break; }
        if (!it.urlFull && it.urlPreview && candidate.startsWith(it.urlPreview)) {
          if ((await env.LINKS.get(it.name)) === candidate) { successor = it.name; break; }
        }
      }
    } catch { /* 扫描失败就直接删索引 */ }
    if (successor) await env.LINKS.put(hash, successor);
    else await env.LINKS.delete(hash);
  }
}

async function writeHashIndex(env, normalizedUrl, key) {
  const hash = await sha512Hex(normalizedUrl);
  const existing = await env.LINKS.get(hash);
  if (existing === null || existing === key) {
    if (existing !== key) await env.LINKS.put(hash, key);
  }
  return hash;
}

// ==================== 点击统计（内存聚合 + 批量落盘，近似值；CLICKS 绑定为精确明细） ====================
const __pendingClicks = new Map();
let __pendingClickTotal = 0;
let __pendingClickSince = 0;
let __clickFlushChain = Promise.resolve();

function flushClicks(env) {
  if (!__pendingClicks.size) return Promise.resolve();
  const snapshot = new Map(__pendingClicks);
  __pendingClicks.clear();
  __pendingClickTotal = 0;
  __pendingClickSince = 0;
  __clickFlushChain = __clickFlushChain.then(async () => {
    for (const [key, n] of snapshot) {
      try {
        const cur = parseInt((await env.LINKS.get("SYS_STATS_" + key)) || "0", 10) || 0;
        await env.LINKS.put("SYS_STATS_" + key, String(cur + n));
      } catch { /* 统计落盘失败不影响跳转 */ }
    }
  });
  return __clickFlushChain;
}

function recordClick(env, ctx, key) {
  try {
    if (env.CLICKS && typeof env.CLICKS.writeDataPoint === "function") {
      env.CLICKS.writeDataPoint({ blobs: [key], doubles: [1], indexes: [key] });
    }
  } catch { /* 忽略 */ }
  if (!__pendingClicks.size) __pendingClickSince = Date.now();
  __pendingClicks.set(key, (__pendingClicks.get(key) || 0) + 1);
  __pendingClickTotal++;
  if (ctx && (__pendingClickTotal >= 20 || Date.now() - __pendingClickSince >= 60000)) {
    ctx.waitUntil(flushClicks(env));
  }
}

// ==================== 后台列表索引 ====================
const __adminListCache = { at: 0, items: null };
const __goneKeys = new Map(); // 刚删除/改名的旧后缀 -> 时间戳，过滤 KV 传播延迟带回的幽灵条目
function invalidateAdminListCache() {
  __adminListCache.at = 0;
  __adminListCache.items = null;
}

async function buildAdminIndex(env) {
  const out = [];
  let cursor = undefined;
  while (true) {
    const list = await env.LINKS.list({ cursor, limit: 1000 });
    for (const k of list.keys) {
      if (k.name.length !== 128 && !k.name.startsWith("SYS_")) {
        out.push({ name: k.name, ...readMetaFields(k.metadata) });
      }
    }
    if (list.list_complete || !list.cursor) break;
    cursor = list.cursor;
  }
  return out;
}

async function getAdminIndexCached(env) {
  const now = Date.now();
  if (__adminListCache.items && now - __adminListCache.at < ADMIN_LIST_CACHE_TTL_MS) {
    return __adminListCache.items.slice();
  }
  const items = await buildAdminIndex(env);
  __adminListCache.items = items;
  __adminListCache.at = now;
  return items.slice();
}

// ==================== 静态资源 ====================
const FAVICON_SVG = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#38bdf8"/><stop offset=".55" stop-color="#2563eb"/><stop offset="1" stop-color="#4f46e5"/></linearGradient></defs><rect width="64" height="64" rx="14" fill="url(#g)"/><path d="M26 38a8 8 0 0 0 11.3 0l6-6a8 8 0 1 0-11.3-11.3l-3 3" fill="none" stroke="#fff" stroke-width="5" stroke-linecap="round"/><path d="M38 26a8 8 0 0 0-11.3 0l-6 6a8 8 0 1 0 11.3 11.3l3-3" fill="none" stroke="#fff" stroke-width="5" stroke-linecap="round"/></svg>`;

// QR Code Generator for JavaScript, Copyright (c) 2009 Kazuhiko Arase, MIT License
// http://www.d-project.com/ —— 内嵌压缩版，浏览器端本地生成二维码，不外发链接
const QR_LIB_JS = "var qrcode=function(){var t=function(t,r){var e=t,n=g[r],o=null,i=0,a=null,u=[],f={},c=function(t,r){o=function(t){for(var r=new Array(t),e=0;e<t;e+=1){r[e]=new Array(t);for(var n=0;n<t;n+=1)r[e][n]=null}return r}(i=4*e+17),l(0,0),l(i-7,0),l(0,i-7),s(),h(),d(t,r),e>=7&&v(t),null==a&&(a=p(e,n,u)),w(a,r)},l=function(t,r){for(var e=-1;e<=7;e+=1)if(!(t+e<=-1||i<=t+e))for(var n=-1;n<=7;n+=1)r+n<=-1||i<=r+n||(o[t+e][r+n]=0<=e&&e<=6&&(0==n||6==n)||0<=n&&n<=6&&(0==e||6==e)||2<=e&&e<=4&&2<=n&&n<=4)},h=function(){for(var t=8;t<i-8;t+=1)null==o[t][6]&&(o[t][6]=t%2==0);for(var r=8;r<i-8;r+=1)null==o[6][r]&&(o[6][r]=r%2==0)},s=function(){for(var t=B.getPatternPosition(e),r=0;r<t.length;r+=1)for(var n=0;n<t.length;n+=1){var i=t[r],a=t[n];if(null==o[i][a])for(var u=-2;u<=2;u+=1)for(var f=-2;f<=2;f+=1)o[i+u][a+f]=-2==u||2==u||-2==f||2==f||0==u&&0==f}},v=function(t){for(var r=B.getBCHTypeNumber(e),n=0;n<18;n+=1){var a=!t&&1==(r>>n&1);o[Math.floor(n/3)][n%3+i-8-3]=a}for(n=0;n<18;n+=1){a=!t&&1==(r>>n&1);o[n%3+i-8-3][Math.floor(n/3)]=a}},d=function(t,r){for(var e=n<<3|r,a=B.getBCHTypeInfo(e),u=0;u<15;u+=1){var f=!t&&1==(a>>u&1);u<6?o[u][8]=f:u<8?o[u+1][8]=f:o[i-15+u][8]=f}for(u=0;u<15;u+=1){f=!t&&1==(a>>u&1);u<8?o[8][i-u-1]=f:u<9?o[8][15-u-1+1]=f:o[8][15-u-1]=f}o[i-8][8]=!t},w=function(t,r){for(var e=-1,n=i-1,a=7,u=0,f=B.getMaskFunction(r),c=i-1;c>0;c-=2)for(6==c&&(c-=1);;){for(var g=0;g<2;g+=1)if(null==o[n][c-g]){var l=!1;u<t.length&&(l=1==(t[u]>>>a&1)),f(n,c-g)&&(l=!l),o[n][c-g]=l,-1==(a-=1)&&(u+=1,a=7)}if((n+=e)<0||i<=n){n-=e,e=-e;break}}},p=function(t,r,e){for(var n=A.getRSBlocks(t,r),o=b(),i=0;i<e.length;i+=1){var a=e[i];o.put(a.getMode(),4),o.put(a.getLength(),B.getLengthInBits(a.getMode(),t)),a.write(o)}var u=0;for(i=0;i<n.length;i+=1)u+=n[i].dataCount;if(o.getLengthInBits()>8*u)throw\"code length overflow. (\"+o.getLengthInBits()+\">\"+8*u+\")\";for(o.getLengthInBits()+4<=8*u&&o.put(0,4);o.getLengthInBits()%8!=0;)o.putBit(!1);for(;!(o.getLengthInBits()>=8*u||(o.put(236,8),o.getLengthInBits()>=8*u));)o.put(17,8);return function(t,r){for(var e=0,n=0,o=0,i=new Array(r.length),a=new Array(r.length),u=0;u<r.length;u+=1){var f=r[u].dataCount,c=r[u].totalCount-f;n=Math.max(n,f),o=Math.max(o,c),i[u]=new Array(f);for(var g=0;g<i[u].length;g+=1)i[u][g]=255&t.getBuffer()[g+e];e+=f;var l=B.getErrorCorrectPolynomial(c),h=k(i[u],l.getLength()-1).mod(l);for(a[u]=new Array(l.getLength()-1),g=0;g<a[u].length;g+=1){var s=g+h.getLength()-a[u].length;a[u][g]=s>=0?h.getAt(s):0}}var v=0;for(g=0;g<r.length;g+=1)v+=r[g].totalCount;var d=new Array(v),w=0;for(g=0;g<n;g+=1)for(u=0;u<r.length;u+=1)g<i[u].length&&(d[w]=i[u][g],w+=1);for(g=0;g<o;g+=1)for(u=0;u<r.length;u+=1)g<a[u].length&&(d[w]=a[u][g],w+=1);return d}(o,n)};f.addData=function(t,r){var e=null;switch(r=r||\"Byte\"){case\"Numeric\":e=M(t);break;case\"Alphanumeric\":e=x(t);break;case\"Byte\":e=m(t);break;case\"Kanji\":e=L(t);break;default:throw\"mode:\"+r}u.push(e),a=null},f.isDark=function(t,r){if(t<0||i<=t||r<0||i<=r)throw t+\",\"+r;return o[t][r]},f.getModuleCount=function(){return i},f.make=function(){if(e<1){for(var t=1;t<40;t++){for(var r=A.getRSBlocks(t,n),o=b(),i=0;i<u.length;i++){var a=u[i];o.put(a.getMode(),4),o.put(a.getLength(),B.getLengthInBits(a.getMode(),t)),a.write(o)}var g=0;for(i=0;i<r.length;i++)g+=r[i].dataCount;if(o.getLengthInBits()<=8*g)break}e=t}c(!1,function(){for(var t=0,r=0,e=0;e<8;e+=1){c(!0,e);var n=B.getLostPoint(f);(0==e||t>n)&&(t=n,r=e)}return r}())},f.createTableTag=function(t,r){t=t||2;var e=\"\";e+='<table style=\"',e+=\" border-width: 0px; border-style: none;\",e+=\" border-collapse: collapse;\",e+=\" padding: 0px; margin: \"+(r=void 0===r?4*t:r)+\"px;\",e+='\">',e+=\"<tbody>\";for(var n=0;n<f.getModuleCount();n+=1){e+=\"<tr>\";for(var o=0;o<f.getModuleCount();o+=1)e+='<td style=\"',e+=\" border-width: 0px; border-style: none;\",e+=\" border-collapse: collapse;\",e+=\" padding: 0px; margin: 0px;\",e+=\" width: \"+t+\"px;\",e+=\" height: \"+t+\"px;\",e+=\" background-color: \",e+=f.isDark(n,o)?\"#000000\":\"#ffffff\",e+=\";\",e+='\"/>';e+=\"</tr>\"}return e+=\"</tbody>\",e+=\"</table>\"},f.createSvgTag=function(t,r,e,n){var o={};\"object\"==typeof arguments[0]&&(t=(o=arguments[0]).cellSize,r=o.margin,e=o.alt,n=o.title),t=t||2,r=void 0===r?4*t:r,(e=\"string\"==typeof e?{text:e}:e||{}).text=e.text||null,e.id=e.text?e.id||\"qrcode-description\":null,(n=\"string\"==typeof n?{text:n}:n||{}).text=n.text||null,n.id=n.text?n.id||\"qrcode-title\":null;var i,a,u,c,g=f.getModuleCount()*t+2*r,l=\"\";for(c=\"l\"+t+\",0 0,\"+t+\" -\"+t+\",0 0,-\"+t+\"z \",l+='<svg version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\"',l+=o.scalable?\"\":' width=\"'+g+'px\" height=\"'+g+'px\"',l+=' viewBox=\"0 0 '+g+\" \"+g+'\" ',l+=' preserveAspectRatio=\"xMinYMin meet\"',l+=n.text||e.text?' role=\"img\" aria-labelledby=\"'+y([n.id,e.id].join(\" \").trim())+'\"':\"\",l+=\">\",l+=n.text?'<title id=\"'+y(n.id)+'\">'+y(n.text)+\"</title>\":\"\",l+=e.text?'<description id=\"'+y(e.id)+'\">'+y(e.text)+\"</description>\":\"\",l+='<rect width=\"100%\" height=\"100%\" fill=\"white\" cx=\"0\" cy=\"0\"/>',l+='<path d=\"',a=0;a<f.getModuleCount();a+=1)for(u=a*t+r,i=0;i<f.getModuleCount();i+=1)f.isDark(a,i)&&(l+=\"M\"+(i*t+r)+\",\"+u+c);return l+='\" stroke=\"transparent\" fill=\"black\"/>',l+=\"</svg>\"},f.createDataURL=function(t,r){t=t||2,r=void 0===r?4*t:r;var e=f.getModuleCount()*t+2*r,n=r,o=e-r;return I(e,e,function(r,e){if(n<=r&&r<o&&n<=e&&e<o){var i=Math.floor((r-n)/t),a=Math.floor((e-n)/t);return f.isDark(a,i)?0:1}return 1})},f.createImgTag=function(t,r,e){t=t||2,r=void 0===r?4*t:r;var n=f.getModuleCount()*t+2*r,o=\"\";return o+=\"<img\",o+=' src=\"',o+=f.createDataURL(t,r),o+='\"',o+=' width=\"',o+=n,o+='\"',o+=' height=\"',o+=n,o+='\"',e&&(o+=' alt=\"',o+=y(e),o+='\"'),o+=\"/>\"};var y=function(t){for(var r=\"\",e=0;e<t.length;e+=1){var n=t.charAt(e);switch(n){case\"<\":r+=\"&lt;\";break;case\">\":r+=\"&gt;\";break;case\"&\":r+=\"&amp;\";break;case'\"':r+=\"&quot;\";break;default:r+=n}}return r};return f.createASCII=function(t,r){if((t=t||1)<2)return function(t){t=void 0===t?2:t;var r,e,n,o,i,a=1*f.getModuleCount()+2*t,u=t,c=a-t,g={\"\u2588\u2588\":\"\u2588\",\"\u2588 \":\"\u2580\",\" \u2588\":\"\u2584\",\"  \":\" \"},l={\"\u2588\u2588\":\"\u2580\",\"\u2588 \":\"\u2580\",\" \u2588\":\" \",\"  \":\" \"},h=\"\";for(r=0;r<a;r+=2){for(n=Math.floor((r-u)/1),o=Math.floor((r+1-u)/1),e=0;e<a;e+=1)i=\"\u2588\",u<=e&&e<c&&u<=r&&r<c&&f.isDark(n,Math.floor((e-u)/1))&&(i=\" \"),u<=e&&e<c&&u<=r+1&&r+1<c&&f.isDark(o,Math.floor((e-u)/1))?i+=\" \":i+=\"\u2588\",h+=t<1&&r+1>=c?l[i]:g[i];h+=\"\\n\"}return a%2&&t>0?h.substring(0,h.length-a-1)+Array(a+1).join(\"\u2580\"):h.substring(0,h.length-1)}(r);t-=1,r=void 0===r?2*t:r;var e,n,o,i,a=f.getModuleCount()*t+2*r,u=r,c=a-r,g=Array(t+1).join(\"\u2588\u2588\"),l=Array(t+1).join(\"  \"),h=\"\",s=\"\";for(e=0;e<a;e+=1){for(o=Math.floor((e-u)/t),s=\"\",n=0;n<a;n+=1)i=1,u<=n&&n<c&&u<=e&&e<c&&f.isDark(o,Math.floor((n-u)/t))&&(i=0),s+=i?g:l;for(o=0;o<t;o+=1)h+=s+\"\\n\"}return h.substring(0,h.length-1)},f.renderTo2dContext=function(t,r){r=r||2;for(var e=f.getModuleCount(),n=0;n<e;n++)for(var o=0;o<e;o++)t.fillStyle=f.isDark(n,o)?\"black\":\"white\",t.fillRect(n*r,o*r,r,r)},f};t.stringToBytes=(t.stringToBytesFuncs={default:function(t){for(var r=[],e=0;e<t.length;e+=1){var n=t.charCodeAt(e);r.push(255&n)}return r}}).default,t.createStringToBytes=function(t,r){var e=function(){for(var e=S(t),n=function(){var t=e.read();if(-1==t)throw\"eof\";return t},o=0,i={};;){var a=e.read();if(-1==a)break;var u=n(),f=n()<<8|n();i[String.fromCharCode(a<<8|u)]=f,o+=1}if(o!=r)throw o+\" != \"+r;return i}(),n=\"?\".charCodeAt(0);return function(t){for(var r=[],o=0;o<t.length;o+=1){var i=t.charCodeAt(o);if(i<128)r.push(i);else{var a=e[t.charAt(o)];\"number\"==typeof a?(255&a)==a?r.push(a):(r.push(a>>>8),r.push(255&a)):r.push(n)}}return r}};var r,e,n,o,i,a=1,u=2,f=4,c=8,g={L:1,M:0,Q:3,H:2},l=0,h=1,s=2,v=3,d=4,w=5,p=6,y=7,B=(r=[[],[6,18],[6,22],[6,26],[6,30],[6,34],[6,22,38],[6,24,42],[6,26,46],[6,28,50],[6,30,54],[6,32,58],[6,34,62],[6,26,46,66],[6,26,48,70],[6,26,50,74],[6,30,54,78],[6,30,56,82],[6,30,58,86],[6,34,62,90],[6,28,50,72,94],[6,26,50,74,98],[6,30,54,78,102],[6,28,54,80,106],[6,32,58,84,110],[6,30,58,86,114],[6,34,62,90,118],[6,26,50,74,98,122],[6,30,54,78,102,126],[6,26,52,78,104,130],[6,30,56,82,108,134],[6,34,60,86,112,138],[6,30,58,86,114,142],[6,34,62,90,118,146],[6,30,54,78,102,126,150],[6,24,50,76,102,128,154],[6,28,54,80,106,132,158],[6,32,58,84,110,136,162],[6,26,54,82,110,138,166],[6,30,58,86,114,142,170]],e=1335,n=7973,i=function(t){for(var r=0;0!=t;)r+=1,t>>>=1;return r},(o={}).getBCHTypeInfo=function(t){for(var r=t<<10;i(r)-i(e)>=0;)r^=e<<i(r)-i(e);return 21522^(t<<10|r)},o.getBCHTypeNumber=function(t){for(var r=t<<12;i(r)-i(n)>=0;)r^=n<<i(r)-i(n);return t<<12|r},o.getPatternPosition=function(t){return r[t-1]},o.getMaskFunction=function(t){switch(t){case l:return function(t,r){return(t+r)%2==0};case h:return function(t,r){return t%2==0};case s:return function(t,r){return r%3==0};case v:return function(t,r){return(t+r)%3==0};case d:return function(t,r){return(Math.floor(t/2)+Math.floor(r/3))%2==0};case w:return function(t,r){return t*r%2+t*r%3==0};case p:return function(t,r){return(t*r%2+t*r%3)%2==0};case y:return function(t,r){return(t*r%3+(t+r)%2)%2==0};default:throw\"bad maskPattern:\"+t}},o.getErrorCorrectPolynomial=function(t){for(var r=k([1],0),e=0;e<t;e+=1)r=r.multiply(k([1,C.gexp(e)],0));return r},o.getLengthInBits=function(t,r){if(1<=r&&r<10)switch(t){case a:return 10;case u:return 9;case f:case c:return 8;default:throw\"mode:\"+t}else if(r<27)switch(t){case a:return 12;case u:return 11;case f:return 16;case c:return 10;default:throw\"mode:\"+t}else{if(!(r<41))throw\"type:\"+r;switch(t){case a:return 14;case u:return 13;case f:return 16;case c:return 12;default:throw\"mode:\"+t}}},o.getLostPoint=function(t){for(var r=t.getModuleCount(),e=0,n=0;n<r;n+=1)for(var o=0;o<r;o+=1){for(var i=0,a=t.isDark(n,o),u=-1;u<=1;u+=1)if(!(n+u<0||r<=n+u))for(var f=-1;f<=1;f+=1)o+f<0||r<=o+f||0==u&&0==f||a==t.isDark(n+u,o+f)&&(i+=1);i>5&&(e+=3+i-5)}for(n=0;n<r-1;n+=1)for(o=0;o<r-1;o+=1){var c=0;t.isDark(n,o)&&(c+=1),t.isDark(n+1,o)&&(c+=1),t.isDark(n,o+1)&&(c+=1),t.isDark(n+1,o+1)&&(c+=1),0!=c&&4!=c||(e+=3)}for(n=0;n<r;n+=1)for(o=0;o<r-6;o+=1)t.isDark(n,o)&&!t.isDark(n,o+1)&&t.isDark(n,o+2)&&t.isDark(n,o+3)&&t.isDark(n,o+4)&&!t.isDark(n,o+5)&&t.isDark(n,o+6)&&(e+=40);for(o=0;o<r;o+=1)for(n=0;n<r-6;n+=1)t.isDark(n,o)&&!t.isDark(n+1,o)&&t.isDark(n+2,o)&&t.isDark(n+3,o)&&t.isDark(n+4,o)&&!t.isDark(n+5,o)&&t.isDark(n+6,o)&&(e+=40);var g=0;for(o=0;o<r;o+=1)for(n=0;n<r;n+=1)t.isDark(n,o)&&(g+=1);return e+=Math.abs(100*g/r/r-50)/5*10},o),C=function(){for(var t=new Array(256),r=new Array(256),e=0;e<8;e+=1)t[e]=1<<e;for(e=8;e<256;e+=1)t[e]=t[e-4]^t[e-5]^t[e-6]^t[e-8];for(e=0;e<255;e+=1)r[t[e]]=e;var n={glog:function(t){if(t<1)throw\"glog(\"+t+\")\";return r[t]},gexp:function(r){for(;r<0;)r+=255;for(;r>=256;)r-=255;return t[r]}};return n}();function k(t,r){if(void 0===t.length)throw t.length+\"/\"+r;var e=function(){for(var e=0;e<t.length&&0==t[e];)e+=1;for(var n=new Array(t.length-e+r),o=0;o<t.length-e;o+=1)n[o]=t[o+e];return n}(),n={getAt:function(t){return e[t]},getLength:function(){return e.length},multiply:function(t){for(var r=new Array(n.getLength()+t.getLength()-1),e=0;e<n.getLength();e+=1)for(var o=0;o<t.getLength();o+=1)r[e+o]^=C.gexp(C.glog(n.getAt(e))+C.glog(t.getAt(o)));return k(r,0)},mod:function(t){if(n.getLength()-t.getLength()<0)return n;for(var r=C.glog(n.getAt(0))-C.glog(t.getAt(0)),e=new Array(n.getLength()),o=0;o<n.getLength();o+=1)e[o]=n.getAt(o);for(o=0;o<t.getLength();o+=1)e[o]^=C.gexp(C.glog(t.getAt(o))+r);return k(e,0).mod(t)}};return n}var A=function(){var t=[[1,26,19],[1,26,16],[1,26,13],[1,26,9],[1,44,34],[1,44,28],[1,44,22],[1,44,16],[1,70,55],[1,70,44],[2,35,17],[2,35,13],[1,100,80],[2,50,32],[2,50,24],[4,25,9],[1,134,108],[2,67,43],[2,33,15,2,34,16],[2,33,11,2,34,12],[2,86,68],[4,43,27],[4,43,19],[4,43,15],[2,98,78],[4,49,31],[2,32,14,4,33,15],[4,39,13,1,40,14],[2,121,97],[2,60,38,2,61,39],[4,40,18,2,41,19],[4,40,14,2,41,15],[2,146,116],[3,58,36,2,59,37],[4,36,16,4,37,17],[4,36,12,4,37,13],[2,86,68,2,87,69],[4,69,43,1,70,44],[6,43,19,2,44,20],[6,43,15,2,44,16],[4,101,81],[1,80,50,4,81,51],[4,50,22,4,51,23],[3,36,12,8,37,13],[2,116,92,2,117,93],[6,58,36,2,59,37],[4,46,20,6,47,21],[7,42,14,4,43,15],[4,133,107],[8,59,37,1,60,38],[8,44,20,4,45,21],[12,33,11,4,34,12],[3,145,115,1,146,116],[4,64,40,5,65,41],[11,36,16,5,37,17],[11,36,12,5,37,13],[5,109,87,1,110,88],[5,65,41,5,66,42],[5,54,24,7,55,25],[11,36,12,7,37,13],[5,122,98,1,123,99],[7,73,45,3,74,46],[15,43,19,2,44,20],[3,45,15,13,46,16],[1,135,107,5,136,108],[10,74,46,1,75,47],[1,50,22,15,51,23],[2,42,14,17,43,15],[5,150,120,1,151,121],[9,69,43,4,70,44],[17,50,22,1,51,23],[2,42,14,19,43,15],[3,141,113,4,142,114],[3,70,44,11,71,45],[17,47,21,4,48,22],[9,39,13,16,40,14],[3,135,107,5,136,108],[3,67,41,13,68,42],[15,54,24,5,55,25],[15,43,15,10,44,16],[4,144,116,4,145,117],[17,68,42],[17,50,22,6,51,23],[19,46,16,6,47,17],[2,139,111,7,140,112],[17,74,46],[7,54,24,16,55,25],[34,37,13],[4,151,121,5,152,122],[4,75,47,14,76,48],[11,54,24,14,55,25],[16,45,15,14,46,16],[6,147,117,4,148,118],[6,73,45,14,74,46],[11,54,24,16,55,25],[30,46,16,2,47,17],[8,132,106,4,133,107],[8,75,47,13,76,48],[7,54,24,22,55,25],[22,45,15,13,46,16],[10,142,114,2,143,115],[19,74,46,4,75,47],[28,50,22,6,51,23],[33,46,16,4,47,17],[8,152,122,4,153,123],[22,73,45,3,74,46],[8,53,23,26,54,24],[12,45,15,28,46,16],[3,147,117,10,148,118],[3,73,45,23,74,46],[4,54,24,31,55,25],[11,45,15,31,46,16],[7,146,116,7,147,117],[21,73,45,7,74,46],[1,53,23,37,54,24],[19,45,15,26,46,16],[5,145,115,10,146,116],[19,75,47,10,76,48],[15,54,24,25,55,25],[23,45,15,25,46,16],[13,145,115,3,146,116],[2,74,46,29,75,47],[42,54,24,1,55,25],[23,45,15,28,46,16],[17,145,115],[10,74,46,23,75,47],[10,54,24,35,55,25],[19,45,15,35,46,16],[17,145,115,1,146,116],[14,74,46,21,75,47],[29,54,24,19,55,25],[11,45,15,46,46,16],[13,145,115,6,146,116],[14,74,46,23,75,47],[44,54,24,7,55,25],[59,46,16,1,47,17],[12,151,121,7,152,122],[12,75,47,26,76,48],[39,54,24,14,55,25],[22,45,15,41,46,16],[6,151,121,14,152,122],[6,75,47,34,76,48],[46,54,24,10,55,25],[2,45,15,64,46,16],[17,152,122,4,153,123],[29,74,46,14,75,47],[49,54,24,10,55,25],[24,45,15,46,46,16],[4,152,122,18,153,123],[13,74,46,32,75,47],[48,54,24,14,55,25],[42,45,15,32,46,16],[20,147,117,4,148,118],[40,75,47,7,76,48],[43,54,24,22,55,25],[10,45,15,67,46,16],[19,148,118,6,149,119],[18,75,47,31,76,48],[34,54,24,34,55,25],[20,45,15,61,46,16]],r=function(t,r){var e={};return e.totalCount=t,e.dataCount=r,e},e={};return e.getRSBlocks=function(e,n){var o=function(r,e){switch(e){case g.L:return t[4*(r-1)+0];case g.M:return t[4*(r-1)+1];case g.Q:return t[4*(r-1)+2];case g.H:return t[4*(r-1)+3];default:return}}(e,n);if(void 0===o)throw\"bad rs block @ typeNumber:\"+e+\"/errorCorrectionLevel:\"+n;for(var i=o.length/3,a=[],u=0;u<i;u+=1)for(var f=o[3*u+0],c=o[3*u+1],l=o[3*u+2],h=0;h<f;h+=1)a.push(r(c,l));return a},e}(),b=function(){var t=[],r=0,e={getBuffer:function(){return t},getAt:function(r){var e=Math.floor(r/8);return 1==(t[e]>>>7-r%8&1)},put:function(t,r){for(var n=0;n<r;n+=1)e.putBit(1==(t>>>r-n-1&1))},getLengthInBits:function(){return r},putBit:function(e){var n=Math.floor(r/8);t.length<=n&&t.push(0),e&&(t[n]|=128>>>r%8),r+=1}};return e},M=function(t){var r=a,e=t,n={getMode:function(){return r},getLength:function(t){return e.length},write:function(t){for(var r=e,n=0;n+2<r.length;)t.put(o(r.substring(n,n+3)),10),n+=3;n<r.length&&(r.length-n==1?t.put(o(r.substring(n,n+1)),4):r.length-n==2&&t.put(o(r.substring(n,n+2)),7))}},o=function(t){for(var r=0,e=0;e<t.length;e+=1)r=10*r+i(t.charAt(e));return r},i=function(t){if(\"0\"<=t&&t<=\"9\")return t.charCodeAt(0)-\"0\".charCodeAt(0);throw\"illegal char :\"+t};return n},x=function(t){var r=u,e=t,n={getMode:function(){return r},getLength:function(t){return e.length},write:function(t){for(var r=e,n=0;n+1<r.length;)t.put(45*o(r.charAt(n))+o(r.charAt(n+1)),11),n+=2;n<r.length&&t.put(o(r.charAt(n)),6)}},o=function(t){if(\"0\"<=t&&t<=\"9\")return t.charCodeAt(0)-\"0\".charCodeAt(0);if(\"A\"<=t&&t<=\"Z\")return t.charCodeAt(0)-\"A\".charCodeAt(0)+10;switch(t){case\" \":return 36;case\"$\":return 37;case\"%\":return 38;case\"*\":return 39;case\"+\":return 40;case\"-\":return 41;case\".\":return 42;case\"/\":return 43;case\":\":return 44;default:throw\"illegal char :\"+t}};return n},m=function(r){var e=f,n=t.stringToBytes(r),o={getMode:function(){return e},getLength:function(t){return n.length},write:function(t){for(var r=0;r<n.length;r+=1)t.put(n[r],8)}};return o},L=function(r){var e=c,n=t.stringToBytesFuncs.SJIS;if(!n)throw\"sjis not supported.\";!function(){var t=n(\"\u53cb\");if(2!=t.length||38726!=(t[0]<<8|t[1]))throw\"sjis not supported.\"}();var o=n(r),i={getMode:function(){return e},getLength:function(t){return~~(o.length/2)},write:function(t){for(var r=o,e=0;e+1<r.length;){var n=(255&r[e])<<8|255&r[e+1];if(33088<=n&&n<=40956)n-=33088;else{if(!(57408<=n&&n<=60351))throw\"illegal char at \"+(e+1)+\"/\"+n;n-=49472}n=192*(n>>>8&255)+(255&n),t.put(n,13),e+=2}if(e<r.length)throw\"illegal char at \"+(e+1)}};return i},D=function(){var t=[],r={writeByte:function(r){t.push(255&r)},writeShort:function(t){r.writeByte(t),r.writeByte(t>>>8)},writeBytes:function(t,e,n){e=e||0,n=n||t.length;for(var o=0;o<n;o+=1)r.writeByte(t[o+e])},writeString:function(t){for(var e=0;e<t.length;e+=1)r.writeByte(t.charCodeAt(e))},toByteArray:function(){return t},toString:function(){var r=\"\";r+=\"[\";for(var e=0;e<t.length;e+=1)e>0&&(r+=\",\"),r+=t[e];return r+=\"]\"}};return r},S=function(t){var r=t,e=0,n=0,o=0,i={read:function(){for(;o<8;){if(e>=r.length){if(0==o)return-1;throw\"unexpected end of file./\"+o}var t=r.charAt(e);if(e+=1,\"=\"==t)return o=0,-1;t.match(/^\\s$/)||(n=n<<6|a(t.charCodeAt(0)),o+=6)}var i=n>>>o-8&255;return o-=8,i}},a=function(t){if(65<=t&&t<=90)return t-65;if(97<=t&&t<=122)return t-97+26;if(48<=t&&t<=57)return t-48+52;if(43==t)return 62;if(47==t)return 63;throw\"c:\"+t};return i},I=function(t,r,e){for(var n=function(t,r){var e=t,n=r,o=new Array(t*r),i={setPixel:function(t,r,n){o[r*e+t]=n},write:function(t){t.writeString(\"GIF87a\"),t.writeShort(e),t.writeShort(n),t.writeByte(128),t.writeByte(0),t.writeByte(0),t.writeByte(0),t.writeByte(0),t.writeByte(0),t.writeByte(255),t.writeByte(255),t.writeByte(255),t.writeString(\",\"),t.writeShort(0),t.writeShort(0),t.writeShort(e),t.writeShort(n),t.writeByte(0);var r=a(2);t.writeByte(2);for(var o=0;r.length-o>255;)t.writeByte(255),t.writeBytes(r,o,255),o+=255;t.writeByte(r.length-o),t.writeBytes(r,o,r.length-o),t.writeByte(0),t.writeString(\";\")}},a=function(t){for(var r=1<<t,e=1+(1<<t),n=t+1,i=u(),a=0;a<r;a+=1)i.add(String.fromCharCode(a));i.add(String.fromCharCode(r)),i.add(String.fromCharCode(e));var f,c,g,l=D(),h=(f=l,c=0,g=0,{write:function(t,r){if(t>>>r!=0)throw\"length over\";for(;c+r>=8;)f.writeByte(255&(t<<c|g)),r-=8-c,t>>>=8-c,g=0,c=0;g|=t<<c,c+=r},flush:function(){c>0&&f.writeByte(g)}});h.write(r,n);var s=0,v=String.fromCharCode(o[s]);for(s+=1;s<o.length;){var d=String.fromCharCode(o[s]);s+=1,i.contains(v+d)?v+=d:(h.write(i.indexOf(v),n),i.size()<4095&&(i.size()==1<<n&&(n+=1),i.add(v+d)),v=d)}return h.write(i.indexOf(v),n),h.write(e,n),h.flush(),l.toByteArray()},u=function(){var t={},r=0,e={add:function(n){if(e.contains(n))throw\"dup key:\"+n;t[n]=r,r+=1},size:function(){return r},indexOf:function(r){return t[r]},contains:function(r){return void 0!==t[r]}};return e};return i}(t,r),o=0;o<r;o+=1)for(var i=0;i<t;i+=1)n.setPixel(i,o,e(i,o));var a=D();n.write(a);for(var u=function(){var t=0,r=0,e=0,n=\"\",o={},i=function(t){n+=String.fromCharCode(a(63&t))},a=function(t){if(t<0);else{if(t<26)return 65+t;if(t<52)return t-26+97;if(t<62)return t-52+48;if(62==t)return 43;if(63==t)return 47}throw\"n:\"+t};return o.writeByte=function(n){for(t=t<<8|255&n,r+=8,e+=1;r>=6;)i(t>>>r-6),r-=6},o.flush=function(){if(r>0&&(i(t<<6-r),t=0,r=0),e%3!=0)for(var o=3-e%3,a=0;a<o;a+=1)n+=\"=\"},o.toString=function(){return n},o}(),f=a.toByteArray(),c=0;c<f.length;c+=1)u.writeByte(f[c]);return u.flush(),\"data:image/gif;base64,\"+u};return t}();qrcode.stringToBytesFuncs[\"UTF-8\"]=function(t){return function(t){for(var r=[],e=0;e<t.length;e++){var n=t.charCodeAt(e);n<128?r.push(n):n<2048?r.push(192|n>>6,128|63&n):n<55296||n>=57344?r.push(224|n>>12,128|n>>6&63,128|63&n):(e++,n=65536+((1023&n)<<10|1023&t.charCodeAt(e)),r.push(240|n>>18,128|n>>12&63,128|n>>6&63,128|63&n))}return r}(t)},function(t){\"function\"==typeof define&&define.amd?define([],t):\"object\"==typeof exports&&(module.exports=t())}(function(){return qrcode});";

function escapeHtmlText(s) {
  return String(s ?? "").replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;").replaceAll("'", "&#39;");
}

function htmlMessagePage(title, bodyHtml, status = 404) {
  const html = `<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<title>${escapeHtmlText(title)}</title>
<meta name="viewport" content="width=device-width,initial-scale=1.0,maximum-scale=1.0,user-scalable=no,viewport-fit=cover">
<link rel="icon" href="/favicon.svg" type="image/svg+xml">
<style>
  body { margin:0; min-height:100vh; display:flex; align-items:center; justify-content:center; font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif; background:radial-gradient(circle at top left,#e0f2fe 0,#f3f4f6 40%,#e5e7eb 100%); color:#0f172a; }
  @media (prefers-color-scheme: dark) { body { background:radial-gradient(circle at top left,#0f172a 0,#020617 45%,#020617 100%); color:#e5e7eb; } .card { background:rgba(15,23,42,.88) !important; border-color:rgba(51,65,85,.9) !important; } input { background:rgba(15,23,42,.96) !important; color:#e5e7eb !important; border-color:rgba(75,85,99,.9) !important; } }
  .card { width:90%; max-width:420px; background:rgba(255,255,255,.85); border:1px solid rgba(148,163,184,.45); border-radius:24px; box-shadow:0 18px 45px rgba(15,23,42,.12); padding:28px 24px; text-align:center; }
  h1 { margin:0 0 10px; font-size:20px; }
  p { margin:0 0 18px; font-size:14px; color:#6b7280; line-height:1.6; }
  a.btn, button.btn { display:inline-block; padding:11px 22px; border:none; border-radius:12px; background-image:linear-gradient(90deg,#2563eb,#4f46e5); color:#fff; font-size:14px; font-weight:600; text-decoration:none; cursor:pointer; }
  input { width:100%; box-sizing:border-box; padding:12px 14px; margin-bottom:14px; border-radius:12px; border:1px solid rgba(148,163,184,.7); background:rgba(255,255,255,.98); font-size:16px; outline:none; }
  .error { color:#ef4444; font-size:13px; margin:-6px 0 12px; }
</style>
</head>
<body>
<div class="card">
<h1>${escapeHtmlText(title)}</h1>
${bodyHtml}
</div>
</body>
</html>`;
  return new Response(html, {
    status,
    headers: { ...SECURITY_HEADERS, "content-type": "text/html;charset=UTF-8", "cache-control": "no-store" },
  });
}

const __etagCache = new Map();
async function serveHtml(request, html, cacheControl) {
  let etag = __etagCache.get(html);
  if (!etag) {
    etag = '"' + (await sha256Hex(html)).slice(0, 32) + '"';
    if (__etagCache.size > 8) __etagCache.clear();
    __etagCache.set(html, etag);
  }
  const headers = {
    ...SECURITY_HEADERS,
    "content-type": "text/html;charset=UTF-8",
    "cache-control": cacheControl,
    "etag": etag,
  };
  const inm = request.headers.get("If-None-Match");
  if (inm && inm.split(",").map((s) => s.trim()).includes(etag)) {
    return new Response(null, { status: 304, headers });
  }
  return new Response(request.method === "HEAD" ? null : html, { headers });
}

// ==================== 后台管理页面 ====================
const htmlAdmin = `<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="UTF-8">
    <title>短链接管理后台</title>
    <meta name="viewport" content="width=device-width,initial-scale=1.0,maximum-scale=1.0,user-scalable=no,viewport-fit=cover">
    <link rel="icon" href="/favicon.svg" type="image/svg+xml">
    <style>
      :root {
        --bg-color: #f3f4f6;
        --bg-gradient: radial-gradient(circle at top left, #e0f2fe 0, #f3f4f6 35%, #e5e7eb 100%);
        --card-bg: rgba(255, 255, 255, 0.82);
        --card-border: rgba(148, 163, 184, 0.45);
        --card-shadow: 0 18px 45px rgba(15, 23, 42, 0.12);
        --radius-xl: 26px;
        --radius-lg: 18px;
        --radius-md: 12px;

        --text-main: #0f172a;
        --text-sub: #6b7280;
        --text-muted: #9ca3af;

        --primary: #2563eb;
        --primary-soft: rgba(37, 99, 235, 0.12);
        --primary-border: rgba(37, 99, 235, 0.4);
        --danger: #ef4444;

        --input-bg: rgba(255, 255, 255, 0.98);
        --input-border: rgba(148, 163, 184, 0.7);
        --input-focus-ring: rgba(59, 130, 246, 0.55);

        --button-primary-from: #2563eb;
        --button-primary-to: #4f46e5;
        --button-primary-shadow: 0 14px 30px rgba(37, 99, 235, 0.35);
      }

      @media (prefers-color-scheme: dark) {
        :root {
          --bg-color: #020617;
          --bg-gradient: radial-gradient(circle at top left, #0f172a 0, #020617 40%, #020617 100%);
          --card-bg: rgba(15, 23, 42, 0.88);
          --card-border: rgba(51, 65, 85, 0.9);
          --card-shadow: 0 22px 60px rgba(15, 23, 42, 0.9);
          --text-main: #e5e7eb;
          --text-sub: #9ca3af;
          --text-muted: #6b7280;
          --input-bg: rgba(15, 23, 42, 0.96);
          --input-border: rgba(75, 85, 99, 0.9);
        }
      }

      * { box-sizing: border-box; }

      body {
        margin: 0;
        padding: 0;
        min-height: 100vh;
        background: var(--bg-gradient), var(--bg-color);
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
        color: var(--text-main);
        -webkit-font-smoothing: antialiased;
      }

      /* 登录覆盖层 */
      .login-overlay {
        position: fixed;
        top: 0;
        left: 0;
        width: 100%;
        height: 100%;
        background: transparent;
        display: flex;
        flex-direction: column;
        align-items: center;
        justify-content: center;
        z-index: 1000;
      }
      .login-overlay .brand {
        display: flex;
        align-items: center;
        gap: 10px;
        padding-left: 4px;
        margin-bottom: 18px;
        user-select: none;
        max-width: 520px;
        width: 90%;
        margin-left: auto;
        margin-right: auto;
      }
      .login-overlay .brand-dot {
        width: 10px;
        height: 10px;
        border-radius: 999px;
        background: radial-gradient(circle at 30% 20%, #38bdf8 0, #2563eb 35%, #4f46e5 100%);
        box-shadow: 0 0 18px rgba(56, 189, 248, 0.8);
      }
      .login-overlay .brand-title {
        font-size: 13px;
        letter-spacing: 0.14em;
        text-transform: uppercase;
        color: var(--text-muted);
      }
      .login-card {
        max-width: 520px;
        width: 90%;
        margin: 0 auto;
        text-align: center;
      }
      .login-card .field {
        margin-bottom: 20px;
        text-align: left;
      }
      .login-card label {
        display: block;
        margin-bottom: 6px;
        font-size: 13px;
        font-weight: 500;
        color: var(--text-sub);
      }
      .login-card input.login-password-input,
      .login-card input.login-password-input:hover,
      .login-card input.login-password-input:focus,
      .login-card input.login-password-input:active {
        width: 100% !important;
        min-width: 100% !important;
        max-width: 100% !important;
        box-sizing: border-box !important;
        padding: 12px 14px !important;
        border-radius: var(--radius-md);
        border: 1px solid var(--input-border);
        background: var(--input-bg);
        color: var(--text-main);
        font-size: 14px;
        outline: none;
        transition: none !important;
        box-shadow: none !important;
      }
      .login-card input.login-password-input:focus {
        border-color: var(--primary);
        box-shadow: 0 0 0 1px var(--primary-border), 0 0 0 4px var(--input-focus-ring) !important;
      }
      .error-msg {
        color: #ef4444;
        font-size: 13px;
        margin-top: 12px;
      }

      /* 管理界面样式 */
      .page {
        max-width: 1100px;
        margin: 0 auto;
        padding: 26px 18px 36px;
      }

      .brand {
        display: flex;
        align-items: center;
        gap: 10px;
        padding-left: 4px;
        margin-bottom: 18px;
        user-select: none;
      }

      .brand-dot {
        width: 10px;
        height: 10px;
        border-radius: 999px;
        background: radial-gradient(circle at 30% 20%, #38bdf8 0, #2563eb 35%, #4f46e5 100%);
        box-shadow: 0 0 18px rgba(56, 189, 248, 0.8);
      }

      .brand-title {
        font-size: 13px;
        letter-spacing: 0.14em;
        text-transform: uppercase;
        color: var(--text-muted);
      }

      .card {
        background: var(--card-bg);
        border-radius: var(--radius-xl);
        border: 1px solid var(--card-border);
        box-shadow: var(--card-shadow);
        padding: 26px 22px 22px;
        backdrop-filter: blur(20px) saturate(140%);
        -webkit-backdrop-filter: blur(20px) saturate(140%);
      }

      .card-header {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        margin-bottom: 12px;
      }

      h2 {
        margin: 0;
        font-size: 22px;
        letter-spacing: 0.02em;
      }

      .subtitle {
        margin: 4px 0 0;
        color: var(--text-sub);
        font-size: 13px;
      }

      .section-title {
        margin: 0 0 12px;
        font-size: 16px;
        font-weight: 600;
      }

      .badge {
        font-size: 11px;
        padding: 4px 10px;
        border-radius: 999px;
        background: var(--primary-soft);
        color: #1d4ed8;
        border: 1px solid rgba(129, 140, 248, 0.35);
        letter-spacing: 0.08em;
        text-transform: uppercase;
        white-space: nowrap;
      }

      .btn {
        padding: 10px 14px;
        border-radius: 12px;
        border: none;
        cursor: pointer;
        font-size: 14px;
        font-weight: 600;
        transition: transform 0.16s ease, box-shadow 0.18s ease, filter 0.16s ease;
      }

      .btn-primary {
        background-image: linear-gradient(90deg, var(--button-primary-from), var(--button-primary-to));
        color: #fff;
        box-shadow: var(--button-primary-shadow);
      }

      .btn-primary:hover { transform: translateY(-1px); filter: brightness(1.03); }
      .btn-primary:active { transform: translateY(0); box-shadow: 0 8px 18px rgba(30,64,175,0.5); }

      .btn-ghost {
        background: rgba(255,255,255,0.6);
        color: var(--text-main);
        border: 1px solid var(--card-border);
      }

      .btn-red {
        background: rgba(248, 113, 113, 0.14);
        color: var(--danger);
        border: 1px solid rgba(248, 113, 113, 0.35);
      }

      .btn-sm {
        padding: 4px 10px;
        font-size: 12px;
      }

      .action-group {
        display: flex;
        gap: 8px;
        flex-wrap: wrap;
      }

      .toolbar {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        flex-wrap: wrap;
        margin-top: 10px;
        padding: 12px;
        border-radius: var(--radius-lg);
        border: 1px solid rgba(148,163,184,0.22);
        background: rgba(255,255,255,0.35);
      }

      .tool-group {
        display: flex;
        align-items: center;
        gap: 10px;
        flex-wrap: wrap;
      }

      .tool-label {
        font-size: 13px;
        color: var(--text-sub);
        user-select: none;
      }

      select, input[type="number"], input[type="text"] {
        padding: 9px 10px;
        border-radius: 12px;
        border: 1px solid var(--card-border);
        background: rgba(255,255,255,0.78);
        color: var(--text-main);
        outline: none;
      }

      input[type="number"] { width: 110px; }
      input[type="text"] { width: 260px; }

      .pager-info {
        font-size: 13px;
        color: var(--text-sub);
        white-space: nowrap;
      }

      table {
        width: 100%;
        border-collapse: collapse;
        margin-top: 10px;
      }

      thead th {
        text-align: left;
        padding: 12px;
        font-size: 13px;
        color: var(--text-sub);
        border-bottom: 1px solid var(--card-border);
      }

      tbody td {
        padding: 14px 12px;
        border-bottom: 1px solid rgba(148,163,184,0.25);
        word-break: break-all;
      }

      .empty {
        text-align: center;
        color: var(--text-sub);
        padding: 18px 0;
      }

      /* 模态框样式 */
      .modal-mask {
        position: fixed;
        top: 0;
        left: 0;
        width: 100%;
        height: 100%;
        background: rgba(0,0,0,0.6);
        backdrop-filter: blur(6px);
        display: flex;
        align-items: center;
        justify-content: center;
        z-index: 2000;
        visibility: hidden;
        opacity: 0;
        transition: visibility 0.2s, opacity 0.2s;
      }
      .modal-mask.active {
        visibility: visible;
        opacity: 1;
      }
      .modal-container {
        background: var(--card-bg);
        border: 1px solid var(--card-border);
        border-radius: var(--radius-xl);
        box-shadow: var(--card-shadow);
        max-width: 520px;
        width: 90%;
        padding: 20px;
        backdrop-filter: blur(24px);
      }
      .modal-header {
        display: flex;
        justify-content: space-between;
        align-items: center;
        margin-bottom: 18px;
      }
      .modal-header h3 {
        margin: 0;
        font-size: 20px;
      }
      .modal-close {
        background: none;
        border: none;
        font-size: 26px;
        cursor: pointer;
        color: var(--text-sub);
      }
      .modal-field {
        margin-bottom: 16px;
      }
      .modal-field label {
        display: block;
        margin-bottom: 6px;
        font-size: 13px;
        font-weight: 500;
        color: var(--text-sub);
      }
      .modal-field input {
        width: 100%;
        padding: 10px 12px;
        border-radius: var(--radius-md);
        border: 1px solid var(--input-border);
        background: var(--input-bg);
        color: var(--text-main);
      }
      .modal-buttons {
        display: flex;
        justify-content: flex-end;
        gap: 12px;
        margin-top: 20px;
      }

      @media (max-width: 720px) {
        thead { display: none; }
        tbody tr { display: block; margin-bottom: 14px; border: 1px solid var(--card-border); border-radius: 14px; background: rgba(255,255,255,0.78); }
        tbody td { display: flex; justify-content: space-between; align-items: center; gap: 10px; border-bottom: 1px solid rgba(148,163,184,0.18); }
        tbody td:last-child { border-bottom: none; }
        tbody td::before { content: attr(data-label); font-size: 12px; color: var(--text-sub); }
      }
    
      /* 新增：点击/过期/二维码/编辑扩展 */
      .sub-text { display:block; margin-top:3px; font-size:12px; color:var(--text-muted); white-space:nowrap; }
      @media (max-width:720px) { .sub-text { display:inline; margin:0; } }
      .time-main { font-size:12px; white-space:nowrap; }
      .time-expire { color:#dc2626; }
      .badge-expired { background:rgba(239,68,68,.14); color:#dc2626; border-color:rgba(239,68,68,.4); }
      .badge-dead { background:rgba(239,68,68,.14); color:#dc2626; border-color:rgba(239,68,68,.4); }
      .badge-auto { background:rgba(100,116,139,.14); color:var(--text-sub); border-color:rgba(100,116,139,.4); }
      td.check-cell, th.check-cell { text-align:center; }
      .row-check, #checkAll { width:18px; height:18px; cursor:pointer; }
      .badge-lock { background:rgba(245,158,11,.16); color:#b45309; border-color:rgba(245,158,11,.45); overflow-wrap:anywhere; }
      td.clicks { text-align:center; white-space:nowrap; }
      html, body { overflow-x: hidden; }
      @media (max-width:720px) { input, select, textarea { font-size: 16px !important; } }
      /* 后缀列（PC/移动端统一）：徽标靠左，后缀链接靠右 */
      td[data-label="后缀"] { display:flex; align-items:center; gap:10px; flex-wrap:wrap; }
      td[data-label="后缀"] .badge { order:1; }
      td[data-label="后缀"] a { order:2; margin-left:auto; text-align:right; }
      .modal-field select { width:100%; padding:10px 12px; border-radius:var(--radius-md); border:1px solid var(--input-border); background:var(--input-bg); color:var(--text-main); }
      .modal-field .hint { margin-top:5px; font-size:12px; color:var(--text-muted); }
      .check-row { display:flex; align-items:center; gap:8px; font-size:13px; color:var(--text-sub); }
      .check-row input { width:auto; }
      .qr-box { display:flex; justify-content:center; padding:14px; background:#fff; border-radius:var(--radius-lg); }
      .qr-box svg { width:220px; height:220px; }
      .qr-link { margin-top:12px; text-align:center; font-size:13px; word-break:break-all; color:var(--text-sub); }
      @media (max-width:720px) {
        #pagerBar { flex-wrap:nowrap !important; gap:6px !important; }
        #pagerBar .btn { padding:8px 10px; white-space:nowrap; }
        #pagerBar #jumpInput { width:54px; }
        #pagerBar .pager-info { font-size:12px; }
      }
      input[type="text"] { max-width:100%; }
      @media (prefers-color-scheme: dark) {
        .btn-ghost { background:rgba(15,23,42,.6); }
        .toolbar { background:rgba(15,23,42,.35); }
        select, input[type="number"], input[type="text"] { background:rgba(15,23,42,.78); }
        @media (max-width:720px) { tbody tr { background:rgba(15,23,42,.78); } }
      }
    </style>
</head>
<body>
  <div id="loginOverlay" class="login-overlay" style="display:none;">
    <div class="brand">
      <div class="brand-dot"></div>
      <span class="brand-title">SHORT URL SERVICE</span>
    </div>
    <div class="card login-card">
      <div class="card-header">
        <h2>管理后台登录</h2>
        <a class="badge" href="/" style="text-decoration:none; cursor:pointer;">SECURE</a>
      </div>
      <form id="loginForm">
        <div class="field">
          <input type="password" id="adminPassword" class="login-password-input" placeholder="请输入管理密码" autocomplete="current-password" />
        </div>
        <button type="submit" class="btn btn-primary" id="loginBtn" style="width: 100%;">登录</button>
      </form>
      <div id="loginError" class="error-msg"></div>
    </div>
  </div>

  <div id="adminContent" style="display: none;">
    <div class="page">
      <header class="brand">
        <div class="brand-dot"></div>
        <span class="brand-title">SHORT URL SERVICE</span>
      </header>

      <section class="card">
        <div class="card-header">
          <div>
            <h2>短链接管理后台</h2>
            <p class="subtitle">查看后缀、原始链接、点击数与创建时间；可编辑后缀、链接、有效期和访问密码，删除会同时清理哈希索引与统计。</p>
          </div>
          <span class="badge">ADMIN PANEL</span>
        </div>
        <div style="margin-top: 16px; display: flex; gap: 10px; justify-content: flex-end; flex-wrap: wrap;">
          <button class="btn btn-ghost" onclick="exportLinks()">导出</button>
          <button class="btn btn-ghost" onclick="document.getElementById('importFile').click()">导入</button>
          <input type="file" id="importFile" accept="application/json,.json" style="display:none;" onchange="importLinks(this)" />
          <button class="btn btn-ghost" id="checkBtn" onclick="checkLinks()">检测死链</button>
          <button class="btn btn-red" id="batchDelBtn" onclick="batchDelete()" disabled>批量删除</button>
          <button class="btn btn-ghost" onclick="reload()">刷新数据</button>
          <button class="btn btn-ghost" onclick="logout()">退出登录</button>
        </div>
      </section>

      <section class="card">
        <h3 class="section-title">链接列表</h3>
        <div class="toolbar">
          <div class="tool-group">
            <span class="tool-label">排序</span>
            <select id="sortSelect" onchange="onSortChange()">
              <option value="name">按后缀（A → Z）</option>
              <option value="time">按创建时间（新 → 旧）</option>
            </select>
            <span class="pager-info" id="totalInfo"></span>
          </div>
          <div class="tool-group tool-search">
            <span class="tool-label">搜索</span>
            <input id="searchInput" type="text" placeholder="搜索后缀或长链接" onkeydown="onSearchKey(event)" />
            <button class="btn btn-ghost" onclick="applySearch()">搜索</button>
            <button class="btn btn-ghost" onclick="clearSearch()">清除</button>
          </div>
        </div>
        <div id="linkContent" style="margin-top: 4px;"></div>
        <div class="tool-group" id="pagerBar" style="margin-top:16px; display:flex; gap:10px; align-items:center; justify-content:center; flex-wrap:wrap;">
          <button class="btn btn-ghost" id="prevBtn" onclick="prevPage()">上一页</button>
          <button class="btn btn-ghost" id="nextBtn" onclick="nextPage()">下一页</button>
          <span class="pager-info" id="pageInfo"></span>
          <input id="jumpInput" type="number" min="1" placeholder="页码" />
          <button class="btn btn-primary" onclick="jumpPage()">跳转</button>
        </div>
      </section>
    </div>
  </div>

  <div id="editModal" class="modal-mask">
    <div class="modal-container">
      <div class="modal-header">
        <h3>编辑短链接</h3>
        <button class="modal-close" onclick="closeEditModal()">&times;</button>
      </div>
      <div class="modal-field">
        <label>短链接后缀</label>
        <input type="text" id="editKey" autocomplete="off" />
      </div>
      <div class="modal-field">
        <label>原始链接</label>
        <input type="url" id="editUrl" autocomplete="off" />
      </div>
      <div class="modal-field">
        <label>有效期</label>
        <select id="editExpiry">
          <option value="keep">保持不变</option>
          <option value="never">永久有效</option>
          <option value="1">从现在起 1 天</option>
          <option value="7">从现在起 7 天</option>
          <option value="30">从现在起 30 天</option>
          <option value="90">从现在起 90 天</option>
          <option value="365">从现在起 1 年</option>
          <option value="custom">自定义日期</option>
        </select>
        <input type="datetime-local" step="1" id="editExpiryCustom" style="display:none; margin-top:8px; width:100%; max-width:100%; min-width:0; height:36px; min-height:36px; padding-top:5px; padding-bottom:5px; box-sizing:border-box; -webkit-appearance:none; appearance:none;" />
        <div class="hint" id="editExpiryHint"></div>
      </div>
      <div class="modal-field">
        <label>最大访问次数（留空不限）</label>
        <input type="number" id="editMaxVisits" min="1" max="1000000" placeholder="不限" />
        <label class="check-row" style="margin-top:8px;"><input type="checkbox" id="editAutoDelete" /> 过期自动删除</label>
      </div>
      <div class="modal-field">
        <label>访问密码</label>
        <input type="text" id="editPassword" placeholder="留空保持不变" autocomplete="off" />
        <div class="hint" id="editPasswordHint"></div>
        <label class="check-row" style="margin-top:8px;"><input type="checkbox" id="editClearPassword" /> 清除访问密码</label>
      </div>
      <div class="modal-buttons">
        <button class="btn btn-ghost" onclick="closeEditModal()">取消</button>
        <button class="btn btn-primary" id="saveEditBtn">保存修改</button>
      </div>
    </div>
  </div>

  <div id="qrModal" class="modal-mask">
    <div class="modal-container">
      <div class="modal-header">
        <h3>二维码</h3>
        <button class="modal-close" onclick="closeQrModal()">&times;</button>
      </div>
      <div class="qr-box" id="qrBox"></div>
      <div class="qr-link" id="qrLink"></div>
      <div class="modal-buttons">
        <button class="btn btn-ghost" onclick="closeQrModal()">关闭</button>
        <button class="btn btn-primary" id="qrDownloadBtn">下载 SVG</button>
      </div>
    </div>
  </div>

  <script src="/assets/qrcode-1.4.4.js"></script>
  <script>
    var base = location.pathname || "";
    while (base.length > 1 && base.endsWith("/")) base = base.slice(0, -1);
    var apiBase = base + "/api";
    var editingItem = null;
    var itemsByName = {};
    var qrCurrent = { name: "", svg: "" };

    var state = { page: 1, size: 50, sort: "name", q: "", total: 0, totalPages: 1, loading: false, pendingPage: null, gone: {}, selected: {} };
    try {
      var savedGone = JSON.parse(localStorage.getItem("url_admin_gone") || "{}");
      var nowG = Date.now();
      Object.keys(savedGone).forEach(function (k) { if (nowG - savedGone[k] < 120000) state.gone[k] = savedGone[k]; });
    } catch (e) {}
    function markGone(name) {
      state.gone[name] = Date.now();
      try { localStorage.setItem("url_admin_gone", JSON.stringify(state.gone)); } catch (e) {}
    }

    function escapeHtml(input) {
      return String(input == null ? "" : input)
        .replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;")
        .replaceAll('"', "&quot;").replaceAll("'", "&#39;");
    }
    function pad2(n) { return String(n).padStart(2, "0"); }
    function formatTime(ms) {
      ms = Number(ms) || 0;
      if (!ms) return "—";
      var d = new Date(ms);
      return d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate())
        + " " + pad2(d.getHours()) + ":" + pad2(d.getMinutes()) + ":" + pad2(d.getSeconds());
    }
    function setPagerInfo() {
      var pageInfo = document.getElementById("pageInfo");
      var totalInfo = document.getElementById("totalInfo");
      if (pageInfo) pageInfo.textContent = "第 " + state.page + " / " + state.totalPages + " 页" + (state.loading ? " · 加载中…" : "");
      if (totalInfo) totalInfo.textContent = "共 " + state.total + " 条";
      var prev = document.getElementById("prevBtn");
      var next = document.getElementById("nextBtn");
      if (prev) prev.disabled = state.page <= 1;
      if (next) next.disabled = state.page >= state.totalPages;
    }
    function renderEmpty(msg) {
      document.getElementById("linkContent").innerHTML = '<div class="empty">' + escapeHtml(msg || "暂无数据") + "</div>";
      setPagerInfo();
    }
    function renderTable(items) {
      itemsByName = {};
      var now = Date.now();
      var html = "<table><thead><tr>"
        + '<th class="check-cell" style="width:4%"><input type="checkbox" id="checkAll" onchange="toggleCheckAll(this)" /></th>'
        + '<th style="width:14%">后缀</th><th>原始链接</th>'
        + '<th style="width:8%">点击</th><th style="width:19%">创建时间</th><th style="width:15%">操作</th>'
        + "</tr></thead><tbody>";
      items.forEach(function (item) {
        itemsByName[item.name] = item;
        var name = escapeHtml(item.name);
        var url = escapeHtml(item.value || "");
        var expired = item.expiresAt && item.expiresAt <= now;
        var deadStyle = item.deadStatus ? ' style="text-decoration:line-through; color:var(--text-muted);"' : "";
        var suffixCell = '<a href="/' + name + '" target="_blank" rel="noopener noreferrer"' + deadStyle + '>/' + name + "</a>";
        if (item.hasPassword) {
          suffixCell += ' <span class="badge badge-lock" title="访问密码">'
            + (item.password ? escapeHtml(item.password) : "旧链接") + "</span>";
        }
        if (expired) suffixCell += ' <span class="badge badge-expired">已过期</span>';
        if (item.deadStatus) suffixCell += ' <span class="badge badge-dead" title="死链检测：' + escapeHtml(formatTime(item.deadAt)) + '">死链 ' + (item.deadStatus >= 599 ? "无响应" : item.deadStatus) + "</span>";
        if (item.autoDelete) suffixCell += ' <span class="badge badge-auto">过期自动删除</span>';
        var urlCell = item.missing
          ? '<span style="color: var(--text-muted);">（读取不到，可能刚创建或已被删除）</span>'
          : (url ? '<a href="' + url + '" target="_blank" rel="noopener noreferrer"' + deadStyle + '>' + url + "</a>" : '<span style="color: var(--text-muted);">（空）</span>');
        var timeCell = '<span class="time-main">' + escapeHtml(formatTime(item.createdAt)) + "</span>";
        if (item.expiresAt) {
          timeCell += '<span class="sub-text time-expire">' + escapeHtml(formatTime(item.expiresAt)) + "</span>";
        }
        html += "<tr>"
          + '<td data-label="选择" class="check-cell"><input type="checkbox" class="row-check" value="' + name + '"'
          + (state.selected[item.name] ? " checked" : "") + ' onchange="onRowCheck(this)" /></td>'
          + '<td data-label="后缀">' + suffixCell + "</td>"
          + '<td data-label="原始链接">' + urlCell + "</td>"
          + '<td data-label="点击" class="clicks">' + (Number(item.clicks) || 0)
          + (item.maxVisits ? " / " + item.maxVisits : "") + "</td>"
          + '<td data-label="创建时间">' + timeCell + "</td>"
          + '<td data-label="操作"><div class="action-group">'
          + '<button class="btn btn-ghost btn-sm" data-act="edit" data-name="' + name + '">编辑</button>'
          + '<button class="btn btn-ghost btn-sm" data-act="qr" data-name="' + name + '">二维码</button>'
          + '<button class="btn btn-red btn-sm" data-act="del" data-name="' + name + '">删除</button>'
          + "</div></td></tr>";
      });
      html += "</tbody></table>";
      document.getElementById("linkContent").innerHTML = html;
      setPagerInfo();
      updateBatchBtn();
    }

    function updateBatchBtn() {
      var n = Object.keys(state.selected).length;
      var btn = document.getElementById("batchDelBtn");
      if (btn) { btn.disabled = !n; btn.textContent = n ? "批量删除 (" + n + ")" : "批量删除"; }
      var all = document.getElementById("checkAll");
      if (all) {
        var boxes = document.querySelectorAll(".row-check");
        all.checked = boxes.length > 0 && Array.from(boxes).every(function (b) { return b.checked; });
      }
    }
    function onRowCheck(box) {
      if (box.checked) state.selected[box.value] = 1;
      else delete state.selected[box.value];
      updateBatchBtn();
    }
    function toggleCheckAll(box) {
      document.querySelectorAll(".row-check").forEach(function (b) {
        b.checked = box.checked;
        if (box.checked) state.selected[b.value] = 1;
        else delete state.selected[b.value];
      });
      updateBatchBtn();
    }
    async function batchDelete() {
      var keys = Object.keys(state.selected);
      if (!keys.length) return;
      if (!confirm("确定删除选中的 " + keys.length + " 条短链接吗？")) return;
      var btn = document.getElementById("batchDelBtn");
      btn.disabled = true; btn.textContent = "删除中...";
      try {
        var res = await fetch(apiBase + "/batch-delete", {
          method: "POST", credentials: "same-origin", cache: "no-store",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ keys: keys })
        });
        noteSessionResponse(res);
        if (res.status === 401) { sessionExpired(); return; }
        var data = await res.json().catch(function () { return {}; });
        if (!res.ok) { alert("批量删除失败：" + (data.error || "未知错误")); return; }
        keys.forEach(function (k) { markGone(k); });
        state.selected = {};
        loadPage(state.page);
      } catch (e) {
        alert("请求失败");
      } finally { updateBatchBtn(); }
    }
    async function exportLinks() {
      try {
        var res = await fetch(apiBase + "/export", { credentials: "same-origin", cache: "no-store" });
        noteSessionResponse(res);
        if (res.status === 401) { sessionExpired(); return; }
        if (!res.ok) { alert("导出失败"); return; }
        var data = await res.json();
        var blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json" });
        var a = document.createElement("a");
        a.href = URL.createObjectURL(blob);
        var d = new Date();
        a.download = "url-links-" + d.getFullYear() + pad2(d.getMonth() + 1) + pad2(d.getDate()) + ".json";
        document.body.appendChild(a);
        a.click();
        a.remove();
        setTimeout(function () { URL.revokeObjectURL(a.href); }, 2000);
      } catch (e) { alert("导出失败"); }
    }
    async function importLinks(input) {
      var file = input.files && input.files[0];
      input.value = "";
      if (!file) return;
      var text;
      try { text = await file.text(); } catch (e) { alert("读取文件失败"); return; }
      var data;
      try { data = JSON.parse(text); } catch (e) { alert("文件不是有效的 JSON"); return; }
      if (!data || !Array.isArray(data.links)) { alert("导入文件格式不正确"); return; }
      if (!confirm("导入 " + data.links.length + " 条链接？已存在的后缀会跳过。")) return;
      try {
        var res = await fetch(apiBase + "/import", {
          method: "POST", credentials: "same-origin", cache: "no-store",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(data)
        });
        noteSessionResponse(res);
        if (res.status === 401) { sessionExpired(); return; }
        var out = await res.json().catch(function () { return {}; });
        if (!res.ok) { alert("导入失败：" + (out.error || "未知错误")); return; }
        alert("导入完成：成功 " + out.imported + " 条，跳过 " + out.skipped + " 条");
        loadPage(1);
      } catch (e) { alert("导入失败"); }
    }
    async function checkLinks() {
      var selected = Object.keys(state.selected);
      var keys = selected.length ? selected : Object.keys(itemsByName);
      if (!keys.length) { alert("当前页没有链接"); return; }
      var btn = document.getElementById("checkBtn");
      btn.disabled = true; btn.textContent = "检测中...";
      try {
        var res = await fetch(apiBase + "/check-links", {
          method: "POST", credentials: "same-origin", cache: "no-store",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ keys: keys })
        });
        noteSessionResponse(res);
        if (res.status === 401) { sessionExpired(); return; }
        var data = await res.json().catch(function () { return {}; });
        if (!res.ok) { alert("检测失败：" + (data.error || "未知错误")); return; }
        var dead = Object.keys(data.results).filter(function (k) {
          var st = data.results[k]; return st === 0 || st >= 400;
        });
        alert(dead.length
          ? "检测完成，" + dead.length + " 条死链：\\n" + dead.map(function (k) {
              var st = data.results[k];
              return "/" + k + "（" + (st === 0 ? "无响应" : st) + "）";
            }).join("\\n")
          : "检测完成，全部正常");
        loadPage(state.page);
      } catch (e) {
        alert("检测失败");
      } finally {
        btn.disabled = false; btn.textContent = "检测死链";
      }
    }

    function openEditModal(item) {
      editingItem = item;
      document.getElementById("editKey").value = item.name;
      document.getElementById("editUrl").value = item.value || "";
      document.getElementById("editExpiry").value = "keep";
      document.getElementById("editExpiryCustom").style.display = "none";
      document.getElementById("editExpiryCustom").value = "";
      document.getElementById("editMaxVisits").value = item.maxVisits ? item.maxVisits : "";
      document.getElementById("editAutoDelete").checked = !!item.autoDelete;
      document.getElementById("editPassword").value = "";
      document.getElementById("editClearPassword").checked = false;
      document.getElementById("editExpiryHint").textContent = item.expiresAt
        ? "当前到期：" + formatTime(item.expiresAt) : "当前：永久有效";
      document.getElementById("editPasswordHint").textContent = item.hasPassword
        ? (item.password
          ? "当前密码：" + item.password + "，输入新密码可更换"
          : "当前已设置访问密码（旧链接不显示，重设一次后可显示），输入新密码可更换")
        : "当前无访问密码，输入后即设置";
      document.getElementById("editModal").classList.add("active");
      document.getElementById("editKey").focus();
    }
    function closeEditModal() {
      document.getElementById("editModal").classList.remove("active");
      editingItem = null;
    }
    function openQrModal(name) {
      var full = location.origin + "/" + name;
      var box = document.getElementById("qrBox");
      try {
        var qr = qrcode(0, "M");
        qr.addData(full);
        qr.make();
        qrCurrent = { name: name, svg: qr.createSvgTag({ cellSize: 6, margin: 12, scalable: true }) };
        box.innerHTML = qrCurrent.svg;
      } catch (e) {
        qrCurrent = { name: name, svg: "" };
        box.textContent = "二维码生成失败";
      }
      document.getElementById("qrLink").textContent = full;
      document.getElementById("qrModal").classList.add("active");
    }
    function closeQrModal() {
      document.getElementById("qrModal").classList.remove("active");
    }
    function downloadQr() {
      if (!qrCurrent.svg) return;
      var blob = new Blob([qrCurrent.svg], { type: "image/svg+xml" });
      var a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = "qr-" + qrCurrent.name + ".svg";
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(function () { URL.revokeObjectURL(a.href); }, 2000);
    }

    function showLogin(message) {
      document.getElementById("adminContent").style.display = "none";
      document.getElementById("loginOverlay").style.display = "flex";
      if (message) document.getElementById("loginError").textContent = message;
      document.getElementById("adminPassword").focus();
    }
    function sessionExpired() {
      window.location.href = "/";
    }
    var sessionExpiresAt = 0;
    var sessionTimer = null;
    var lastRenewCheck = 0;
    function armSessionTimer(exp) {
      if (exp) sessionExpiresAt = exp;
      if (sessionTimer) clearTimeout(sessionTimer);
      if (!sessionExpiresAt) return;
      var delay = Math.max(0, sessionExpiresAt - Date.now());
      sessionTimer = setTimeout(sessionExpired, delay + 500);
    }
    function noteSessionResponse(res) {
      var exp = Number(res.headers.get("X-Session-Expires-At"));
      if (exp) armSessionTimer(exp);
    }
    function onUserActivity() {
      // 页面内有操作且临近过期时，主动续期一次（节流 60 秒）
      if (!sessionExpiresAt) return;
      if (document.getElementById("adminContent").style.display === "none") return;
      var now = Date.now();
      if (sessionExpiresAt - now > 10 * 60 * 1000) return;
      if (now - lastRenewCheck < 60000) return;
      lastRenewCheck = now;
      fetch(apiBase + "/session", { credentials: "same-origin", cache: "no-store" })
        .then(function (res) {
          if (res.status === 401) { sessionExpired(); return; }
          noteSessionResponse(res);
        })
        .catch(function () {});
    }
    function showAdminPanel() {
      document.getElementById("loginOverlay").style.display = "none";
      document.getElementById("adminContent").style.display = "block";
      loadPage(1);
    }

    async function saveEdit() {
      if (!editingItem) return;
      var newKey = document.getElementById("editKey").value.trim();
      var newUrl = document.getElementById("editUrl").value.trim();
      if (!/^[a-zA-Z0-9_-]{1,32}$/.test(newKey)) { alert("后缀只能包含字母、数字、_ 和 -，最长 32 位"); return; }
      var parsedUrl;
      try { parsedUrl = new URL(newUrl); } catch (e) { alert("请输入正确的链接"); return; }
      if (parsedUrl.protocol !== "http:" && parsedUrl.protocol !== "https:") { alert("仅支持 http/https 链接"); return; }
      var expirySel = document.getElementById("editExpiry").value;
      var newPassword = document.getElementById("editPassword").value;
      var clearPassword = document.getElementById("editClearPassword").checked;
      var body = { newKey: newKey, newUrl: newUrl };
      if (expirySel === "keep") body.expiryAction = "keep";
      else if (expirySel === "never") body.expiryAction = "never";
      else if (expirySel === "custom") {
        var cv = document.getElementById("editExpiryCustom").value;
        var ts = cv ? new Date(cv).getTime() : 0;
        if (!ts || ts <= Date.now()) { alert("请选择一个未来的到期时间"); return; }
        body.expiryAction = "custom"; body.expiresAt = ts;
      }
      else { body.expiryAction = "days"; body.expiresInDays = Number(expirySel); }
      var mvRaw = document.getElementById("editMaxVisits").value.trim();
      body.maxVisits = mvRaw ? Number(mvRaw) : 0;
      if (mvRaw && (!Number.isInteger(body.maxVisits) || body.maxVisits < 1)) { alert("最大访问次数需为正整数"); return; }
      body.autoDelete = document.getElementById("editAutoDelete").checked;
      if (clearPassword) body.passwordAction = "clear";
      else if (newPassword) { body.passwordAction = "set"; body.newPassword = newPassword; }
      else body.passwordAction = "keep";

      var saveBtn = document.getElementById("saveEditBtn");
      saveBtn.disabled = true;
      saveBtn.textContent = "保存中...";
      try {
        var resp = await fetch(apiBase + "/edit/" + encodeURIComponent(editingItem.name), {
          method: "POST", credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(body)
        });
        noteSessionResponse(resp);
        if (resp.status === 401) { closeEditModal(); sessionExpired(); return; }
        var data = await resp.json().catch(function () { return {}; });
        if (!resp.ok) { alert("编辑失败：" + (data.error || "未知错误")); return; }
        if (newKey !== editingItem.name) markGone(editingItem.name);
        closeEditModal();
        loadPage(state.page);
      } catch (err) {
        alert("网络错误：" + err.message);
      } finally {
        saveBtn.disabled = false;
        saveBtn.textContent = "保存修改";
      }
    }

    async function loadPage(page) {
      var p = Math.max(1, Math.floor(Number(page) || 1));
      if (state.loading) { state.pendingPage = p; return; }
      state.loading = true;
      setPagerInfo();
      var sortSelect = document.getElementById("sortSelect");
      if (sortSelect && sortSelect.value !== state.sort) sortSelect.value = state.sort;
      try {
        var qs = new URLSearchParams({ page: String(p), size: String(state.size), sort: state.sort });
        if (state.q) qs.set("q", state.q);
        var res = await fetch(apiBase + "/all?" + qs.toString(), { credentials: "same-origin", cache: "no-store" });
        noteSessionResponse(res);
        if (res.status === 401) { sessionExpired(); return; }
        if (!res.ok) { alert("加载失败"); return; }
        var data = await res.json();
        state.page = Number(data.page) || p;
        state.total = Number(data.total) || 0;
        state.totalPages = Math.max(1, Number(data.totalPages) || 1);
        var items = Array.isArray(data.links) ? data.links : [];
        var nowTs = Date.now();
        var beforeCount = items.length;
        items = items.filter(function (it) {
          var ts = state.gone[it.name];
          if (!ts) return true;
          if (nowTs - ts > 120000) { delete state.gone[it.name]; try { localStorage.setItem("url_admin_gone", JSON.stringify(state.gone)); } catch (e) {} return true; }
          return false;
        });
        if (items.length !== beforeCount) state.total = Math.max(0, state.total - (beforeCount - items.length));
        if (!items.length) renderEmpty(state.q ? "没有匹配的链接" : "暂无数据");
        else renderTable(items);
      } catch (e) {
        renderEmpty("加载失败");
      } finally {
        state.loading = false;
        setPagerInfo();
        if (state.pendingPage !== null) {
          var next = state.pendingPage;
          state.pendingPage = null;
          loadPage(next);
        }
      }
    }
    function reload() { loadPage(state.page); }
    function onSortChange() {
      var sel = document.getElementById("sortSelect");
      state.sort = sel && sel.value === "time" ? "time" : "name";
      state.page = 1;
      loadPage(1);
    }
    function normalizeSearchQuery(raw) {
      var q = String(raw == null ? "" : raw).trim();
      if (!q) return "";
      try {
        if (q.includes("://")) {
          var u = new URL(q);
          if (u.host === location.host) {
            var seg = decodeURIComponent((u.pathname || "").split("/")[1] || "");
            if (seg) q = seg;
          }
        }
      } catch (e) {}
      while (q.startsWith("/")) q = q.slice(1);
      return q.trim();
    }
    function applySearch() {
      var input = document.getElementById("searchInput");
      state.q = normalizeSearchQuery(input ? input.value : "");
      state.page = 1;
      if (input) input.value = state.q;
      loadPage(1);
    }
    function clearSearch() {
      var input = document.getElementById("searchInput");
      if (input) input.value = "";
      state.q = "";
      state.page = 1;
      loadPage(1);
    }
    function onSearchKey(ev) { if (ev && ev.key === "Enter") applySearch(); }
    function prevPage() { if (state.page > 1) loadPage(state.page - 1); }
    function nextPage() { if (state.page < state.totalPages) loadPage(state.page + 1); }
    function jumpPage() {
      var input = document.getElementById("jumpInput");
      var v = input ? Number(input.value) : NaN;
      if (Number.isFinite(v) && v >= 1) loadPage(Math.floor(v));
    }
    async function delLink(name, btn) {
      if (!name || !confirm("确定删除 /" + name + " 吗？")) return;
      if (btn) { btn.disabled = true; btn.textContent = "删除中..."; }
      try {
        var res = await fetch(apiBase + "/delete/" + encodeURIComponent(name), {
          method: "POST", credentials: "same-origin", cache: "no-store"
        });
        noteSessionResponse(res);
        if (res.status === 401) { sessionExpired(); return; }
        if (!res.ok) {
          var data = await res.json().catch(function () { return {}; });
          alert("删除失败：" + (data.error || "未知错误"));
          if (btn) { btn.disabled = false; btn.textContent = "删除"; }
          return;
        }
        markGone(name);
        loadPage(state.page);
      } catch (e) {
        alert("请求失败");
        if (btn) { btn.disabled = false; btn.textContent = "删除"; }
      }
    }
    async function logout() {
      try {
        await fetch(apiBase + "/logout", { method: "POST", credentials: "same-origin", cache: "no-store" });
      } catch (e) {}
      window.location.href = "/";
    }
    async function attemptLogin(ev) {
      ev.preventDefault();
      var pwdInput = document.getElementById("adminPassword");
      var pwd = pwdInput.value.trim();
      if (!pwd) { document.getElementById("loginError").textContent = "请输入密码"; return; }
      var btn = document.getElementById("loginBtn");
      btn.disabled = true;
      btn.textContent = "验证中...";
      try {
        var res = await fetch(apiBase + "/login", {
          method: "POST", credentials: "same-origin",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ password: pwd })
        });
        var data = await res.json().catch(function () { return {}; });
        if (res.ok && data.success) {
          pwdInput.value = "";
          document.getElementById("loginError").textContent = "";
          armSessionTimer(Number(data.expiresAt) || (Date.now() + (Number(data.expiresIn) || 3600000)));
          showAdminPanel();
        } else {
          document.getElementById("loginError").textContent = data.error || "密码错误";
          pwdInput.value = "";
          pwdInput.focus();
        }
      } catch (e) {
        document.getElementById("loginError").textContent = "网络错误，请稍后重试";
      } finally {
        btn.disabled = false;
        btn.textContent = "登录";
      }
    }

    document.addEventListener("click", function (e) {
      var btn = e.target.closest("[data-act]");
      if (btn) {
        var item = itemsByName[btn.getAttribute("data-name")];
        if (!item) return;
        if (btn.getAttribute("data-act") === "edit") openEditModal(item);
        else if (btn.getAttribute("data-act") === "qr") openQrModal(item.name);
        else if (btn.getAttribute("data-act") === "del") delLink(item.name, btn);
        return;
      }
      if (e.target.id === "editModal") closeEditModal();
      if (e.target.id === "qrModal") closeQrModal();
    });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape") { closeEditModal(); closeQrModal(); }
    });
    ["click", "keydown", "touchstart"].forEach(function (ev) {
      document.addEventListener(ev, onUserActivity, { passive: true });
    });
    document.getElementById("loginForm").addEventListener("submit", attemptLogin);
    document.getElementById("saveEditBtn").addEventListener("click", saveEdit);
    document.getElementById("editExpiry").addEventListener("change", function () {
      document.getElementById("editExpiryCustom").style.display = this.value === "custom" ? "block" : "none";
    });
    document.getElementById("qrDownloadBtn").addEventListener("click", downloadQr);
    document.getElementById("jumpInput").addEventListener("keydown", function (e) { if (e.key === "Enter") jumpPage(); });

    (async function init() {
      try {
        var res = await fetch(apiBase + "/session", { credentials: "same-origin", cache: "no-store" });
        if (res.ok) {
          var data = await res.json().catch(function () { return {}; });
          armSessionTimer(Number(data.expiresAt) || 0);
          showAdminPanel();
          return;
        }
      } catch (e) {}
      showLogin("");
    })();
  </script>
</body>
</html>`;

// ==================== 首页（生成页，配置由服务端内联） ====================
const htmlIndexTemplate = `<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="UTF-8">
  <title>短链接生成</title>
  <meta name="viewport" content="width=device-width,initial-scale=1.0,maximum-scale=1.0,user-scalable=no,viewport-fit=cover">
  <link rel="icon" href="/favicon.svg" type="image/svg+xml">
  <style>
    :root {
      --bg-color: #f3f4f6;
      --bg-gradient: radial-gradient(circle at top left, #e0f2fe 0, #f3f4f6 35%, #e5e7eb 100%);
      --card-bg: rgba(255, 255, 255, 0.82);
      --card-border: rgba(148, 163, 184, 0.45);
      --card-shadow: 0 18px 45px rgba(15, 23, 42, 0.12);
      --radius-xl: 24px;
      --radius-lg: 18px;
      --radius-md: 12px;

      --text-main: #0f172a;
      --text-sub: #6b7280;
      --text-muted: #9ca3af;

      --primary: #2563eb;
      --primary-soft: rgba(37, 99, 235, 0.12);
      --primary-border: rgba(37, 99, 235, 0.4);

      --accent: #22c55e;
      --accent-soft: rgba(34, 197, 94, 0.12);

      --input-bg: rgba(255, 255, 255, 0.98);
      --input-border: rgba(148, 163, 184, 0.7);
      --input-focus-ring: rgba(59, 130, 246, 0.55);

      --button-primary-from: #2563eb;
      --button-primary-to: #4f46e5;
      --button-primary-shadow: 0 14px 30px rgba(37, 99, 235, 0.35);

      --button-accent-from: #16a34a;
      --button-accent-to: #22c55e;
      --button-accent-shadow: 0 12px 26px rgba(34, 197, 94, 0.32);

      --result-bg: rgba(248, 250, 252, 0.92);
      --result-border: rgba(148, 163, 184, 0.4);
    }

    @media (prefers-color-scheme: dark) {
      :root {
        --bg-color: #020617;
        --bg-gradient: radial-gradient(circle at top left, #0f172a 0, #020617 40%, #020617 100%);
        --card-bg: rgba(15, 23, 42, 0.88);
        --card-border: rgba(51, 65, 85, 0.9);
        --card-shadow: 0 22px 60px rgba(15, 23, 42, 0.9);

        --text-main: #e5e7eb;
        --text-sub: #9ca3af;
        --text-muted: #6b7280;

        --input-bg: rgba(15, 23, 42, 0.96);
        --input-border: rgba(75, 85, 99, 0.9);

        --result-bg: rgba(15, 23, 42, 0.96);
        --result-border: rgba(55, 65, 81, 0.9);
      }
    }

    * { box-sizing: border-box; }

    html, body {
      margin: 0;
      padding: 0;
      height: 100%;
    }
    body {
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
      background: var(--bg-gradient), var(--bg-color);
      color: var(--text-main);
      min-height: 100vh;
      margin: 0;
      -webkit-font-smoothing: antialiased;
    }
    .page {
      width: 100%;
      min-height: 100vh;
      display: flex;
      flex-direction: column;
      padding: 26px 18px 36px;
    }

    .brand {
      display: flex;
      align-items: center;
      gap: 8px;
      margin-bottom: 16px;
      padding-left: 4px;
      user-select: none;
    }

    .brand-dot {
      width: 9px;
      height: 9px;
      border-radius: 999px;
      background: radial-gradient(circle at 30% 20%, #38bdf8 0, #2563eb 35%, #4f46e5 100%);
      box-shadow: 0 0 18px rgba(56, 189, 248, 0.8);
    }

    .brand-title {
      font-size: 13px;
      letter-spacing: 0.14em;
      text-transform: uppercase;
      color: var(--text-muted);
    }
    .shell {
      position: relative;
      flex: 1;
      display: flex;
      align-items: center;
      justify-content: center;
      width: 100%;
    }

    .shell::before {
      content: "";
      position: absolute;
      inset: -80px;
      background:
        radial-gradient(circle at 10% 0, rgba(59,130,246,0.16) 0, transparent 55%),
        radial-gradient(circle at 120% 120%, rgba(129,140,248,0.18) 0, transparent 55%);
      opacity: 0.9;
      pointer-events: none;
      z-index: -1;
    }
    .card {
      background: var(--card-bg);
      border-radius: var(--radius-xl);
      border: 1px solid var(--card-border);
      box-shadow: var(--card-shadow);
      padding: 26px 22px 22px;
      width: 100%;
      max-width: 520px;
      backdrop-filter: blur(20px) saturate(140%);
      -webkit-backdrop-filter: blur(20px) saturate(140%);
    }
    @media (min-width: 640px) {
      .card {
        padding: 30px 28px 26px;
      }
    }

    .card-header {
      margin-bottom: 18px;
    }

    .title-row {
      display: flex;
      align-items: baseline;
      justify-content: space-between;
      gap: 12px;
    }

    h1 {
      margin: 0;
      font-size: 22px;
      font-weight: 650;
      letter-spacing: 0.03em;
    }

    .badge {
      font-size: 10px;
      padding: 3px 8px;
      border-radius: 999px;
      background: var(--primary-soft);
      color: #1d4ed8;
      border: 1px solid rgba(129, 140, 248, 0.35);
      text-transform: uppercase;
      letter-spacing: 0.12em;
      white-space: nowrap;
    }

    .subtitle {
      margin: 6px 0 0;
      font-size: 13px;
      color: var(--text-sub);
    }

    .form {
      margin-top: 16px;
      display: flex;
      flex-direction: column;
      gap: 14px;
    }

    .field {
      display: flex;
      flex-direction: column;
      gap: 6px;
    }

    label {
      font-size: 12px;
      font-weight: 500;
      color: var(--text-sub);
    }

    input[type="url"],
    input[type="text"] {
      width: 100%;
      padding: 11px 12px;
      font-size: 14px;
      border-radius: var(--radius-md);
      border: 1px solid var(--input-border);
      background: var(--input-bg);
      color: var(--text-main);
      outline: none;
      transition: border-color 0.16s ease, box-shadow 0.16s ease, background-color 0.16s ease, transform 0.06s ease;
    }

    input::placeholder {
      color: var(--text-muted);
    }

    input:focus {
      border-color: var(--primary);
      box-shadow:
        0 0 0 1px var(--primary-border),
        0 0 0 6px var(--input-focus-ring);
      transform: translateY(-0.5px);
    }

    .inline-row { display: flex; gap: 10px; flex-wrap: wrap; }
    .inline-row > .field { flex: 1; min-width: 0; }

    .captcha-wrapper {
      min-height: 58px;
      display: flex;
      align-items: center;
      justify-content: flex-start;
      margin: 0;
      padding: 0;
    }

    .captcha-tip {
      font-size: 11px;
      color: var(--text-muted);
      margin-top: 4px;
    }

    .primary-btn {
      margin-top: 0;
      width: 100%;
      padding: 13px 14px;
      border-radius: var(--radius-lg);
      border: none;
      cursor: pointer;
      font-size: 15px;
      font-weight: 600;
      letter-spacing: 0.04em;
      text-align: center;
      color: #ffffff;
      background-image: linear-gradient(90deg, var(--button-primary-from), var(--button-primary-to));
      box-shadow: var(--button-primary-shadow);
      transform: translateY(0);
      transition:
        box-shadow 0.18s ease,
        transform 0.18s ease,
        filter 0.18s ease,
        opacity 0.18s ease;
    }

    .primary-btn:hover {
      transform: translateY(-1px);
      filter: brightness(1.04);
      box-shadow: 0 18px 38px rgba(37, 99, 235, 0.45);
    }

    .primary-btn:active {
      transform: translateY(0);
      box-shadow: 0 10px 24px rgba(30, 64, 175, 0.6);
      filter: brightness(0.97);
    }

    .primary-btn:disabled {
      cursor: default;
      opacity: 0.65;
      box-shadow: none;
      filter: grayscale(0.1);
    }

    .result {
      margin-top: 18px;
      padding: 14px 12px 12px;
      border-radius: var(--radius-lg);
      background: var(--result-bg);
      border: 1px solid var(--result-border);
      display: none;
    }

    .result-label {
      font-size: 11px;
      text-transform: uppercase;
      letter-spacing: 0.14em;
      color: var(--text-muted);
      margin-bottom: 6px;
    }

    .result-link {
      font-weight: 650;
      font-size: 14px;
      color: var(--primary);
      word-break: break-all;
      margin-bottom: 10px;
    }

    .copy-btn {
      width: 100%;
      padding: 10px 12px;
      border-radius: var(--radius-md);
      border: none;
      cursor: pointer;
      font-size: 14px;
      font-weight: 550;
      color: #ffffff;
      background-image: linear-gradient(90deg, var(--button-accent-from), var(--button-accent-to));
      box-shadow: var(--button-accent-shadow);
      transition: box-shadow 0.18s ease, transform 0.18s ease, filter 0.18s ease;
    }

    .copy-btn:hover {
      transform: translateY(-0.5px);
      filter: brightness(1.03);
      box-shadow: 0 16px 34px rgba(34, 197, 94, 0.45);
    }

    .copy-btn:active {
      transform: translateY(0);
      box-shadow: 0 10px 22px rgba(22, 163, 74, 0.65);
      filter: brightness(0.98);
    }

    .footnote {
      margin-top: 12px;
      font-size: 11px;
      color: var(--text-muted);
      text-align: center;
      user-select: none;
    }

    @media (max-width: 480px) {
      .card { border-radius: 20px; }
      h1 { font-size: 20px; }
    }
  
    /* 新增：有效期/密码/二维码 */
    select {
      width: 100%; padding: 11px 12px; font-size: 16px; border-radius: var(--radius-md);
      border: 1px solid var(--input-border); background: var(--input-bg); color: var(--text-main); outline: none;
    }
    select:focus { border-color: var(--primary); box-shadow: 0 0 0 1px var(--primary-border), 0 0 0 6px var(--input-focus-ring); }
    input[type="password"] {
      width: 100%; padding: 11px 12px; font-size: 16px; border-radius: var(--radius-md);
      border: 1px solid var(--input-border); background: var(--input-bg); color: var(--text-main); outline: none;
    }
    input[type="password"]:focus { border-color: var(--primary); box-shadow: 0 0 0 1px var(--primary-border), 0 0 0 6px var(--input-focus-ring); }
    .result-meta { font-size: 12px; color: var(--text-sub); margin-bottom: 10px; display:flex; align-items:center; gap:8px; flex-wrap:wrap; }
    .pw-badge { display:inline-flex; align-items:center; padding:2px 10px; border-radius:999px; font-size:12px; font-weight:600; background:rgba(245,158,11,.16); color:#b45309; border:1px solid rgba(245,158,11,.45); overflow-wrap:anywhere; }
    .qr-box { display: flex; justify-content: center; padding: 12px; background: #fff; border-radius: var(--radius-md); margin-bottom: 10px; }
    .qr-box svg { width: 180px; height: 180px; }
    .btn-row { display: flex; gap: 10px; }
    .btn-row .copy-btn { flex: 1; }
    .ghost-btn {
      flex: 1; padding: 10px 12px; border-radius: var(--radius-md); cursor: pointer;
      font-size: 14px; font-weight: 550; color: var(--text-main);
      background: transparent; border: 1px solid var(--input-border);
    }
    .captcha-error { font-size: 12px; color: #ef4444; margin-top: 4px; display: none; }
    .captcha-wrapper { width: 180px; height: 39px; min-height: 39px; overflow: hidden; box-sizing: border-box; }
    .captcha-wrapper > div { transform: scale(0.6); transform-origin: left center; flex: none; }
    .pw-row { display:flex; gap:8px; }
    .pw-row input { flex:none; width: calc(50% - 5px); min-width:0; box-sizing:border-box; }
    #maxVisitsField { flex:none; width: calc(50% - 5px); }
    .rand-btn { flex:none; padding:0 14px; border-radius:var(--radius-md); cursor:pointer; font-size:14px; font-weight:550; color:var(--text-main); background:transparent; border:1px solid var(--input-border); }
    .check-row { display:flex; align-items:center; gap:8px; font-size:14px; color:var(--text-main); cursor:pointer; padding:11px 0; }
    .check-row input { width:18px; height:18px; flex:none; }
    input[type="datetime-local"], input[type="number"] { width:100%; max-width:100%; min-width:0; padding:11px 12px; border-radius:var(--radius-md); border:1px solid var(--input-border); background:var(--input-bg); color:var(--text-main); outline:none; box-sizing:border-box; -webkit-appearance:none; appearance:none; }
    #expiryCustomField { min-width:0; }
    input[type="datetime-local"] { height:36px; min-height:36px; padding-top:5px; padding-bottom:5px; }
    /* 页面锁死不滚动（背景光晕层 inset:-80px 会撑宽页面）；内容超高时只在卡片内滚 */
    html, body { height: 100%; overflow: hidden; }
    .page { height: 100dvh; height: 100svh; min-height: 0; overflow: clip; }
    input, select, textarea { font-size: 16px !important; }
    .shell { min-height: 0; }
    .shell .brand { flex: none; }
    .shell .card { max-height: calc(100% - 40px); overflow-y: auto; }
    /* 品牌行贴在卡片正上方，与卡片同宽左对齐 */
    .shell { flex-direction: column; }
    .shell .brand { width: 100%; max-width: 520px; margin: 0 0 14px; }
  </style>
</head>
<body>
  <div class="page">
    <main class="shell">
      <header class="brand">
        <div class="brand-dot"></div>
        <span class="brand-title">SHORT URL SERVICE</span>
      </header>

      <section class="card">
        <div class="card-header">
          <div class="title-row">
            <h1>短链接生成</h1>
            <a class="badge" id="adminBadge" href="/admin" style="text-decoration:none; cursor:pointer;">LIQUID GLASS UI</a>
          </div>
        </div>

        <form class="form" id="createForm">
          <div class="field">
            <label for="u">长链接</label>
            <input type="url" id="u" placeholder="https://example.com/…" autocomplete="off" required />
          </div>

          <div class="inline-row">
            <div class="field">
              <label for="k">自定义后缀（可选）</label>
              <input type="text" id="k" placeholder="留空随机生成" autocomplete="off" maxlength="32" />
            </div>
            <div class="field">
              <label for="expiry">有效期</label>
              <select id="expiry" onchange="onExpiryChange()">
                <option value="0">永久有效</option>
                <option value="1">1 天</option>
                <option value="7">7 天</option>
                <option value="30">30 天</option>
                <option value="90">90 天</option>
                <option value="365">1 年</option>
                <option value="custom">自定义日期</option>
              </select>
            </div>
          </div>

          <div class="field" id="expiryCustomField" style="display:none;">
            <label for="expiryCustom">到期时间</label>
            <input type="datetime-local" id="expiryCustom" step="1" />
          </div>

          <div class="field">
            <label for="pw">访问密码（可选）</label>
            <div class="pw-row">
              <input type="text" id="pw" placeholder="留空则任何人可打开" autocomplete="off" maxlength="128" />
              <button type="button" class="rand-btn" onclick="randomPassword()">随机</button>
            </div>
          </div>

          <div class="inline-row">
            <div class="field" id="maxVisitsField">
              <label for="maxVisits">最大访问次数（可选）</label>
              <input type="number" id="maxVisits" placeholder="留空不限" min="1" max="1000000" />
            </div>
            <div class="field" id="autoDeleteField" style="visibility:hidden; pointer-events:none;">
              <label>&nbsp;</label>
              <label class="check-row"><input type="checkbox" id="autoDelete" /> 过期自动删除</label>
            </div>
          </div>

          <div class="field">
            <div id="captcha-container" class="captcha-wrapper"></div>
            <div id="captcha-error" class="captcha-error"></div>
          </div>

          <button type="submit" id="btn" class="primary-btn">立即生成</button>
        </form>

        <div id="res" class="result">
          <div class="result-label">SHORT LINK</div>
          <div id="link" class="result-link"></div>
          <div id="resultMeta" class="result-meta"></div>
          <div id="qrBox" class="qr-box" style="display:none;"></div>
          <div class="btn-row">
            <button class="copy-btn" id="copyBtn" type="button">点击复制</button>
            <button class="ghost-btn" id="qrDownloadBtn" type="button" style="display:none;">下载二维码</button>
          </div>
        </div>
      </section>
    </main>
  </div>

  <script src="/assets/qrcode-1.4.4.js"></script>
  <script>
    var INDEX_CONFIG = /*__INDEX_CONFIG__*/null;
    var tk = "";
    var turnstileWidgetId = null;
    var lastResult = { full: "", key: "", svg: "" };

    function setBtnEnabled(enabled) {
      document.getElementById("btn").disabled = !enabled;
    }
    function showCaptchaError(msg) {
      var el = document.getElementById("captcha-error");
      el.textContent = msg || "";
      el.style.display = msg ? "block" : "none";
    }
    function resetTurnstile() {
      tk = "";
      if (INDEX_CONFIG.captchaEnabled) {
        setBtnEnabled(false);
        if (window.turnstile && turnstileWidgetId !== null) {
          try { window.turnstile.reset(turnstileWidgetId); } catch (e) {}
        }
      }
    }
    function initCaptcha() {
      if (!INDEX_CONFIG.captchaEnabled) { document.getElementById("captcha-container").style.display = "none"; setBtnEnabled(true); return; }
      setBtnEnabled(false);
      if (!INDEX_CONFIG.siteKey) {
        showCaptchaError("人机验证未配置（缺少站点密钥），暂时无法生成");
        return;
      }
      var script = document.createElement("script");
      script.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit";
      script.async = true;
      script.onload = function () {
        try {
          turnstileWidgetId = window.turnstile.render("#captcha-container", {
            sitekey: INDEX_CONFIG.siteKey,
            callback: function (t) { tk = t; showCaptchaError(""); setBtnEnabled(true); },
            "expired-callback": function () { tk = ""; setBtnEnabled(false); },
            "error-callback": function () { tk = ""; setBtnEnabled(false); showCaptchaError("人机验证加载失败，请刷新页面重试"); }
          });
        } catch (e) {
          showCaptchaError("人机验证加载失败，请刷新页面重试");
        }
      };
      script.onerror = function () { showCaptchaError("人机验证加载失败，请刷新页面重试"); };
      document.head.appendChild(script);
    }

    function pad2(n) { return String(n).padStart(2, "0"); }
    function formatTime(ms) {
      var d = new Date(ms);
      return d.getFullYear() + "-" + pad2(d.getMonth() + 1) + "-" + pad2(d.getDate())
        + " " + pad2(d.getHours()) + ":" + pad2(d.getMinutes());
    }

    function onExpiryChange() {
      var v = document.getElementById("expiry").value;
      document.getElementById("expiryCustomField").style.display = v === "custom" ? "block" : "none";
      var adf = document.getElementById("autoDeleteField"); adf.style.visibility = v !== "0" ? "visible" : "hidden"; adf.style.pointerEvents = v !== "0" ? "auto" : "none";
      if (v === "0") document.getElementById("autoDelete").checked = false;
    }
    function randomPassword() {
      var chars = "ABCDEFGHJKMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789";
      var arr = new Uint32Array(12);
      crypto.getRandomValues(arr);
      var pw = "";
      for (var i = 0; i < 12; i++) pw += chars[arr[i] % chars.length];
      document.getElementById("pw").value = pw;
    }

    async function onSubmit(ev) {
      ev.preventDefault();
      var u = document.getElementById("u").value.trim();
      var k = document.getElementById("k").value.trim();
      var pw = document.getElementById("pw").value;
      var expirySel = document.getElementById("expiry").value;
      var expiry = expirySel === "custom" ? 0 : (Number(expirySel) || 0);
      var expiresAt = 0;
      if (expirySel === "custom") {
        var cv = document.getElementById("expiryCustom").value;
        expiresAt = cv ? new Date(cv).getTime() : 0;
        if (!expiresAt || expiresAt <= Date.now()) { alert("请选择一个未来的到期时间"); return; }
      }
      var maxVisitsRaw = document.getElementById("maxVisits").value.trim();
      var maxVisits = maxVisitsRaw ? Number(maxVisitsRaw) : 0;
      if (maxVisitsRaw && (!Number.isInteger(maxVisits) || maxVisits < 1)) { alert("最大访问次数需为正整数"); return; }
      var autoDelete = document.getElementById("autoDelete").checked;
      var parsed;
      try { parsed = new URL(u); } catch (e) { alert("请输入以 http 或 https 开头的完整链接"); return; }
      if (parsed.protocol !== "http:" && parsed.protocol !== "https:") { alert("仅支持 http/https 链接"); return; }
      if (k && !/^[a-zA-Z0-9_-]{1,32}$/.test(k)) { alert("后缀只能包含字母、数字、_ 和 -，最长 32 位"); return; }
      if (INDEX_CONFIG.captchaEnabled && !tk) { alert("请先完成人机验证"); return; }

      setBtnEnabled(false);
      try {
        var res = await fetch("/", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ url: u, key: k, password: pw, expiresInDays: expiry, expiresAt: expiresAt, maxVisits: maxVisits, autoDelete: autoDelete, cf_token: tk })
        });
        var d = await res.json().catch(function () { return {}; });
        if (!res.ok || !d.key) {
          alert("错误：" + (d.error || "生成失败"));
          return;
        }
        try {
          var goneMap = JSON.parse(localStorage.getItem("url_admin_gone") || "{}");
          if (goneMap[d.key.slice(1)]) { delete goneMap[d.key.slice(1)]; localStorage.setItem("url_admin_gone", JSON.stringify(goneMap)); }
        } catch (e) {}
        var full = window.location.origin + d.key;
        lastResult = { full: full, key: d.key.slice(1), svg: "" };
        var linkEl = document.getElementById("link");
        linkEl.innerHTML = "";
        var a = document.createElement("a");
        a.href = full;
        a.target = "_blank";
        a.rel = "noopener noreferrer";
        a.textContent = full;
        linkEl.appendChild(a);
        var metaEl = document.getElementById("resultMeta");
        metaEl.innerHTML = "";
        var metaText = document.createElement("span");
        metaText.textContent = (d.expiresAt ? "到期：" + formatTime(d.expiresAt) : "永久有效")
          + (d.maxVisits ? " · 最多访问 " + d.maxVisits + " 次" : "")
          + (d.autoDelete ? " · 过期自动删除" : "");
        metaEl.appendChild(metaText);
        if (d.hasPassword && pw) {
          var pwBadge = document.createElement("span");
          pwBadge.className = "pw-badge";
          pwBadge.title = "访问密码";
          pwBadge.textContent = pw;
          metaEl.appendChild(pwBadge);
        }
        // 生成成功后清空上方输入框
        document.getElementById("u").value = "";
        document.getElementById("k").value = "";
        document.getElementById("pw").value = "";
        document.getElementById("expiry").value = "0";
        document.getElementById("expiryCustom").value = "";
        document.getElementById("expiryCustomField").style.display = "none";
        document.getElementById("maxVisits").value = "";
        document.getElementById("autoDelete").checked = false;
        onExpiryChange();
        var qrBox = document.getElementById("qrBox");
        var dlBtn = document.getElementById("qrDownloadBtn");
        try {
          var qr = qrcode(0, "M");
          qr.addData(full);
          qr.make();
          lastResult.svg = qr.createSvgTag({ cellSize: 6, margin: 12, scalable: true });
          qrBox.innerHTML = lastResult.svg;
          qrBox.style.display = "flex";
          dlBtn.style.display = "block";
        } catch (e) {
          qrBox.style.display = "none";
          dlBtn.style.display = "none";
        }
        document.getElementById("res").style.display = "block";
      } catch (e) {
        alert("请求失败，请稍后重试。");
      } finally {
        resetTurnstile();
        if (!INDEX_CONFIG.captchaEnabled) setBtnEnabled(true);
      }
    }

    async function copyResult() {
      var text = lastResult.full || document.getElementById("link").textContent.trim();
      if (!text) return;
      var btn = document.getElementById("copyBtn");
      var old = btn.innerText;
      function done(ok) {
        btn.innerText = ok ? "✅ 已复制" : "复制失败，请长按链接复制";
        setTimeout(function () { btn.innerText = old; }, 2000);
      }
      try {
        if (navigator.clipboard && window.isSecureContext) {
          await navigator.clipboard.writeText(text);
          done(true);
          return;
        }
        throw new Error("clipboard unavailable");
      } catch (e) {
        try {
          var ta = document.createElement("textarea");
          ta.value = text;
          ta.style.position = "fixed";
          ta.style.opacity = "0";
          document.body.appendChild(ta);
          ta.select();
          var ok = document.execCommand("copy");
          ta.remove();
          done(ok);
        } catch (e2) {
          done(false);
        }
      }
    }

    function downloadQr() {
      if (!lastResult.svg) return;
      var blob = new Blob([lastResult.svg], { type: "image/svg+xml" });
      var a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = "qr-" + lastResult.key + ".svg";
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(function () { URL.revokeObjectURL(a.href); }, 2000);
    }

    if (INDEX_CONFIG.adminPath) document.getElementById("adminBadge").href = INDEX_CONFIG.adminPath;
    document.getElementById("createForm").addEventListener("submit", onSubmit);
    document.getElementById("copyBtn").addEventListener("click", copyResult);
    document.getElementById("qrDownloadBtn").addEventListener("click", downloadQr);
    initCaptcha();
  </script>
</body>
</html>`;

const __indexHtmlCache = { signature: "", html: "" };
function renderIndexHtml(cfg) {
  const signature = (cfg.captchaEnabled ? "1" : "0") + "|" + cfg.turnstileSiteKey + "|" + cfg.adminBase;
  if (__indexHtmlCache.signature === signature) return __indexHtmlCache.html;
  const configJson = JSON.stringify({ captchaEnabled: cfg.captchaEnabled, siteKey: cfg.turnstileSiteKey, adminPath: cfg.adminBase })
    .replaceAll("<", "\\u003c");
  const html = htmlIndexTemplate.replace("/*__INDEX_CONFIG__*/null", configJson);
  __indexHtmlCache.signature = signature;
  __indexHtmlCache.html = html;
  return html;
}

// ==================== 业务处理 ====================
const WORKER_VERSION = "2.2.1";

async function verifyTurnstile(cfg, request, token) {
  if (!cfg.turnstileSecretKey) return { error: "验证码服务未配置", status: 500 };
  if (typeof token !== "string" || !token.trim()) return { error: "缺少人机验证", status: 403 };
  const form = new FormData();
  form.append("secret", cfg.turnstileSecretKey);
  form.append("response", token);
  form.append("remoteip", request.headers.get("CF-Connecting-IP") || "");
  let verifyData;
  try {
    const resp = await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
      method: "POST",
      body: form,
      signal: AbortSignal.timeout(5000),
    });
    verifyData = await resp.json();
  } catch {
    return { error: "验证服务异常", status: 500 };
  }
  if (!verifyData || !verifyData.success) return { error: "人机验证失败", status: 403 };
  const expectedHost = new URL(request.url).hostname;
  if (verifyData.hostname && verifyData.hostname !== expectedHost) {
    return { error: "人机验证失败", status: 403 };
  }
  return null;
}

function parseMaxVisits(value) {
  if (value === undefined || value === null || value === "") return 0;
  const n = typeof value === "number" ? value : NaN;
  if (!Number.isInteger(n) || n < 0 || n > 1000000) return null;
  return n;
}
function parseExpiresAt(value) {
  if (value === undefined || value === null || value === 0) return 0;
  const n = typeof value === "number" ? value : NaN;
  if (!Number.isFinite(n) || n <= Date.now() || n > Date.now() + 3650 * 86400000) return null;
  return Math.floor(n);
}
function parseExpiryDays(value) {
  if (value === undefined || value === null) return 0;
  const n = typeof value === "number" ? value : NaN;
  if (!Number.isInteger(n) || n < 0 || n > 3650) return null;
  return n;
}

async function handleCreate(cfg, env, request) {
  if (!sameOrigin(request)) return jsonError("Forbidden", 403);
  const limit = consumeRateLimit("create:" + getClientIp(request), PUBLIC_CREATE_WINDOW_MS, PUBLIC_CREATE_MAX_REQUESTS);
  if (!limit.allowed) {
    return jsonError("请求过于频繁，请稍后再试", 429, { "Retry-After": String(limit.retryAfter) });
  }
  const contentType = request.headers.get("content-type") || "";
  if (!contentType.includes("application/json")) return jsonError("仅支持 application/json", 415);
  let req;
  try { req = await readJsonBody(request); } catch (e) { return bodyErrorResponse(e); }
  if (!isPlainObject(req)) return jsonError("请求格式错误", 400);

  const requestHost = new URL(request.url).hostname;
  const target = validateTargetUrl(req.url, cfg, requestHost);
  if (target.error) return jsonError(target.error, target.status);
  const normalizedUrl = target.normalized;

  if (req.key !== undefined && typeof req.key !== "string") return jsonError("后缀格式错误", 400);
  const customKey = typeof req.key === "string" ? req.key.trim() : "";
  if (customKey) {
    const keyError = validateCustomKey(customKey, cfg);
    if (keyError) return jsonError(keyError.error, keyError.status);
  }
  if (req.password !== undefined && typeof req.password !== "string") return jsonError("访问密码格式错误", 400);
  const linkPassword = typeof req.password === "string" ? req.password : "";
  if (linkPassword.length > 128) return jsonError("访问密码过长", 400);
  const expiresInDays = parseExpiryDays(req.expiresInDays);
  if (expiresInDays === null) return jsonError("有效期不正确", 400);
  const customExpiresAt = parseExpiresAt(req.expiresAt);
  if (customExpiresAt === null) return jsonError("到期时间不正确（需为未来时间）", 400);
  const expiresAt = customExpiresAt || (expiresInDays > 0 ? Date.now() + expiresInDays * 86400000 : 0);
  const maxVisits = parseMaxVisits(req.maxVisits);
  if (maxVisits === null) return jsonError("最大访问次数不正确", 400);
  const autoDelete = req.autoDelete === true;

  // 先过人机验证，再查后缀占用，避免无验证枚举已占用的后缀
  if (cfg.captchaEnabled) {
    const captchaError = await verifyTurnstile(cfg, request, req.cf_token);
    if (captchaError) return jsonError(captchaError.error, captchaError.status);
  }

  if (customKey && (await env.LINKS.get(customKey)) !== null) {
    return jsonError("该后缀已被占用", 409);
  }

  // 去重：无自定义后缀、无密码、无有效期时，同一长链接返回已有后缀（不重写、不重置创建时间）
  if (!customKey && !linkPassword && !expiresAt && !maxVisits && !autoDelete) {
    const hash = await sha512Hex(normalizedUrl);
    const existKey = await env.LINKS.get(hash);
    if (existKey && !reservedShortKey(existKey, cfg) && !cfg.suffixBlacklist.has(existKey.toLowerCase())) {
      const existing = await env.LINKS.getWithMetadata(existKey);
      const fields = readMetaFields(existing.metadata);
      if (existing.value === normalizedUrl && !fields.hasPassword && !fields.expiresAt && !fields.maxVisits && !fields.autoDelete) {
        return jsonResponse({ key: "/" + existKey, expiresAt: 0, hasPassword: false, deduplicated: true });
      }
    }
  }

  let key = customKey;
  if (!key) {
    for (let len = 6; len <= 8 && !key; len++) {
      for (let attempt = 0; attempt < 30; attempt++) {
        const candidate = randomKey(len);
        if (reservedShortKey(candidate, cfg)) continue;
        if (cfg.suffixBlacklist.has(candidate.toLowerCase())) continue;
        if ((await env.LINKS.get(candidate)) !== null) continue;
        key = candidate;
        break;
      }
    }
    if (!key) return jsonError("生成失败，请稍后重试", 500);
  }

  const pw = linkPassword ? await hashLinkPassword(linkPassword) : {};
  const metadata = makeMetadata({
    createdAt: Date.now(), expiresAt, pwSalt: pw.pwSalt, pwHash: pw.pwHash,
    pwPlain: linkPassword || "", url: normalizedUrl, maxVisits, autoDelete,
  });
  // KV 无 CAS 且最终一致，不做 put 后回读校验（会误报冲突）；并发同后缀以最后写入为准
  await env.LINKS.put(key, normalizedUrl, { metadata });
  await writeHashIndex(env, normalizedUrl, key);
  __goneKeys.delete(key);
  invalidateAdminListCache();
  return jsonResponse({ key: "/" + key, expiresAt, hasPassword: !!linkPassword, maxVisits, autoDelete });
}

async function handleAdminList(cfg, env, request, url) {
  const pageRaw = Number(url.searchParams.get("page") || "1");
  const sizeRaw = Number(url.searchParams.get("size") || "10");
  const sort = String(url.searchParams.get("sort") || "name").toLowerCase() === "time" ? "time" : "name";
  const qRaw = String(url.searchParams.get("q") || "").trim().replace(/^\/+/, "");
  const q = qRaw.toLowerCase();
  const size = Math.min(50, Math.max(1, Math.floor(Number.isFinite(sizeRaw) ? sizeRaw : 10)));

  await flushClicks(env); // 让本 isolate 的点击数先落盘，后台数字更准
  let index = await getAdminIndexCached(env);
  // 过期自动删除：列表时顺带清理
  const expiredAuto = index.filter((it) => it.autoDelete && it.expiresAt && it.expiresAt <= Date.now());
  if (expiredAuto.length) {
    for (const it of expiredAuto) await deleteLinkCore(env, it.name);
    const goneSet = new Set(expiredAuto.map((it) => it.name));
    index = index.filter((it) => !goneSet.has(it.name));
    invalidateAdminListCache();
  }
  if (__goneKeys.size) {
    const nowTs = Date.now();
    for (const [k, ts] of __goneKeys) if (nowTs - ts > 120000) __goneKeys.delete(k);
    if (__goneKeys.size) index = index.filter((it) => !__goneKeys.has(it.name));
  }

  if (q) {
    // 没有元数据预览的老链接需要读值才能搜长链接；新链接只比对元数据，不逐个读 KV
    const needValue = index.filter((it) => !it.urlPreview);
    let ptr = 0;
    async function worker() {
      while (ptr < needValue.length) {
        const it = needValue[ptr++];
        const val = await env.LINKS.get(it.name);
        if (typeof val === "string" && val) {
          it.urlPreview = val;
          it.urlFull = true;
        } else {
          it.missing = true;
        }
      }
    }
    await Promise.all(Array.from({ length: Math.min(20, needValue.length) }, () => worker()));
    index = index.filter((it) =>
      it.name.toLowerCase().includes(q) || (it.urlPreview || "").toLowerCase().includes(q));
  }

  if (sort === "time") {
    index.sort((a, b) => (b.createdAt - a.createdAt) || a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" }));
  } else {
    index.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: "base" }));
  }

  const total = index.length;
  const totalPages = Math.max(1, Math.ceil(total / size));
  const page = Math.min(totalPages, Math.max(1, Math.floor(Number.isFinite(pageRaw) ? pageRaw : 1)));
  const pageItems = index.slice((page - 1) * size, page * size);

  const links = await Promise.all(pageItems.map(async (it) => {
    let value = it.urlFull ? it.urlPreview : "";
    let missing = !!it.missing;
    if (!value && !missing) {
      const val = await env.LINKS.get(it.name);
      if (typeof val === "string" && val) value = val;
      else missing = true; // 只标记，不自动删除（KV 最终一致性下刚创建的链接可能暂时读不到）
    }
    const clicks = (parseInt((await env.LINKS.get("SYS_STATS_" + it.name)) || "0", 10) || 0)
      + (__pendingClicks.get(it.name) || 0);
    return {
      name: it.name, value, missing, clicks,
      createdAt: it.createdAt, expiresAt: it.expiresAt, hasPassword: it.hasPassword,
      maxVisits: it.maxVisits, autoDelete: it.autoDelete,
      deadStatus: it.deadStatus, deadAt: it.deadAt,
      password: it.hasPassword && it.pwPlain ? it.pwPlain : null,
    };
  }));

  return jsonResponse({ page, size, sort, q: qRaw, total, totalPages, links });
}

async function deleteLinkCore(env, keyDel) {
  const longUrl = await env.LINKS.get(keyDel);
  if (longUrl) await removeHashIndex(env, longUrl, keyDel);
  await env.LINKS.delete("SYS_STATS_" + keyDel);
  await env.LINKS.delete(keyDel);
  __goneKeys.set(keyDel, Date.now());
  return longUrl !== null;
}

async function handleAdminDelete(cfg, env, request, keyDel) {
  if (!KEY_PATTERN.test(keyDel)) return jsonError("Bad Request", 400);
  const existed = await deleteLinkCore(env, keyDel);
  invalidateAdminListCache();
  return jsonResponse({ success: true, existed });
}

async function handleAdminBatchDelete(cfg, env, request) {
  let body;
  try { body = await readJsonBody(request); } catch (e) { return bodyErrorResponse(e); }
  const keys = isPlainObject(body) && Array.isArray(body.keys) ? body.keys : null;
  if (!keys || !keys.length || keys.length > 200) return jsonError("请选择要删除的链接", 400);
  let deleted = 0;
  for (const k of keys) {
    if (typeof k !== "string" || !KEY_PATTERN.test(k)) continue;
    if (await deleteLinkCore(env, k)) deleted++;
  }
  invalidateAdminListCache();
  return jsonResponse({ success: true, deleted });
}

async function collectAllLinks(env) {
  const index = await buildAdminIndex(env);
  const out = [];
  for (const it of index) {
    const rec = await env.LINKS.getWithMetadata(it.name);
    if (!rec.value) continue;
    const f = readMetaFields(rec.metadata);
    const clicks = parseInt((await env.LINKS.get("SYS_STATS_" + it.name)) || "0", 10) || 0;
    out.push({
      key: it.name, url: rec.value, password: f.pwPlain || "",
      pwSalt: f.pwSalt, pwHash: f.pwHash,
      createdAt: f.createdAt, expiresAt: f.expiresAt,
      maxVisits: f.maxVisits, autoDelete: f.autoDelete, clicks,
    });
  }
  out.sort((a, b) => a.key.localeCompare(b.key));
  return out;
}

async function handleAdminExport(cfg, env) {
  await flushClicks(env);
  const links = await collectAllLinks(env);
  return jsonResponse({ app: "url-shortlink", version: WORKER_VERSION, exportedAt: Date.now(), links });
}

async function handleAdminImport(cfg, env, request) {
  let body;
  try { body = await readJsonBody(request, 2 * 1024 * 1024); } catch (e) { return bodyErrorResponse(e); }
  const links = isPlainObject(body) && Array.isArray(body.links) ? body.links : null;
  if (!links || links.length > 1000) return jsonError("导入文件格式不正确", 400);
  const requestHost = new URL(request.url).hostname;
  let imported = 0, skipped = 0;
  for (const item of links) {
    if (!isPlainObject(item) || typeof item.key !== "string" || typeof item.url !== "string") { skipped++; continue; }
    const key = item.key.trim().replace(/^\/+|\/+$/g, "");
    if (validateCustomKey(key, cfg)) { skipped++; continue; }
    const target = validateTargetUrl(item.url, cfg, requestHost);
    if (target.error) { skipped++; continue; }
    if ((await env.LINKS.get(key)) !== null) { skipped++; continue; }
    let pwSalt = "", pwHash = "", pwPlain = "";
    if (typeof item.pwSalt === "string" && typeof item.pwHash === "string" && item.pwSalt && item.pwHash) {
      pwSalt = item.pwSalt; pwHash = item.pwHash;
      pwPlain = typeof item.password === "string" ? item.password.slice(0, 128) : "";
    } else if (typeof item.password === "string" && item.password) {
      ({ pwSalt, pwHash } = await hashLinkPassword(item.password.slice(0, 128)));
      pwPlain = item.password.slice(0, 128);
    }
    const metadata = makeMetadata({
      createdAt: Number(item.createdAt) > 0 ? Number(item.createdAt) : Date.now(),
      expiresAt: Number(item.expiresAt) > 0 ? Number(item.expiresAt) : 0,
      pwSalt, pwHash, pwPlain, url: target.normalized,
      maxVisits: parseMaxVisits(item.maxVisits) || 0,
      autoDelete: item.autoDelete === true,
    });
    await env.LINKS.put(key, target.normalized, { metadata });
    await writeHashIndex(env, target.normalized, key);
    const clicks = Math.floor(Number(item.clicks));
    if (Number.isFinite(clicks) && clicks > 0) await env.LINKS.put("SYS_STATS_" + key, String(clicks));
    __goneKeys.delete(key);
    imported++;
  }
  invalidateAdminListCache();
  return jsonResponse({ success: true, imported, skipped });
}

async function checkLinkKeys(cfg, env, keys) {
  const results = {};
  let ptr = 0;
  async function worker() {
    while (ptr < keys.length) {
      const key = keys[ptr++];
      if (typeof key !== "string" || !KEY_PATTERN.test(key)) continue;
      const rec = await env.LINKS.getWithMetadata(key);
      if (!rec.value) { results[key] = 0; continue; }
      let status = 0;
      try {
        const u = new URL(rec.value);
        if ((u.protocol !== "http:" && u.protocol !== "https:") || (!cfg.allowPrivateTargets && isPrivateHost(u.hostname))) {
          status = -1;
        } else {
          const ctrl = new AbortController();
          const timer = setTimeout(() => ctrl.abort(), 6000);
          try {
            let resp = await fetch(rec.value, { method: "HEAD", redirect: "follow", signal: ctrl.signal,
              headers: { "User-Agent": "Mozilla/5.0 (compatible; URLShortlinkChecker/1.0)" } });
            if (resp.status === 405 || resp.status === 501) {
              resp = await fetch(rec.value, { method: "GET", redirect: "follow", signal: ctrl.signal,
                headers: { "User-Agent": "Mozilla/5.0 (compatible; URLShortlinkChecker/1.0)", "Range": "bytes=0-0" } });
            }
            status = resp.status;
            try { await resp.body?.cancel(); } catch {}
          } finally { clearTimeout(timer); }
        }
      } catch { status = 0; }
      results[key] = status;
      const f = readMetaFields(rec.metadata);
      const dead = status === 0 || status >= 400;
      const metadata = makeMetadata({
        createdAt: f.createdAt, expiresAt: f.expiresAt, pwSalt: f.pwSalt, pwHash: f.pwHash,
        pwPlain: f.pwPlain, url: rec.value, maxVisits: f.maxVisits, autoDelete: f.autoDelete,
        deadStatus: dead ? (status || 599) : 0, deadAt: Date.now(),
      });
      try { await env.LINKS.put(key, rec.value, { metadata }); } catch {}
    }
  }
  await Promise.all(Array.from({ length: Math.min(8, keys.length) }, () => worker()));
  invalidateAdminListCache();
  return results;
}

async function handleAdminCheckLinks(cfg, env, request) {
  let body;
  try { body = await readJsonBody(request); } catch (e) { return bodyErrorResponse(e); }
  const keys = isPlainObject(body) && Array.isArray(body.keys) ? body.keys.slice(0, 100) : null;
  if (!keys || !keys.length) return jsonError("没有要检测的链接", 400);
  const results = await checkLinkKeys(cfg, env, keys);
  return jsonResponse({ success: true, results });
}

async function handleAdminEdit(cfg, env, request, oldKey) {
  if (!KEY_PATTERN.test(oldKey)) return jsonError("Bad Request", 400);
  let body;
  try { body = await readJsonBody(request); } catch (e) { return bodyErrorResponse(e); }
  if (!isPlainObject(body)) return jsonError("请求格式错误", 400);
  if (typeof body.newKey !== "string" || typeof body.newUrl !== "string") {
    return jsonError("新后缀和新链接不能为空", 400);
  }
  const newKey = body.newKey.trim().replace(/^\/+|\/+$/g, "");
  if (!newKey) return jsonError("后缀不能为空", 400);
  const keyError = validateCustomKey(newKey, cfg);
  if (keyError) return jsonError(keyError.error, keyError.status);

  const passwordAction = body.passwordAction === undefined ? "keep" : body.passwordAction;
  if (!["keep", "set", "clear"].includes(passwordAction)) return jsonError("访问密码操作不正确", 400);
  if (passwordAction === "set" && (typeof body.newPassword !== "string" || !body.newPassword || body.newPassword.length > 128)) {
    return jsonError("访问密码不能为空且最长 128 位", 400);
  }
  const expiryAction = body.expiryAction === undefined ? "keep" : body.expiryAction;
  if (!["keep", "never", "days", "custom"].includes(expiryAction)) return jsonError("有效期操作不正确", 400);
  let expiresInDays = 0;
  if (expiryAction === "days") {
    expiresInDays = parseExpiryDays(body.expiresInDays);
    if (!expiresInDays) return jsonError("有效期不正确", 400);
  }
  let customExpiresAt = 0;
  if (expiryAction === "custom") {
    customExpiresAt = parseExpiresAt(body.expiresAt);
    if (!customExpiresAt) return jsonError("到期时间不正确（需为未来时间）", 400);
  }
  const editMaxVisits = body.maxVisits === undefined ? undefined : parseMaxVisits(body.maxVisits);
  if (editMaxVisits === null) return jsonError("最大访问次数不正确", 400);

  const requestHost = new URL(request.url).hostname;
  const target = validateTargetUrl(body.newUrl, cfg, requestHost);
  if (target.error) return jsonError(target.error, target.status);
  const normalizedUrl = target.normalized;

  const old = await env.LINKS.getWithMetadata(oldKey);
  if (old.value === null) return jsonError("原短链接不存在", 404);
  const oldFields = readMetaFields(old.metadata);

  if (newKey !== oldKey && (await env.LINKS.get(newKey)) !== null) {
    return jsonError("新后缀已被占用", 409);
  }

  let pwSalt = oldFields.pwSalt;
  let pwHash = oldFields.pwHash;
  let pwPlain = oldFields.pwPlain;
  if (passwordAction === "clear") { pwSalt = ""; pwHash = ""; pwPlain = ""; }
  if (passwordAction === "set") {
    ({ pwSalt, pwHash } = await hashLinkPassword(body.newPassword));
    pwPlain = body.newPassword;
  }

  let expiresAt = oldFields.expiresAt;
  if (expiryAction === "never") expiresAt = 0;
  if (expiryAction === "days") expiresAt = Date.now() + expiresInDays * 86400000;
  if (expiryAction === "custom") expiresAt = customExpiresAt;
  const maxVisits = editMaxVisits === undefined ? oldFields.maxVisits : editMaxVisits;
  const autoDelete = body.autoDelete === undefined ? oldFields.autoDelete : body.autoDelete === true;
  const urlChanged = normalizedUrl !== old.value;

  await removeHashIndex(env, old.value, oldKey);
  const metadata = makeMetadata({
    createdAt: oldFields.createdAt, expiresAt, pwSalt, pwHash, pwPlain, url: normalizedUrl,
    maxVisits, autoDelete,
    deadStatus: urlChanged ? 0 : oldFields.deadStatus, deadAt: oldFields.deadAt,
  });
  await env.LINKS.put(newKey, normalizedUrl, { metadata });
  await writeHashIndex(env, normalizedUrl, newKey);
  if (newKey !== oldKey) {
    const stats = await env.LINKS.get("SYS_STATS_" + oldKey);
    if (stats !== null) await env.LINKS.put("SYS_STATS_" + newKey, stats);
    await env.LINKS.delete("SYS_STATS_" + oldKey);
    await env.LINKS.delete(oldKey);
    __goneKeys.set(oldKey, Date.now());
  }
  __goneKeys.delete(newKey);
  invalidateAdminListCache();
  return jsonResponse({ success: true, key: "/" + newKey, expiresAt, hasPassword: !!(pwSalt && pwHash) });
}

function mergeQueryAndRedirect(target, incomingUrl) {
  let location;
  try { location = new URL(target); } catch { return null; }
  const incomingKeys = new Set(incomingUrl.searchParams.keys());
  for (const k of incomingKeys) location.searchParams.delete(k);
  for (const [k, v] of incomingUrl.searchParams) location.searchParams.append(k, v);
  return new Response(null, {
    status: 302,
    headers: { ...SECURITY_HEADERS, "Location": location.toString(), "cache-control": "no-store" },
  });
}

function passwordPage(pathWithQuery, errorMessage) {
  const errorHtml = errorMessage ? `<div class="error">${escapeHtmlText(errorMessage)}</div>` : "";
  const resp = htmlMessagePage("需要访问密码", `
<p>这个短链接设置了访问密码，请输入后打开。</p>
<form method="POST" action="${escapeHtmlText(pathWithQuery)}">
<input type="password" name="password" placeholder="请输入访问密码" autocomplete="off" autofocus required />
${errorHtml}
<button class="btn" type="submit" style="width:100%;">打开链接</button>
</form>`, 401);
  // 密码提交后要 302 跳到外部目标网址，form-action 'self' 会把重定向链拦下导致点击无反应
  const relaxed = new Response(resp.body, resp);
  relaxed.headers.set("Content-Security-Policy",
    SECURITY_HEADERS["Content-Security-Policy"].replace("form-action 'self'", "form-action 'self' https: http:"));
  return relaxed;
}

const UNLOCK_TTL_MS = 7 * 86400000;
async function makeUnlockCookie(cfg, key, fields) {
  const exp = Math.min(Date.now() + UNLOCK_TTL_MS, fields.expiresAt || Infinity);
  const payload = "v1." + exp;
  const sig = base64UrlEncode(await hmacSha256(cfg.sessionSecret, "unlock:" + key + ":" + fields.pwHash + ":" + payload));
  const maxAge = Math.max(60, Math.floor((exp - Date.now()) / 1000));
  return "unlock_" + key + "=" + payload + "." + sig + "; Max-Age=" + maxAge
    + "; Path=/" + key + "; Secure; HttpOnly; SameSite=Lax";
}
async function hasUnlockCookie(cfg, request, key, fields) {
  const token = getCookie(request, "unlock_" + key);
  if (!token || !cfg.sessionSecret) return false;
  const parts = token.split(".");
  if (parts.length !== 3 || parts[0] !== "v1") return false;
  const exp = Number(parts[1]);
  if (!Number.isFinite(exp) || exp <= Date.now()) return false;
  try {
    const expected = await hmacSha256(cfg.sessionSecret, "unlock:" + key + ":" + fields.pwHash + ":v1." + parts[1]);
    return timingSafeEqual(expected, base64UrlDecode(parts[2]));
  } catch { return false; }
}

// 返回 false 表示已达最大访问次数（不计数、不跳转）
async function consumeVisit(env, ctx, key, fields) {
  if (!fields.maxVisits) { recordClick(env, ctx, key); return true; }
  const cur = (parseInt((await env.LINKS.get("SYS_STATS_" + key)) || "0", 10) || 0)
    + (__pendingClicks.get(key) || 0);
  if (cur >= fields.maxVisits) return false;
  const pending = __pendingClicks.get(key) || 0;
  if (pending) { __pendingClicks.delete(key); __pendingClickTotal -= pending; }
  try { await env.LINKS.put("SYS_STATS_" + key, String(cur + 1)); } catch {}
  try {
    if (env.CLICKS && typeof env.CLICKS.writeDataPoint === "function") {
      env.CLICKS.writeDataPoint({ blobs: [key], doubles: [1], indexes: [key] });
    }
  } catch {}
  return true;
}
function maxVisitsPage() {
  return htmlMessagePage("访问次数已达上限", `<p>这个短链接的访问次数已达上限。</p><a class="btn" href="/">回到首页</a>`, 410);
}

async function handleRedirect(cfg, env, ctx, request, url, key) {
  if (cfg.suffixBlacklist.has(key.toLowerCase())) {
    return htmlMessagePage("链接已封禁", `<p>这个后缀已被封禁。</p><a class="btn" href="/">回到首页</a>`, 410);
  }
  if (!["GET", "HEAD", "POST"].includes(request.method)) {
    return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD, POST" });
  }
  const record = await env.LINKS.getWithMetadata(key);
  if (!record.value) {
    return htmlMessagePage("短链不存在", `<p>这个短链接不存在，可能已被删除。</p><a class="btn" href="/">回到首页</a>`, 404);
  }
  const fields = readMetaFields(record.metadata);
  if (fields.expiresAt && fields.expiresAt <= Date.now()) {
    if (fields.autoDelete) {
      await deleteLinkCore(env, key);
      invalidateAdminListCache();
      return htmlMessagePage("链接已过期", `<p>这个短链接已过期并已自动删除。</p><a class="btn" href="/">回到首页</a>`, 410);
    }
    return htmlMessagePage("链接已过期", `<p>这个短链接已过期。</p><a class="btn" href="/">回到首页</a>`, 410);
  }

  if (fields.hasPassword) {
    if (request.method === "GET" || request.method === "HEAD") {
      if (await hasUnlockCookie(cfg, request, key, fields)) {
        const resp = mergeQueryAndRedirect(record.value, url);
        if (!resp) return htmlMessagePage("链接无效", `<p>这个短链接指向的地址无效。</p><a class="btn" href="/">回到首页</a>`, 502);
        if (request.method === "GET" && !(await consumeVisit(env, ctx, key, fields))) return maxVisitsPage();
        return resp;
      }
      if (request.method === "HEAD") {
        return new Response(null, { status: 401, headers: { ...SECURITY_HEADERS, "cache-control": "no-store" } });
      }
      return passwordPage(url.pathname + url.search, "");
    }
    // POST：校验访问密码
    const rateKey = "linkpw:" + getClientIp(request) + ":" + key;
    const lock = checkRateLock(rateKey);
    if (!lock.allowed) {
      return passwordPage(url.pathname + url.search, "尝试过于频繁，请 " + lock.retryAfter + " 秒后再试");
    }
    let password = "";
    try {
      const form = await request.formData();
      password = String(form.get("password") || "");
    } catch { /* 表单解析失败按空密码处理 */ }
    if (!(await verifyLinkPassword(password, fields))) {
      recordRateFailure(rateKey, LINK_PASSWORD_WINDOW_MS, LINK_PASSWORD_MAX_FAILURES, LINK_PASSWORD_LOCKOUT_MS);
      return passwordPage(url.pathname + url.search, "密码不正确");
    }
    clearRateLimit(rateKey);
    const resp = mergeQueryAndRedirect(record.value, url);
    if (!resp) return htmlMessagePage("链接无效", `<p>这个短链接指向的地址无效。</p><a class="btn" href="/">回到首页</a>`, 502);
    if (!(await consumeVisit(env, ctx, key, fields))) return maxVisitsPage();
    resp.headers.set("Set-Cookie", await makeUnlockCookie(cfg, key, fields));
    return resp;
  }

  if (request.method === "POST") {
    return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD" });
  }
  const resp = mergeQueryAndRedirect(record.value, url);
  if (!resp) return htmlMessagePage("链接无效", `<p>这个短链接指向的地址无效。</p><a class="btn" href="/">回到首页</a>`, 502);
  if (request.method === "GET" && !(await consumeVisit(env, ctx, key, fields))) return maxVisitsPage();
  return resp;
}

// ==================== 路由 ====================
async function handleRequest(request, env, ctx) {
  const cfg = buildConfig(env);
  const url = new URL(request.url);
  const pathname = url.pathname;

  if (__pendingClickTotal > 0 && Date.now() - __pendingClickSince >= 60000 && ctx) {
    ctx.waitUntil(flushClicks(env));
  }

  if (pathname === "/robots.txt") {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD" });
    }
    const robots = `# As a condition of accessing this website, you agree to abide by the following
# content signals:
# (a)  "search" - whether a service may include the site's content in search results;
# (b)  "ai-input" - whether a service may use the site's content as input to an AI service;
# (c)  "ai-train" - whether a service may use the site's content to train or improve AI models;
# (d)  "use" - the permitted use of the site's content.

User-agent: *
Content-Signal: search=no,ai-input=no,ai-train=no,use=reference
Disallow: /

User-agent: Amazonbot
Disallow: /

User-agent: Applebot-Extended
Disallow: /

User-agent: Bytespider
Disallow: /

User-agent: CCBot
Disallow: /

User-agent: ClaudeBot
Disallow: /

User-agent: Claude-SearchBot
Disallow: /

User-agent: CloudflareBrowserRenderingCrawler
Disallow: /

User-agent: Google-Extended
Disallow: /

User-agent: GPTBot
Disallow: /

User-agent: meta-externalagent
Disallow: /
`;
    return new Response(request.method === "HEAD" ? null : robots, {
      headers: { ...SECURITY_HEADERS, "content-type": "text/plain; charset=utf-8", "cache-control": "public, max-age=300" },
    });
  }

  if (cfg.blockAiCrawlers && isAiCrawler(request)) {
    return new Response("Forbidden", { status: 403, headers: SECURITY_HEADERS });
  }

  if (pathname === "/favicon.svg" || pathname === "/favicon.ico") {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD" });
    }
    return new Response(request.method === "HEAD" ? null : FAVICON_SVG, {
      headers: { ...SECURITY_HEADERS, "content-type": "image/svg+xml", "cache-control": "public, max-age=86400" },
    });
  }

  if (pathname === "/assets/qrcode-1.4.4.js") {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD" });
    }
    return new Response(request.method === "HEAD" ? null : QR_LIB_JS, {
      headers: { ...SECURITY_HEADERS, "content-type": "application/javascript;charset=UTF-8", "cache-control": "public, max-age=31536000, immutable" },
    });
  }

  // 后台页面
  if (pathname === cfg.adminBase || pathname === cfg.adminBase + "/") {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD" });
    }
    return serveHtml(request, htmlAdmin, "private, max-age=0, must-revalidate");
  }

  // 后台 API
  if (pathname.startsWith(cfg.adminApiBase + "/")) {
    const action = pathname.slice(cfg.adminApiBase.length + 1);

    if (action === "login") {
      if (request.method !== "POST") return jsonError("Method Not Allowed", 405, { "Allow": "POST" });
      if (!sameOrigin(request)) return jsonError("Forbidden", 403);
      if (!cfg.adminPass) return jsonError("服务未配置 ADMIN_PASS", 500);
      const rateKey = "login:" + getClientIp(request);
      const lock = checkRateLock(rateKey);
      if (!lock.allowed) {
        return jsonError("登录尝试过于频繁，请稍后再试", 429, { "Retry-After": String(lock.retryAfter) });
      }
      let body;
      try { body = await readJsonBody(request); } catch (e) { return bodyErrorResponse(e); }
      const pwd = isPlainObject(body) && typeof body.password === "string" ? body.password.trim() : "";
      const passwordOk = !!pwd && pwd.length <= 512 && constantTimeStringEqual(pwd, cfg.adminPass);
      if (!passwordOk) {
        recordRateFailure(rateKey, ADMIN_LOGIN_WINDOW_MS, ADMIN_LOGIN_MAX_FAILURES, ADMIN_LOGIN_LOCKOUT_MS);
        return jsonError("密码错误", 401);
      }
      clearRateLimit(rateKey);
      const created = await createAdminSession(cfg);
      return jsonResponse(
        { success: true, expiresIn: ADMIN_SESSION_TTL_MS, expiresAt: created.exp },
        200, { "Set-Cookie": sessionCookie(created.token), "X-Session-Expires-At": String(created.exp) }
      );
    }

    if (action === "logout") {
      if (request.method !== "POST") return jsonError("Method Not Allowed", 405, { "Allow": "POST" });
      if (!sameOrigin(request)) return jsonError("Forbidden", 403);
      const session = await verifyAdminSession(cfg, env, request);
      if (session) {
        __revokedNonces.set(session.nonce, session.exp);
        const ttl = Math.max(60, Math.ceil((session.exp - Date.now()) / 1000));
        try { await env.LINKS.put("SYS_REVOKED_" + session.nonce, "1", { expirationTtl: ttl }); } catch { /* 忽略 */ }
      }
      return jsonResponse({ success: true }, 200, { "Set-Cookie": clearSessionCookie() });
    }

    const session = await verifyAdminSession(cfg, env, request);
    if (!session) return jsonError("Unauthorized", 401);

    if (action === "session") {
      if (request.method !== "GET") return jsonError("Method Not Allowed", 405, { "Allow": "GET" });
      const renewed = await renewSession(cfg, session);
      return jsonResponse(
        { success: true, expiresAt: renewed.exp, version: WORKER_VERSION }, 200, renewed.headers);
    }

    if (action === "all") {
      if (request.method !== "GET") return jsonError("Method Not Allowed", 405, { "Allow": "GET" });
      return withRenewedSession(cfg, session, await handleAdminList(cfg, env, request, url));
    }

    if (action === "export") {
      if (request.method !== "GET") return jsonError("Method Not Allowed", 405, { "Allow": "GET" });
      return withRenewedSession(cfg, session, await handleAdminExport(cfg, env));
    }

    if (action === "import" || action === "batch-delete" || action === "check-links") {
      if (request.method !== "POST") return jsonError("Method Not Allowed", 405, { "Allow": "POST" });
      if (!sameOrigin(request)) return jsonError("Forbidden", 403);
      const limit = consumeRateLimit("mutation:" + getClientIp(request), ADMIN_MUTATION_WINDOW_MS, ADMIN_MUTATION_MAX_REQUESTS);
      if (!limit.allowed) return jsonError("请求过于频繁", 429, { "Retry-After": String(limit.retryAfter) });
      const handler = action === "import" ? handleAdminImport
        : action === "batch-delete" ? handleAdminBatchDelete : handleAdminCheckLinks;
      return withRenewedSession(cfg, session, await handler(cfg, env, request));
    }

    if (action.startsWith("delete/") || action.startsWith("edit/")) {
      const isDelete = action.startsWith("delete/");
      if (!sameOrigin(request)) return jsonError("Forbidden", 403);
      if (isDelete && request.method !== "POST" && request.method !== "DELETE") {
        return jsonError("Method Not Allowed", 405, { "Allow": "POST, DELETE" });
      }
      if (!isDelete && request.method !== "POST") {
        return jsonError("Method Not Allowed", 405, { "Allow": "POST" });
      }
      const limit = consumeRateLimit("mutation:" + getClientIp(request), ADMIN_MUTATION_WINDOW_MS, ADMIN_MUTATION_MAX_REQUESTS);
      if (!limit.allowed) {
        return jsonError("请求过于频繁", 429, { "Retry-After": String(limit.retryAfter) });
      }
      let key;
      try { key = decodeURIComponent(action.slice(isDelete ? 7 : 5)); } catch {
        return jsonError("Bad Request", 400);
      }
      return withRenewedSession(cfg, session, isDelete
        ? await handleAdminDelete(cfg, env, request, key)
        : await handleAdminEdit(cfg, env, request, key));
    }

    return jsonError("Not Found", 404);
  }

  // 前端配置（兼容旧版前端；新版首页已内联配置，不再调用）
  if (pathname === "/api/get-ui-config") {
    if (request.method !== "GET") return jsonError("Method Not Allowed", 405, { "Allow": "GET" });
    return jsonResponse({
      captchaEnabled: cfg.captchaEnabled ? "true" : "false",
      siteKey: cfg.turnstileSiteKey,
      version: WORKER_VERSION,
    });
  }

  // 首页 / 生成
  if (pathname === "/") {
    if (request.method === "OPTIONS") {
      if (!sameOrigin(request)) return jsonError("Forbidden", 403);
      return new Response(null, {
        status: 204,
        headers: {
          ...SECURITY_HEADERS,
          "Access-Control-Allow-Origin": new URL(request.url).origin,
          "Access-Control-Allow-Methods": "POST, OPTIONS",
          "Access-Control-Allow-Headers": "Content-Type",
          "Access-Control-Max-Age": "600",
          "Vary": "Origin",
        },
      });
    }
    if (request.method === "GET" || request.method === "HEAD") {
      return serveHtml(request, renderIndexHtml(cfg), "no-store");
    }
    if (request.method === "POST") return handleCreate(cfg, env, request);
    return jsonError("Method Not Allowed", 405, { "Allow": "GET, HEAD, POST, OPTIONS" });
  }

  // 短链跳转：只认单段路径（允许尾随斜杠）
  const segmentMatch = pathname.match(/^\/([^/]+)\/?$/);
  if (!segmentMatch) {
    return htmlMessagePage("页面不存在", `<p>这个页面不存在。</p><a class="btn" href="/">回到首页</a>`, 404);
  }
  let key;
  try { key = decodeURIComponent(segmentMatch[1]); } catch {
    return htmlMessagePage("短链不存在", `<p>这个短链接不存在。</p><a class="btn" href="/">回到首页</a>`, 404);
  }
  if (reservedShortKey(key, cfg)) {
    return htmlMessagePage("页面不存在", `<p>这个页面不存在。</p><a class="btn" href="/">回到首页</a>`, 404);
  }
  return handleRedirect(cfg, env, ctx, request, url, key);
}

export default {
  // Cron Trigger（每天一次）：自动检测全部链接的死链状态，写回元数据徽标
  async scheduled(event, env, ctx) {
    const cfg = buildConfig(env);
    const items = await buildAdminIndex(env);
    const keys = items.map((it) => it.name).slice(0, 500);
    if (keys.length) await checkLinkKeys(cfg, env, keys);
  },
  async fetch(request, env, ctx) {
    try {
      return await handleRequest(request, env, ctx);
    } catch (e) {
      console.error("unhandled error:", e && e.stack ? e.stack : e);
      return jsonError("服务器内部错误", 500);
    }
  },
};
