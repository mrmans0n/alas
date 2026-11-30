const assert = require("node:assert/strict");
const test = require("node:test");
const { isLoopback, parseTarget } = require("./target");

test("a bare host gets http and Alas's port; a URL is taken as given", () => {
  assert.deepEqual(parseTarget(" nacho.local "), { origin: "http://nacho.local:8765", url: "http://nacho.local:8765/" });
  assert.equal(parseTarget("100.64.1.5:9000").origin, "http://100.64.1.5:9000");
  assert.equal(parseTarget("[::1]").origin, "http://[::1]:8765");
  assert.equal(parseTarget("[::1]:9000").origin, "http://[::1]:9000");
  assert.equal(parseTarget("http://proxy.lan").origin, "http://proxy.lan");
  assert.equal(parseTarget("https://box.tail1.ts.net/").origin, "https://box.tail1.ts.net");
});

test("a pairing link loads as is, so the page pairs from it", () => {
  const link = "http://127.0.0.1:8765/?code=ABC&hosts=http://10.0.0.2:8765";
  assert.deepEqual(parseTarget(link), { origin: "http://127.0.0.1:8765", url: link });
});

test("anything else is refused", () => {
  for (const text of ["", "   ", "ftp://host", "file:///etc/passwd", "http://user:pw@host", "http://"]) {
    assert.equal(parseTarget(text), null, text);
  }
});

test("loopback origins are already secure", () => {
  assert.ok(isLoopback("http://127.0.0.1:8765"));
  assert.ok(isLoopback("http://localhost:8765"));
  assert.ok(isLoopback("http://[::1]:8765"));
  assert.ok(!isLoopback("http://192.168.1.20:8765"));
});
