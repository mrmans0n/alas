// "host", "host:8765", "http://host:8765" or a pairing link
// (http://host:8765/?code=…) → { origin, url } to load, or null. Like the web
// client's "Add server", a bare host gets http and port 8765; a URL with a
// scheme is taken as given.
function parseTarget(text) {
  const raw = String(text || "").trim();
  if (!raw) return null;
  const hadScheme = /^[a-z][a-z0-9+.-]*:\/\//i.test(raw);
  let url;
  try { url = new URL(hadScheme ? raw : `http://${raw}`); } catch (_) { return null; }
  if (url.protocol !== "http:" && url.protocol !== "https:") return null;
  if (!url.hostname || url.username || url.password) return null;
  const authority = raw.split(/[/?#]/)[0].replace(/^\[[^\]]*\]/, "");
  if (!hadScheme && !/:\d+$/.test(authority)) url.port = "8765";
  return { origin: url.origin, url: url.searchParams.has("code") ? url.href : `${url.origin}/` };
}

function isLoopback(origin) {
  const host = new URL(origin).hostname;
  return host === "localhost" || host === "[::1]" || host.startsWith("127.");
}

module.exports = { isLoopback, parseTarget };
