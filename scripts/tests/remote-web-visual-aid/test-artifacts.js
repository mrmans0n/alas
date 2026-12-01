const assert = require("node:assert/strict");

require("../../../Alas/Resources/RemoteWeb/artifacts.js");
const A = globalThis.RemoteArtifacts;

// An artifact row as the gateway sends it: `text` is the fallback, `json` an encoded ACPArtifactReference.
const referenceJSON = (extra = {}) => JSON.stringify({
  id: "6F0C2D4E-8B1A-4C3D-9E5F-1A2B3C4D5E6F", path: "reports/summary.html", version: 3, title: "Summary",
  kind: "html", byteSize: 12_345, publishedAt: 786_000_000, toolCallId: "call-1", ...extra,
});
const row = { stableId: "m1", index: 4, kind: "artifact", text: "Artifact: Summary (v3)", json: referenceJSON() };

assert.equal(A.CAPABILITY, "host.artifacts.v1");

// The card names the title, the kind and the Version.
{
  const reference = A.parseReference(row.json);
  assert.deepEqual(reference, {
    id: "6F0C2D4E-8B1A-4C3D-9E5F-1A2B3C4D5E6F", path: "reports/summary.html", version: 3, title: "Summary",
    kind: "html", byteSize: 12_345,
  });
  assert.deepEqual(A.cardView(reference, true), { title: "Summary", detail: "HTML · v3 · 12 KB", openable: true });
  assert.deepEqual(A.cardView(reference, false), { title: "Summary", detail: "HTML · v3 · 12 KB", openable: false });
  for (const [kind, name] of [["markdown", "Markdown"], ["image", "Image"], ["other", "File"], ["pdf", "File"]]) {
    assert.equal(A.detailText(A.parseReference(referenceJSON({ kind, byteSize: 1 }))), `${name} · v3 · 1 byte`, kind);
  }
  assert.equal(A.detailText(A.parseReference(referenceJSON({ byteSize: undefined }))), "HTML · v3");
}

// A malformed row has no card; renderMessage shows its fallback text.
for (const json of ["", "not json", "null", referenceJSON({ version: "3" }), referenceJSON({ title: null }),
  referenceJSON({ path: 1 }), referenceJSON({ id: "</script>" })]) {
  assert.equal(A.parseReference(json), null, json);
}

assert.equal(A.formatSize(999), "999 bytes");
assert.equal(A.formatSize(1_500), "2 KB");
assert.equal(A.formatSize(4_194_304), "4.2 MB");
assert.equal(A.formatSize(10_485_760), "10.5 MB");

// Opening: nothing goes out without the capability; with it the request names the session, path and Version.
const reader = (capable) => {
  const sent = [], shown = [];
  const r = A.createReader({ send: (m) => sent.push(m), canOpen: () => capable.value, show: (v) => shown.push(v) });
  return { r, sent, shown };
};
const reference = A.parseReference(row.json);
{
  const capable = { value: false };
  const { r, sent, shown } = reader(capable);
  assert.equal(r.open(reference, "peer/s1", "card"), false);
  assert.deepEqual(sent, [], "a host without host.artifacts.v1 gets no request");
  assert.deepEqual(shown, [], "and no viewer opens");
  capable.value = true;
  assert.equal(r.open(reference, null, "card"), false, "no session, no request");
  assert.equal(r.open(reference, "peer/s1", "card"), true);
  assert.deepEqual(sent, [{ type: "readArtifact", sessionId: "peer/s1", path: "reports/summary.html", version: 3 }]);
  assert.deepEqual(shown, [{ state: "loading", reference, opener: "card" }]);
}

// Answers: contents for the open Version; anything else is dropped.
{
  const { r, shown } = reader({ value: true });
  r.open(reference, "peer/s1", "card");
  shown.length = 0;
  const answer = { type: "artifactContents", sessionId: "peer/s1", path: "reports/summary.html", version: 3, kind: "html", data: "PHA+aGk8L3A+" };
  assert.equal(r.receive({ ...answer, version: 2 }), true, "an artifact answer is consumed");
  assert.equal(r.receive({ ...answer, sessionId: "peer/s2" }), true);
  assert.deepEqual(shown, [], "another Version or session never reaches the viewer");
  assert.equal(r.receive({ type: "transcriptImage", sessionId: "peer/s1", path: "reports/summary.html" }), false);
  r.receive(answer);
  assert.deepEqual(shown, [{ state: "contents", reference, sessionId: "peer/s1", kind: "html", data: "PHA+aGk8L3A+" }]);
  r.receive(answer);
  assert.equal(shown.length, 1, "one answer per open");
  assert.equal(A.decodeText(A.decodeBase64(answer.data)), "<p>hi</p>");
}

// Unavailable: tooLarge says to open it on the Mac.
{
  const { r, shown } = reader({ value: true });
  r.open(reference, "peer/s1", "card");
  r.receive({ type: "artifactUnavailable", sessionId: "peer/s1", path: "reports/summary.html", version: 3, reason: "tooLarge", byteSize: 10_485_760 });
  assert.deepEqual(shown.at(-1), { state: "unavailable", reference, text: "This artifact is too large to open here (10.5 MB). Open it on the Mac." });
  assert.equal(A.unavailableText("notFound"), "This artifact is no longer available.");
  assert.equal(A.unavailableText("unreadable"), "Couldn't read this artifact.");
  assert.equal(A.unavailableText("somethingNew"), "Couldn't read this artifact.");
  assert.equal(A.unavailableText("tooLarge"), "This artifact is too large to open here. Open it on the Mac.");
}

// A closed viewer ignores the late answer.
{
  const { r, shown } = reader({ value: true });
  r.open(reference, "peer/s1", "card");
  r.close();
  r.receive({ type: "artifactUnavailable", sessionId: "peer/s1", path: "reports/summary.html", version: 3, reason: "notFound" });
  assert.equal(shown.length, 1);
}

// A reconnect resends the read the dropped socket lost, once; with nothing pending it sends nothing.
{
  const { r, sent, shown } = reader({ value: true });
  r.reconnected();
  assert.deepEqual(sent, [], "nothing pending, nothing resent");
  r.open(reference, "peer/s1", "card");
  const request = { type: "readArtifact", sessionId: "peer/s1", path: "reports/summary.html", version: 3 };
  r.reconnected();
  assert.deepEqual(sent, [request, request], "the pending read goes out again, once per reconnect");
  r.receive({ type: "artifactContents", sessionId: "peer/s1", path: "reports/summary.html", version: 3, kind: "html", data: "PHA+aGk8L3A+" });
  assert.equal(shown.at(-1).state, "contents");
  r.receive({ type: "artifactContents", sessionId: "peer/s1", path: "reports/summary.html", version: 3, kind: "html", data: "PHA+aGk8L3A+" });
  assert.equal(shown.length, 2, "the answer to the first send, arriving late, is dropped");
  r.reconnected();
  assert.equal(sent.length, 2, "an answered read is not resent");
  // A closed viewer has nothing to resend.
  r.open(reference, "peer/s1", "card");
  r.close();
  r.reconnected();
  assert.equal(sent.length, 3);
}

// Leaving the host closes the viewer and drops the read: the old host's answer and a later reconnect do nothing.
{
  const { r, sent, shown } = reader({ value: true });
  r.open(reference, "peer/s1", "card");
  r.reset();
  assert.deepEqual(shown.at(-1), { state: "closed" });
  r.receive({ type: "artifactUnavailable", sessionId: "peer/s1", path: "reports/summary.html", version: 3, reason: "notFound" });
  r.reconnected();
  assert.equal(shown.length, 2, "no answer reaches a viewer that closed");
  assert.equal(sent.length, 1, "nothing is resent to the new host");
}

// A file that does not draw opens with its title and size and sends no request; its bytes are never fetched.
{
  const file = A.parseReference(referenceJSON({ kind: "other", path: "data.bin", byteSize: 2_000_000 }));
  const { r, sent, shown } = reader({ value: true });
  assert.equal(r.open(file, "peer/s1", "card"), true);
  assert.deepEqual(sent, [], "no readArtifact for a kind that does not draw");
  assert.deepEqual(shown, [{ state: "file", reference: file, opener: "card" }]);
  assert.equal(A.formatSize(file.byteSize), "2 MB");
  r.receive({ type: "artifactContents", sessionId: "peer/s1", path: "data.bin", version: 3, kind: "other", data: "AAAA" });
  assert.equal(shown.length, 1, "nothing was pending");
  const off = reader({ value: false });
  assert.equal(off.r.open(file, "peer/s1", "card"), false, "without the capability it does not open either");
  assert.deepEqual(off.shown, []);
  assert.deepEqual(["html", "markdown", "image", "other"].map(A.rendersBytes), [true, true, true, false]);
}

// Bytes the host labels with a kind that does not draw reach the viewer as a file, undecoded.
{
  const { r, shown } = reader({ value: true });
  r.open(reference, "peer/s1", "card");
  r.receive({ type: "artifactContents", sessionId: "peer/s1", path: "reports/summary.html", version: 3, kind: "other", data: "not base64!" });
  assert.deepEqual(shown.at(-1), { state: "file", reference });
}

assert.equal(A.imageType("a/b.SVG"), "image/svg+xml");
assert.equal(A.imageType("a/b.png"), "");

console.log("artifacts tests passed");
