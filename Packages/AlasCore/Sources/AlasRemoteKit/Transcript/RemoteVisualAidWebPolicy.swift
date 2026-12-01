import Foundation

/// The sandbox a visual aid runs in: what the scheme handler serves, what may
/// load, and how agent HTML becomes a document. Pure, so it is testable without
/// a web view. Agent pages get inline scripts and https CDN loads, which the
/// plugin sandbox forbids, because they hold nothing but the agent's own HTML.
public enum RemoteVisualAidWebPolicy: Sendable {
    public static let scheme = "alas-visual"
    public static let contentRuleListIdentifier = "alas-visual-aid-v1"
    public static let bridgeWorldName = "alas-visual-bridge"
    public static let bridgeHandlerName = "alasVisual"
    public static let minCardHeight: Double = 120
    public static let maxCardHeight: Double = 720
    public static let maxEmbeddedHeight: Double = 2000

    public static let contentSecurityPolicy =
        "default-src 'none'; script-src 'unsafe-inline' https:; style-src 'unsafe-inline' https:; "
        + "img-src data: blob: https:; font-src data: https:; connect-src 'none'; frame-src 'none'; "
        + "worker-src 'none'; form-action 'none'; base-uri 'none'"

    public static let contentRules = """
    [
      {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^alas-visual:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https:", "resource-type": ["script", "style-sheet", "image", "font"]}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^data:", "resource-type": ["image", "font"]}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^blob:", "resource-type": ["image"]}, "action": {"type": "ignore-previous-rules"}}
    ]
    """

    /// Swapped in once a question visual has loaded: the page keeps what it has but can no longer fetch
    /// anything, so script that sees the user's choices has no channel to send them out through.
    public static let lockedContentRules = """
    [
      {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^alas-visual:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^data:", "resource-type": ["image", "font"]}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^blob:", "resource-type": ["image"]}, "action": {"type": "ignore-previous-rules"}}
    ]
    """
    public static let lockedContentRuleListIdentifier = "alas-visual-aid-locked-v1"
    /// How long a question visual may keep loading before the network is shut regardless; agent HTML can
    /// hold `didFinish` open forever with a request that never answers.
    public static let networkLockDeadline: Duration = .seconds(10)

    /// A question visual's links stay dead until the question is answered: a click would otherwise put the
    /// page's URL, and any choice encoded in it, in front of the browser first. A dismissal sends nothing,
    /// so it must not unlock them either.
    public static func allowsExternalLinks(hasQuestion: Bool, answer: ACPVisualAid.Answer?) -> Bool {
        guard hasQuestion else { return true }
        if case .answered = answer { return true }
        return false
    }

    public static func documentURL(visualID: UUID) -> URL {
        URL(string: "\(scheme)://\(visualID.uuidString.lowercased())/")!
    }

    /// The status and headers the scheme handler answers `url` with: the document for its own URL, a 404 otherwise.
    public static func responseHeaders(for url: URL, visualID: UUID) -> (status: Int, headers: [String: String]) {
        var headers = [
            "Content-Security-Policy": contentSecurityPolicy,
            "X-DNS-Prefetch-Control": "off",
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "no-store",
        ]
        guard url.scheme == scheme,
              url.host(percentEncoded: true) == visualID.uuidString.lowercased(),
              url.user == nil, url.port == nil,
              url.query(percentEncoded: true) == nil,
              url.path(percentEncoded: true) == "/"
        else {
            headers["Content-Type"] = "text/plain; charset=utf-8"
            return (404, headers)
        }
        headers["Content-Type"] = "text/html; charset=utf-8"
        return (200, headers)
    }

    /// Only the document itself, in the main frame. Links reach the browser through the bridge instead.
    public static func allowsNavigation(to url: URL?, mainFrame: Bool, visualID: UUID) -> Bool {
        guard mainFrame, let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        components.fragment = nil
        return components.url == documentURL(visualID: visualID)
    }

    /// True when `html`, after leading whitespace and comments, opens with a doctype or `<html`.
    public static func isFullDocument(_ html: String) -> Bool {
        var rest = Substring(html)
        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.hasPrefix("<!--") else { break }
            guard let end = rest.range(of: "-->") else { return false }
            rest = rest[end.upperBound...]
        }
        let opening = rest.prefix(10).lowercased()
        return ["<!doctype", "<html"].contains { token in
            guard opening.hasPrefix(token) else { return false }
            guard let next = opening.dropFirst(token.count).first else { return true }
            return next.isWhitespace || next == ">" || next == "/"
        }
    }

    /// Fragments go inside the frame template with the CSP meta and the theme
    /// variables. Full documents are served byte for byte: the scheme handler
    /// sends the CSP as an HTTP header, and the page pushes theme variables
    /// after load.
    public static func document(
        html: String, themeVariables: [String: String], frameTemplate: String, presentation: ACPVisualAid.Presentation
    ) -> Data {
        guard isFullDocument(html) else {
            let css = themeVariables.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value);" }.joined(separator: " ")
            let head = #"<meta http-equiv="Content-Security-Policy" content="\#(contentSecurityPolicy)"><style>:root { \#(css) }</style>"#
            // Split rather than replace so the agent's HTML is never scanned for placeholders.
            let htmlClass = presentation == .embedded ? "alas-embedded" : "alas-card"
            let parts = frameTemplate
                .replacingOccurrences(of: "{{HTML_CLASS}}", with: htmlClass)
                .replacingOccurrences(of: "{{HEAD}}", with: head).components(separatedBy: "{{CONTENT}}")
            return Data((parts.first ?? "").appending(html).appending(parts.dropFirst().joined(separator: "{{CONTENT}}")).utf8)
        }
        return Data(html.utf8)
    }

    /// Runs in the page world before any page script. CSP does not cover
    /// WebRTC, so agent scripts could otherwise open peer connections and send
    /// data out; this removes every `RTC*` / `webkitRTC*` global.
    public static let pageLockdownScript = """
    (() => {
      for (const name of Object.getOwnPropertyNames(window)) {
        if (/^(webkit)?RTC/.test(name)) { try { delete window[name]; } catch (e) {} }
      }
    })();
    """

    /// JavaScript defining `alasReadableText(backgrounds, text)`: for a full document that paints an opaque
    /// background but lets its text inherit the theme's colour from the root, near-black or near-white,
    /// whichever reads better on that background, or null when the inherited colour already contrasts
    /// enough (3:1) or the background is not one opaque colour. Colours are sRGB `[r, g, b, alpha]`, 0–255
    /// and 0–1, or null; `backgrounds` go from the innermost element out (body, then root), and the first
    /// that paints anything decides. `visual-aid.js` `readableText` is the same function for the web client.
    public static let readableTextFunction = #"""
    function alasReadableText(backgrounds, text) {
      const luminance = ([r, g, b]) => {
        const linear = (c) => { c /= 255; return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4; };
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b);
      };
      const contrast = (a, b) => (Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05);
      const painted = backgrounds.find((color) => color && color[3] > 0);
      if (!painted || painted[3] < 1) return null;
      const background = luminance(painted);
      if (text && text[3] > 0 && contrast(luminance(text), background) >= 3) return null;
      return contrast(0, background) >= contrast(1, background) ? "#111111" : "#f5f5f5";
    }
    """#

    /// JavaScript defining `alasInstallReadableText(defaults)`, run where `readableTextFunction` is defined,
    /// with the document-defaults `<style>` once it is placed: a second style after it, in the same
    /// zero-specificity layer, carries `alasReadableText`'s colour for the root, so any colour rule of the
    /// document's own still wins. Computed colours keep the space they were written in (`oklch()`,
    /// `color()`), so each is painted into a 1×1 canvas and read back as sRGB. A background image or
    /// gradient paints over the colour, so a document with one keeps the inherited text. It checks once
    /// the document's styles apply and again whenever the inline style or class of the root or the body
    /// changes: a theme push arrives on the root, and an interactive page may restyle its body.
    /// `visual-aid.js` `installReadableText` is the same for the web client.
    public static let installReadableTextFunction = #"""
    function alasInstallReadableText(defaults) {
      const override = document.createElement("style");
      defaults.after(override);
      const canvas = document.createElement("canvas");
      canvas.width = canvas.height = 1;
      const context = canvas.getContext("2d", { willReadFrequently: true });
      const srgb = (value) => {
        if (!context || !value) return null;
        context.clearRect(0, 0, 1, 1);
        context.fillStyle = "transparent";
        context.fillStyle = value;
        context.fillRect(0, 0, 1, 1);
        const [r, g, b, a] = context.getImageData(0, 0, 1, 1).data;
        return [r, g, b, a / 255];
      };
      const watched = { attributes: true, attributeFilter: ["style", "class"] };
      const observer = new MutationObserver(() => check());
      let observedBody = null;
      const check = () => {
        override.textContent = "";
        const root = document.documentElement;
        const body = document.body;
        if (body && body !== observedBody) {
          observer.observe(body, watched);
          observedBody = body;
        }
        if ([body, root].some((element) => element && getComputedStyle(element).backgroundImage !== "none")) return;
        const color = alasReadableText(
          [body ? srgb(getComputedStyle(body).backgroundColor) : null, srgb(getComputedStyle(root).backgroundColor)],
          srgb(getComputedStyle(body || root).color));
        if (color) override.textContent = `@layer alas-defaults { :where(html) { color: ${color}; } }`;
      };
      document.addEventListener("DOMContentLoaded", check);
      addEventListener("load", check);
      observer.observe(document.documentElement, watched);
      if (document.readyState !== "loading") check();
    }
    """#

    /// The height a visual's surface takes for the content it reports: cards cap at `maxCardHeight` and
    /// scroll inside, embedded visuals grow with the transcript up to `maxEmbeddedHeight`.
    public static func contentHeight(forContentHeight height: Double, presentation: ACPVisualAid.Presentation) -> Double {
        let maximum = presentation == .embedded ? maxEmbeddedHeight : maxCardHeight
        return min(max(height, minCardHeight), maximum)
    }

    /// Runs in the isolated bridge world at document end. Page scripts cannot
    /// reach `webkit.messageHandlers` from their own world.
    public static let bridgeScript = """
    (() => {
      const post = (message) => window.webkit.messageHandlers.\(bridgeHandlerName).postMessage(message);
      // Whether the page can still scroll up or down under the pointer, so the app can hand a wheel
      // gesture to the transcript once nothing there has room left to scroll.
      let edgesFrame = 0;
      let lastEdges = '';
      let pointer = null;
      const blocksScrolling = (overflow) => overflow === 'hidden' || overflow === 'clip';
      // Named so tests can call it with a point. Scroll chaining moves whichever box under the point still
      // can, so the page has room when any scroll container there does, or the viewport itself. The
      // viewport scrolls per the root's overflow, or the body's when the root leaves it visible.
      globalThis.alasVisualScrollEdges = (x, y) => {
        let scrollUp = false;
        let scrollDown = false;
        const add = (box) => {
          scrollUp ||= box.scrollTop > 1;
          scrollDown ||= box.scrollTop < box.scrollHeight - box.clientHeight - 1;
        };
        const root = document.documentElement;
        const at = x === undefined ? (pointer && document.elementFromPoint(pointer[0], pointer[1])) : document.elementFromPoint(x, y);
        for (let box = at; box && box !== root && box !== document.body; box = box.parentElement) {
          const style = getComputedStyle(box);
          if (style.overflowY !== 'auto' && style.overflowY !== 'scroll') continue;
          add(box);
          // WebKit does not chain a wheel past an overscroll barrier, so nothing beyond it can move.
          if (style.overscrollBehaviorY === 'contain' || style.overscrollBehaviorY === 'none') {
            return { scrollUp, scrollDown };
          }
        }
        let overflow = getComputedStyle(root).overflowY;
        if (overflow === 'visible' && document.body) overflow = getComputedStyle(document.body).overflowY;
        if (!blocksScrolling(overflow)) add(document.scrollingElement || root);
        return { scrollUp, scrollDown };
      };
      const reportEdges = () => {
        edgesFrame = 0;
        const edges = globalThis.alasVisualScrollEdges();
        const key = JSON.stringify(edges);
        if (key === lastEdges) return;
        lastEdges = key;
        post({ scrollEdges: edges });
      };
      const scheduleEdges = () => { if (!edgesFrame) edgesFrame = requestAnimationFrame(reportEdges); };
      const reportHeight = () => {
        post({ height: Math.ceil(document.documentElement.getBoundingClientRect().height) });
        scheduleEdges();
      };
      const observer = new ResizeObserver(reportHeight);
      observer.observe(document.documentElement);
      if (document.body) observer.observe(document.body);
      addEventListener('load', reportHeight);
      // Captured so nested scroll containers, whose scroll events do not bubble, report too.
      document.addEventListener('scroll', scheduleEdges, { passive: true, capture: true });
      // The app also reports the pointer when the card moves under a still one, which fires no mousemove.
      globalThis.alasVisualPointer = (x, y) => { pointer = [x, y]; scheduleEdges(); };
      document.addEventListener('mousemove', (event) => globalThis.alasVisualPointer(event.clientX, event.clientY), { passive: true, capture: true });
      addEventListener('resize', scheduleEdges);
      // Content or style can change scrollability without resizing either observed box.
      new MutationObserver(scheduleEdges).observe(document.documentElement, { subtree: true, childList: true, attributes: true, characterData: true });
      // Named so tests can drive it with a fake event.
      globalThis.alasVisualHandleClick = (event) => {
        if (!event.isTrusted || !(event.target instanceof Element)) return;
        // A choice is picked first, even when its element is or sits inside a link.
        const choice = event.target.closest('[data-choice]');
        if (choice) {
          // Never truncate: a longer value must not turn into a valid id.
          const value = String(choice.getAttribute('data-choice'));
          if (value.length <= 64) post({ choice: value });
        }
        const link = event.target.closest('a[href]');
        if (!link) return;
        // Same-document anchors keep their default navigation.
        if ((link.getAttribute('href') || '').startsWith('#')) return;
        event.preventDefault();
        post({ open: link.href });
      };
      document.addEventListener('click', (event) => globalThis.alasVisualHandleClick(event), true);
      globalThis.alasVisualSelect = (ids) => {
        for (const element of document.querySelectorAll('[data-choice]')) {
          element.classList.toggle('selected', ids.includes(element.getAttribute('data-choice')));
        }
      };
      globalThis.alasVisualTheme = (variables) => {
        for (const [name, value] of Object.entries(variables)) {
          document.documentElement.style.setProperty(name, value);
        }
      };
    })();
    """
}

/// How a viewer's response to a visual aid's question becomes an answer, shared by the Mac and the phone.
public enum RemoteVisualAidAnswer: Sendable {
    public static let noteMaxLength = 2000

    /// The answer a viewer's response to a visual aid's question stands for,
    /// or nil when it does not fit the question: choices in question order,
    /// the note trimmed like the phone trims it.
    public static func answer(
        to question: ACPVisualAid.Question,
        action: String,
        selectedOptionIds: [String],
        note: String?,
        at date: Date = Date()
    ) -> ACPVisualAid.Answer? {
        switch action {
        case "dismiss":
            return .dismissed(at: date)
        case "answer":
            let known = Set(question.options.map(\.id))
            let picked = Set(selectedOptionIds)
            guard picked.count == selectedOptionIds.count, !picked.isEmpty, picked.isSubset(of: known),
                  question.allowMultiple || picked.count == 1
            else { return nil }
            let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, trimmed.count > noteMaxLength { return nil }
            // Question order, like a native answer.
            let ordered = question.options.map(\.id).filter(picked.contains)
            return .answered(selectedOptionIds: ordered, note: (trimmed?.isEmpty ?? true) ? nil : trimmed, at: date)
        default:
            return nil
        }
    }
}
