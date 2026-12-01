// Pure logic for artifact cards in the web transcript: what a card says, and reading the Version it names
// from the host. app.js owns every DOM and socket effect, and draws the viewer from the views `show` gets.
(function () {
  const CAPABILITY = "host.artifacts.v1";
  const KIND_NAMES = { html: "HTML", markdown: "Markdown", image: "Image", other: "File" };
  const UUID = /^[0-9a-fA-F-]{36}$/;

  // A kind this client does not know is a file, as on the Mac.
  function kindOf(kind) {
    return Object.prototype.hasOwnProperty.call(KIND_NAMES, kind) ? kind : "other";
  }

  // The row's encoded ACPArtifactReference, or null when it is malformed (the row then shows its text).
  function parseReference(json) {
    let r;
    try { r = JSON.parse(json); } catch (_) { return null; }
    if (!r || typeof r !== "object" || typeof r.id !== "string" || !UUID.test(r.id) || typeof r.path !== "string" ||
        typeof r.title !== "string" || !Number.isInteger(r.version)) return null;
    return {
      id: r.id, path: r.path, version: r.version, title: r.title, kind: kindOf(r.kind),
      byteSize: Number.isFinite(r.byteSize) && r.byteSize >= 0 ? r.byteSize : null,
    };
  }

  // Decimal units, like the Mac's ByteCountFormatter with the file style.
  function formatSize(bytes) {
    if (!Number.isFinite(bytes) || bytes < 0) return "";
    if (bytes < 1000) return bytes === 1 ? "1 byte" : bytes + " bytes";
    if (bytes < 1e6) return Math.round(bytes / 1e3) + " KB";
    if (bytes < 1e9) return +(bytes / 1e6).toFixed(1) + " MB";
    return +(bytes / 1e9).toFixed(2) + " GB";
  }

  // "HTML · v3 · 12 KB", the card's second line on every client.
  function detailText(reference) {
    return [KIND_NAMES[reference.kind], "v" + reference.version, formatSize(reference.byteSize)].filter(Boolean).join(" · ");
  }

  // Without the capability a card shows its title and Version and does not open.
  function cardView(reference, canOpen) {
    return { title: reference.title, detail: detailText(reference), openable: canOpen === true };
  }

  function unavailableText(reason, byteSize) {
    switch (reason) {
      case "notFound": return "This artifact is no longer available.";
      case "tooLarge": {
        const size = formatSize(byteSize);
        return "This artifact is too large to open here" + (size ? " (" + size + ")" : "") + ". Open it on the Mac.";
      }
      default: return "Couldn't read this artifact.";
    }
  }

  // JSON `Data` is base64.
  function decodeBase64(data) {
    return Uint8Array.from(atob(data), (c) => c.charCodeAt(0));
  }

  function decodeText(bytes) {
    return new TextDecoder().decode(bytes);
  }

  // An <img> sniffs raster formats from a typeless blob, but draws SVG only when the blob says it is SVG.
  function imageType(path) {
    return /\.svg$/i.test(String(path)) ? "image/svg+xml" : "";
  }

  // Only these kinds draw their bytes; any other is shown as its title and size, which the card already has.
  function rendersBytes(kind) {
    return kind === "html" || kind === "markdown" || kind === "image";
  }

  // One viewer at a time. `show` gets { state: "loading", reference, opener } when a card that draws its bytes
  // opens, then { state: "contents", reference, sessionId, kind, data } or { state: "unavailable", reference, text } for its
  // answer. A file of another kind opens as { state: "file", reference, opener } without a request.
  // { state: "closed" } means the host it came from is gone. An answer for anything but the open Version, or after
  // close, is ignored.
  function createReader({ send, canOpen, show }) {
    let pending = null;   // { sessionId, reference } while the open viewer waits for its bytes
    function matches(message) {
      return !!pending && message.sessionId === pending.sessionId &&
        message.path === pending.reference.path && message.version === pending.reference.version;
    }
    function request() {
      const { sessionId, reference } = pending;
      send({ type: "readArtifact", sessionId, path: reference.path, version: reference.version });
    }
    return {
      // True when the card opened: the host serves artifacts and, for a kind that draws, the request went out.
      open(reference, sessionId, opener) {
        if (!reference || !sessionId || canOpen() !== true) return false;
        if (!rendersBytes(reference.kind)) {
          pending = null;
          show({ state: "file", reference, opener });
          return true;
        }
        pending = { sessionId, reference };
        request();
        show({ state: "loading", reference, opener });
        return true;
      },
      // The socket to the same host came back: a request it dropped before the answer goes out again, once.
      reconnected() {
        if (pending) request();
      },
      // The active host changed or forgot this one: its answer can never come, so the viewer closes.
      reset() {
        pending = null;
        show({ state: "closed" });
      },
      receive(message) {
        if (!message || (message.type !== "artifactContents" && message.type !== "artifactUnavailable")) return false;
        if (!matches(message)) return true;
        const { sessionId, reference } = pending;
        pending = null;
        const kind = kindOf(message.kind);
        if (message.type === "artifactContents" && typeof message.data === "string") {
          // The host's kind decides; bytes of a kind that does not draw are never decoded.
          show(rendersBytes(kind) ? { state: "contents", reference, sessionId, kind, data: message.data } : { state: "file", reference });
        } else {
          show({ state: "unavailable", reference, text: unavailableText(message.type === "artifactUnavailable" ? message.reason : null, message.byteSize) });
        }
        return true;
      },
      close() { pending = null; },
    };
  }

  globalThis.RemoteArtifacts = {
    CAPABILITY, KIND_NAMES, kindOf, parseReference, formatSize, detailText, cardView, unavailableText,
    decodeBase64, decodeText, imageType, rendersBytes, createReader,
  };
})();
