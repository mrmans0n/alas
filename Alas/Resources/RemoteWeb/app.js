// Multi-server hub state. The registry (persisted) and links (one socket per
// paired Mac) are DOM-free modules; app.js owns the UI and drives the ACTIVE
// link through send()/handle() exactly as the single-server client did.
const hub = RemoteHubRegistry.load(localStorage, location.origin, location.hostname, Date.now());
const links = RemoteHubLinks.createLinks({
  createSocket: (url, protocols) => new WebSocket(url, protocols),
  fetch: (url, init) => fetch(url, init),
  setTimeout: (fn, ms) => setTimeout(fn, ms),
  clearTimeout: (id) => clearTimeout(id),
}, {
  onStateChange: (link) => handleLinkStateChange(link),
  onHello: (link, hello) => handleLinkHello(link, hello),
  onLegacy: () => refreshHubViews(),
  onMessage: (link, msg) => handle(msg),
  onCounts: () => refreshHubViews(),
  onOriginChange: (link, origin) => {
    RemoteHubRegistry.setLastOrigin(hub, link.id, origin);
    RemoteHubRegistry.save(localStorage, hub);
  },
});
const $ = (id) => document.getElementById(id);
function listen(id, event, handler) {
  const element = $(id);
  if (element && typeof element.addEventListener === "function") element.addEventListener(event, handler);
}
let currentSession = null, messages = new Map();   // stableId → wire message
let messageNodes = new Map();                          // stableId → DOM node
let transcriptMeta = null;   // {epoch, revision, firstIndex, totalCount} for the open session
let turnCaptions = new Map();   // answer index → the host's caption for its turn changes card
let olderFetchInFlight = false;
let stopPending = false;
let queueItems = [];             // [{id, text, imageCount, resourceCount, status, lastError, scheduledAt}] from queueState
let lastStreamingState = "idle"; // so composer state can be recomputed on text input
let hasCancellableBackgroundWork = false;
let sessionTitles = new Map();
let listedSessions = new Map();
let gatewayCounts = new Map();  // serverId -> {attention, running}, from the active link's last sessionList
let expandedWorktrees = new Set();
let canDrive = false, canDriveKnown = false;
let everConnected = false;      // has any onopen fired this page load? separates "loading" from "disconnected"
let escalationTimer = null;     // fires after a continuous not-connected grace window, then shows the alarming gate
let escalated = false;          // true once the grace window elapsed and the alarming gate is showing
const GRACE_MS = 5000;          // total not-connected budget before escalating "Connecting…" → "Can't reach Alas"
// A file within the server's byte cap can still contain an enormous NUMBER
// of (short or empty) lines — one DOM row per line would freeze the browser
// or exhaust memory on a phone. 5000 rows is comfortably more than a human
// scrolls through in the file viewer while staying well short of causing
// jank on mobile Safari.
const MAX_RENDERED_FILE_LINES = 5000;
let dismissedQuestion = null;   // {sessionId, requestId} the user closed; suppress re-shows of that exact prompt (ids aren't unique across sessions)
let lastSentText = null;        // text of the most recent sendPrompt, kept so a server promptRejected can restore it instead of losing the message
let lastSentAttachments = [];   // images of the most recent sendPrompt, restored alongside the text on promptRejected
let sessionConfig = null;       // {models,modes,currentModel,currentMode,autoRunEnabled,acceptsImages} for the open session, or null
let pendingMentions = [];      // [{kind, value, name}] picked from the @ list; sent while "@name" stays in the text
let lastSentMentions = [];     // mentions of the most recent sendPrompt, restored with its text
let pendingAttachments = [];    // [{name, mimeType, dataBase64}] staged for the next sendPrompt
let composerGeneration = 0;     // bumped by resetServerScopedState(); invalidates in-flight onFilesPicked() reads from a server the user has since left
let renameTarget = null;
let deferredCreatePrompt = null;
let createState = {
  open: false,
  step: "worktree",
  worktrees: [],
  agents: [],
  selectedWorktreeId: null,
  selectedAgentId: null,
  filter: "",
  busy: false,
  error: ""
};
const worktreeCreation = RemoteWorktreeCreation.createFlow(send);
worktreeCreation.subscribe(() => renderCreateSheet());
const changesTree = RemoteFileBrowser.createTree();
let activeTab = "chat";
let changesState = { comparisonRef: null, metricsAvailable: true, files: [], staged: [], unstaged: [], commits: [], truncated: false, loaded: false };
// Paths (root as "") of directory listings the server reported as truncated
// (more immediate children than RemoteWorktreeFileAccess.maxFileTreeNodes).
// `visibleRows()` shows the whole expanded tree at once, so a single notice
// covering any truncated level (rather than per-directory placement) keeps
// this simple.
let fileTreeTruncatedPaths = new Set();
let detailStack = [];   // [{ tab, path }] for the in-tab list → detail level
const MENTION_CAP = 50;                 // matches the server's maxMentionCount
const ATTACH_CAP = 10 * 1000 * 1000;   // 10 MB running total — matches the server's maxAttachmentsBytes

const AGENT_LOGO_PATHS = Object.freeze({
  claude: "/agent-icons/agent-claude.png",
  codex: "/agent-icons/agent-codex.svg",
  "cursor-agent": "/agent-icons/agent-cursor.png",
  pi: "/agent-icons/agent-pi.png",
  omp: "/agent-icons/agent-omp.svg",
  opencode: "/agent-icons/agent-opencode.png",
  gemini: "/agent-icons/agent-gemini.png",
  antigravity: "/agent-icons/agent-antigravity.svg",
  copilot: "/agent-icons/agent-copilot.png"
});

// state ∈ {connecting, ok, bad} drives the chip's dot/border color via [data-state].
// The chip stands for the active server, so it carries that Mac's icon.
function setStatus(s, state) {
  const e = $("status");
  const server = activeServer();
  e.replaceChildren(...(server ? [peerIcon(server.icon)] : []), s);
  e.dataset.state = state || "connecting";
}
function showGate(title, msg, retry) {
  $("gate").classList.remove("connecting");   // default to the plain (alarming/pairing) look
  $("gate-title").textContent = title;
  $("gate-msg").textContent = msg;
  $("gate-retry").classList.toggle("hidden", !retry);
  $("gate").classList.remove("hidden");
}
function hideGate() {
  $("gate").classList.add("hidden");
  $("gate").classList.remove("connecting");
}

function showUnreachableGate() {
  showGate("Can't reach Alas", "Make sure the host is awake and running Alas or alas-host, and that this device can reach it on the same network or tailnet.", true);
}

// Neutral loading overlay shown while we're still trying to reach the Mac for
// the first time. Reuses the gate DOM; the `connecting` class swaps the icon
// for a spinner (see style.css) and there is no "Try again" button.
function showConnectingGate() {
  showGate("Connecting…", "Reaching the host…", false);
  $("gate").classList.add("connecting");
}

// Single continuous-not-connected timer: armed once and NOT reset per retry, so
// the grace period is a total budget across attempts rather than per-attempt.
function armEscalation() {
  if (escalationTimer || escalated) return;   // don't re-arm while pending, or after we've already escalated
  escalationTimer = setTimeout(() => {
    escalationTimer = null;
    if (!everConnected) {
      // Launch fallback: the remembered server is not answering but another
      // paired Mac is — drive that one instead of parking on the outage gate.
      const online = links.all().filter((l) => l.state === "online" && l.id !== hub.activeId).map((l) => l.id);
      const fallback = online.length ? RemoteHubRegistry.fallbackActiveId(hub, online) : null;
      if (fallback && fallback !== hub.activeId) { switchServer(fallback); return; }
    }
    escalated = true;
    showUnreachableGate();
  }, GRACE_MS);
}
function clearEscalation() {
  if (escalationTimer) {
    clearTimeout(escalationTimer);
    escalationTimer = null;
  }
  escalated = false;
}

// Pure: what should a socket close reflect, given whether we ever connected?
//   "loading"      → still on initial load: show the neutral Connecting overlay
//   "reconnecting" → mid-session drop: keep the transcript, just flag the chip
function closeState(everConnectedFlag) {
  return everConnectedFlag ? "reconnecting" : "loading";
}

function retryConnection() {
  // A first-time scan that fails before any server is ever added has no
  // link to retry — the scanned input is retained so "Try again" can repeat
  // the pairing attempt itself, rather than showing a spinner that can
  // never resolve.
  if (pendingFirstPairing) { attemptFirstPairing(pendingFirstPairing); return; }
  clearEscalation();               // start a fresh grace budget for the manual retry
  setStatus("Connecting…", "connecting");
  showConnectingGate();
  armEscalation();
  if (hub.activeId) links.retry(hub.activeId);
}

// --- active link -------------------------------------------------------------
// The link manager owns sockets and reconnects; these hooks translate the
// ACTIVE link's lifecycle into the chip/gate/escalation UI the single-server
// client already had, so the flag-off experience is unchanged.

function activeServer() { return hub.servers.find((s) => s.id === hub.activeId) || null; }

// Round trip to the active host, timed by a ping every 10 s while the page is
// visible. Hosts without `pong` never answer, so it stays null and nothing shows.
const latency = { ms: null, requestId: "", sentAt: 0 };
function sendPing() {
  const link = links.activeLink();
  if (document.hidden || !link || link.state !== "online") return;
  latency.requestId = Math.random().toString(36).slice(2, 10);
  latency.sentAt = performance.now();
  send({ type: "ping", requestId: latency.requestId });
}
function receivePong(requestId) {
  if (requestId !== latency.requestId) return;
  latency.ms = Math.round(performance.now() - latency.sentAt);
  latency.requestId = "";
  $("status").title = `${latency.ms} ms to the host`;
  // In place: rebuilding the list every 10 s would drop keyboard focus.
  const label = document.querySelector("#server-list .server-row.is-active .server-latency");
  if (label) label.textContent = `${latency.ms} ms`;
}
function restartLatency() {
  latency.ms = null;
  $("status").title = "";
  sendPing();
}
setInterval(sendPing, 10000);
document.addEventListener("visibilitychange", sendPing);

function connectedLabel() {
  const server = activeServer();
  return server ? (server.name || server.lastOrigin) : "Connected";
}

function handleLinkStateChange(link) {
  // gatewayCounts is stale once the active link stops being online.
  if (link.role === "active" && link.state !== "online") gatewayCounts = new Map();
  refreshHubViews();
  if (link.role !== "active") return;
  switch (link.state) {
    case "online":
      onActiveOpen();
      artifactReader.reconnected();   // a read in flight doesn't survive a dropped socket
      break;
    case "offline": onActiveClose(); break;
    case "connecting":
      if (!everConnected && !escalated) { setStatus("Connecting…", "connecting"); showConnectingGate(); }
      break;
    case "unauthorized":
      clearEscalation();
      setStatus("Not paired", "bad");
      showPairAgainGate(link);
      break;
    case "blocked":
      clearEscalation();
      setStatus("Blocked", "bad");
      showOriginBlockedGate(link);
      break;
    default: break;
  }
}

function onActiveOpen() {
  everConnected = true;
  pendingFirstPairing = null;
  clearEscalation();
  setStatus(connectedLabel(), "ok");
  hideGate();
  send({ type: "listSessions" });
  restartLatency();
  applyActiveCapabilities();
  terminals.reconnected();
  resubscribe();   // re-sync images and transcript after reconnect
  fileFollow = { key: null, subscribed: null };   // a new socket is a new host connection: the replayed read follows again
  if (sideQuestion && sideQuestion.sideSessionId) send({ type: "subscribe", sessionId: sideQuestion.sideSessionId });
  replayActiveDetailRequest();   // the file/diff request itself doesn't survive a dropped socket
  replayActiveListRequest();     // ...and neither does a listChanges/root listFiles request
  if (createState.open) {
    createState.error = "";
    requestCreateLists();
    reloadNewWorktreeCatalog();
    renderCreateSheet();
  }
}

function onActiveClose() {
  failCreateOnDisconnect();
  // A dropped socket may have lost an install request: offer Install again once
  // back (a host still installing clears the issue in its next session config),
  // and disable it until then.
  adapterInstallRequested = null;
  renderConfigAffordances();
  if (hostUpdate && hostUpdate.busy && hostUpdate.id === hub.activeId) hostUpdate.dropped = true;
  sideQuestionDisconnected();
  staleSends();
  terminals.disconnected();
  if (closeState(everConnected) === "loading") {
    // Initial load still in progress — keep the neutral loading overlay up
    // instead of flashing the alarming "Can't reach Alas" screen. Once we've
    // escalated, leave the alarming gate up rather than flapping back to it.
    if (!escalated) { setStatus("Connecting…", "connecting"); showConnectingGate(); }
  } else {
    // Mid-session drop — keep the transcript visible; only the chip changes.
    setStatus("Reconnecting…", "bad");
  }
  armEscalation();     // no-op if already armed → grace stays a total budget
}

function showPairAgainGate(link) {
  const server = hub.servers.find((s) => s.id === link.id);
  const name = server ? (server.name || server.lastOrigin) : "This host";
  showGate("Pair again", `${name} no longer recognizes this device. Copy a fresh pairing link from Alas → Settings → Remote and paste it here.`, false);
  $("gate-pair").classList.remove("hidden");
}

function showOriginBlockedGate(link) {
  const server = hub.servers.find((s) => s.id === link.id);
  const name = server ? (server.name || server.lastOrigin) : "This host";
  showGate("Address not allowed", `${name} is online but doesn't allow this address. Add it to Allowed origins in that host's Remote settings, then try again.`, true);
}

function showPairGate() {
  clearEscalation();
  showGate("Pair this device", "In Alas, open Settings → Remote and scan the QR code shown there. On a host without the app, run alas-host pair and open the link it prints.", false);
  $("gate-pair").classList.remove("hidden");
}

function handleLinkHello(link, hello) {
  // Kept on the link: an idle host says hello before it becomes the active one.
  link.capabilities = Array.isArray(hello.capabilities) ? hello.capabilities : [];
  link.hostVersion = hello.hostVersion || null;
  if (link.role === "active") applyActiveCapabilities();
  // A host that dropped the socket while updating has restarted: its update never answers.
  if (hostUpdate && hostUpdate.busy && hostUpdate.dropped && hostUpdate.id === link.id) {
    const version = link.hostVersion;
    finishHostUpdate(version && version !== hostUpdate.from ? `Updated to alas-host ${version}.`
      : `The connection dropped during the update; this is still alas-host ${version || "of unknown version"}.`);
  }
  const result = RemoteHubRegistry.applyHello(hub, link.id, hello);
  if (!result) return;
  RemoteHubRegistry.save(localStorage, hub);
  if (result.mergedFromId) {
    // The Mac we just reached was already paired under another entry. Keep
    // the older entry (its id is what the UI references), give it the fresh
    // token and origins, and reconnect it.
    links.remove(result.mergedFromId);
    links.update(result.server);
    if (hub.activeId === result.server.id) switchServer(result.server.id);
    return;
  }
  if (link.role === "active" && link.state === "online") setStatus(connectedLabel(), "ok");
  refreshHubViews();
}

function refreshHubViews() {
  renderServerList();
  renderSettingsBadge();
}

function send(obj) { links.sendActive(obj); }
const transcriptImageLoader = createTranscriptImageLoader(send, applyTranscriptImage);
const artifactReader = RemoteArtifacts.createReader({
  send, canOpen: () => activeCapabilities().includes(RemoteArtifacts.CAPABILITY), show: showArtifactViewer });

// --- pairing & switching -----------------------------------------------------

// `input` is { origins, code } from RemoteHubRegistry.parsePairingLink /
// parseManualPairing, plus `originKinds` when it came from parsePairingLink
// (a manual address/code pair has no advertised-address kind to encode).
// Resolves the registry entry; rejects with the link manager's { reason }
// errors.
async function pairAndAdd(input, options) {
  // Every stored token's hash: the host can't tell which entry is itself until
  // it says hello, and a hash it doesn't hold matches nothing.
  const replaces = hub.servers.map(s => s.token).filter(Boolean).slice(0, 32).map(RemoteHubRegistry.sha256Hex);
  const result = await links.pair(input.origins, input.code, RemoteHubRegistry.browserDeviceName(navigator.userAgent), input.originKinds, replaces);
  const { server, rePaired } = RemoteHubRegistry.upsertPaired(hub, { origins: input.origins, token: result.token, now: Date.now(), targetId: options && options.targetId });
  RemoteHubRegistry.setLastOrigin(hub, server.id, result.origin);
  RemoteHubRegistry.save(localStorage, hub);
  if (rePaired && links.get(server.id)) links.update(server); else links.add(server);
  if ((options && options.activate) || hub.activeId === server.id) switchServer(server.id);
  else links.connect(server.id);
  return server;
}

function pairingErrorMessage(err) {
  switch (err && err.reason) {
    case "expired": return "That code expired. Tap New code in Alas and try again.";
    case "origin": return "That host doesn't allow this address. Add this hub's address to Allowed origins in its Remote settings.";
    case "net": return "Couldn't reach that host at any of its addresses.";
    default: return "Pairing failed.";
  }
}

// Everything in app.js that belongs to ONE server. Runs before the active
// link changes so the unsubscribe goes to the server that owns the session.
function resetServerScopedState() {
  transcriptImageLoader.reset();
  if (currentSession) showSessions();
  hideCreateSheet(true);
  worktreeCreation.disconnect();
  createState = { ...createState, open: false, step: "worktree", worktrees: [], agents: [], selectedWorktreeId: null, selectedAgentId: null, filter: "", busy: false, error: "" };
  listedSessions = new Map(); sessionTitles = new Map(); expandedWorktrees = new Set();
  gatewayCounts = new Map();
  repoOverrides = new Map();
  dismissedQuestion = null; deferredCreatePrompt = null;
  // An unsent draft (text or staged images) belongs to the server being
  // left — otherwise it's still sitting in the composer when a session on
  // the new server opens, where it could be sent to the wrong Mac.
  $("prompt").value = "";
  clearAttachments();
  autoGrowPrompt();
  lastSentText = null;
  lastSentAttachments = [];
  // Invalidates any onFilesPicked() read still awaiting a FileReader from
  // before this reset — its continuation checks this generation before
  // appending to pendingAttachments, so a slow read from the old session
  // can't land in the new one's composer.
  composerGeneration++;
  renderSessions([]);
  showRepos();
  notifiedOpen = null;
  failHostRequests();
  fileFollow = { key: null, subscribed: null };   // the host being left kept both
  closeSideQuestion();   // while messages still reach the host that owns it
  artifactReader.reset();   // the open artifact's host is the one being left
}

function switchServer(id) {
  const target = hub.servers.find((s) => s.id === id);
  if (!target) return;
  if (hub.activeId && hub.activeId !== id) resetServerScopedState();
  RemoteHubRegistry.setActive(hub, id);
  RemoteHubRegistry.save(localStorage, hub);
  if (!links.get(id)) links.add(target);
  everConnected = false;
  $("gate-pair").classList.add("hidden");
  const link = links.setActive(id);
  links.connectAll();
  if (link.state === "online") return;   // setActive's own notify already ran onActiveOpen() for us
  if (link.state === "unauthorized") { showPairAgainGate(link); return; }
  // links.connect() is a no-op while blocked (see hub-links.js's connect()
  // guard) — falling through to the "Connecting…" gate below would show a
  // spinner that never resolves.
  if (link.state === "blocked") { showOriginBlockedGate(link); return; }
  clearEscalation();
  setStatus("Connecting…", "connecting");
  showConnectingGate();
  armEscalation();
  links.connect(id);
}

function handle(msg) {
  switch (msg.type) {
    case "console":
      terminals.handle(msg.console);
      break;
    case "sessionList":
      gatewayCounts = RemoteHubRegistry.peerSessionCounts(msg.sessions, (activeServer() || {}).peers);
      renderSessions(msg.sessions);
      notifyNewAttention(msg.sessions);
      openNotifiedSession();
      worktreeCreation.markRecoveryListLoaded("sessions");
      refreshHubViews();
      break;
    case "transcriptSnapshot": if (!applySideTranscript(msg)) applySnapshot(msg); break;
    case "transcriptDelta": if (!applySideTranscript(msg)) applyDelta(msg); break;
    case "sideQuestionStarted": case "sideQuestionKept": case "sideQuestionFailed": applySideQuestionReply(msg); break;
    case "transcriptPage": applyPage(msg); break;
    case "stopPending": if (msg.sessionId === currentSession) markStopping(true); break;
    case "host": receiveHostReply(msg.host); break;
    case "pong": receivePong(msg.requestId); break;
    case "queueState": applyQueueState(msg); break;
    case "turnCaptions": applyTurnCaptions(msg); break;
    case "queueEditRestored": applyQueueEditRestored(msg); break;
    // Scope prompt events to the session currently open — a stale/in-flight
    // event for a session the user already left must not pop or close a sheet.
    case "permissionRequest": handlePromptRequest("permission", msg.sessionId, msg.payload); break;
    // A sheet hides only for the request it shows: the open session's and its side question's share it.
    case "permissionResolved": if (msg.sessionId === currentSession) clearDeferredCreatePrompt("permission", msg.sessionId); promptResolved("permission", msg.sessionId); break;
    case "questionRequest": handlePromptRequest("question", msg.sessionId, msg.payload); break;
    case "questionResolved": if (msg.sessionId === currentSession) { clearDeferredCreatePrompt("question", msg.sessionId); dismissedQuestion = null; } promptResolved("question", msg.sessionId); break;
    case "planRequest": handlePromptRequest("plan", msg.sessionId, msg.payload); break;
    case "planResolved": if (msg.sessionId === currentSession) clearDeferredCreatePrompt("plan", msg.sessionId); promptResolved("plan", msg.sessionId); break;
    case "elicitationRequest": handlePromptRequest("elicitation", msg.sessionId, msg.payload); break;
    case "elicitationResolved": if (msg.sessionId === currentSession) clearDeferredCreatePrompt("elicitation", msg.sessionId); promptResolved("elicitation", msg.sessionId); break;
    case "sessionConfig": if (msg.sessionId === currentSession) { sessionConfig = msg; renderConfigAffordances(); } break;
    case "mentionCandidates": applyMentionCandidates(msg); break;
    case "sessionRenamed": applySessionRenamed(msg.sessionId, msg.title); break;
    case "worktreeList":
      createState.worktrees = msg.worktrees || [];
      const recoveredWorktreeId = worktreeCreation.snapshot().selectedWorktreeId;
      if (recoveredWorktreeId && createState.worktrees.some(w => w.id === recoveredWorktreeId)) {
        createState.selectedWorktreeId = recoveredWorktreeId;
      } else if (!createState.worktrees.some(w => w.id === createState.selectedWorktreeId)) {
        createState.selectedWorktreeId = null;
      }
      worktreeCreation.markRecoveryListLoaded("worktrees");
      renderCreateSheet();
      break;
    case "agentList":
      createState.agents = msg.agents || [];
      reconcileExistingWorktreeAgent();
      worktreeCreation.reconcileAgents(createState.agents);
      renderCreateSheet();
      break;
    case "sessionCreated":
      applyCreatedSession(msg.session);
      break;
    case "createSessionFailed":
      createState.busy = false;
      createState.error = msg.message || "Could not create session.";
      renderCreateSheet();
      break;
    case "projectList":
      hostProjects = msg.projects || [];
      renderProjects();
      worktreeCreation.receive(msg);
      break;
    case "branchList":
    case "branchListFailed":
      receiveIntegrateBranches(msg);
      worktreeCreation.receive(msg);
      break;
    case "worktreeSessionCreated":
      if (worktreeCreation.receive(msg)) applyCreatedSession(msg.session);
      break;
    case "worktreeSessionNeedsRepoHookApproval":
      worktreeCreation.receive(msg);   // its subscription redraws the sheet
      break;
    case "worktreeSessionCreationFailed":
      if (worktreeCreation.receive(msg)) {
        const state = worktreeCreation.snapshot();
        if (state.selectedWorktreeId) createState.selectedWorktreeId = state.selectedWorktreeId;
        renderCreateSheet();
      }
      break;
    case "sessionClosed": if (msg.sessionId === currentSession) showSessions(); sideSessionClosed(msg.sessionId); break;
    case "promptRejected": if (msg.sessionId === currentSession) restoreRejectedPrompt(); break;
    case "visualAidRejected": if (msg.sessionId === currentSession) rejectVisual(msg.visualId, msg.reason, msg.requestId); break;
    case "changeList":
      if (msg.sessionId !== currentSession) break;
      $("changes-error").classList.add("hidden");
      changesState = {
        comparisonRef: msg.comparisonRef || null,
        metricsAvailable: msg.metricsAvailable !== false,
        files: msg.files || [],
        staged: msg.staged || [],
        unstaged: msg.unstaged || [],
        commits: msg.commits || [], commitsTruncated: !!msg.commitsTruncated,
        truncated: !!msg.truncated,
        operation: msg.operation || null,
        loaded: true
      };
      renderChanges();
      refreshReview();
      refreshPullRequest();
      loadCheckpoints();   // a prompt saves one, and a change can make one unavailable
      loadStashes();
      loadGGStack(false);
      loadUpstream();   // a push, pull or fetch moves it
      // A rewritten history drops the open commit; a reconnect drops its files read.
      if (commitView.sha && !changesState.commits.some(commit => commit.sha === commitView.sha)) commitView = { sha: null, files: null };
      else if (commitView.sha && !commitView.files) send({ type: "listCommitFiles", sessionId: currentSession, sha: commitView.sha });
      break;
    case "changeListFailed":
      if (msg.sessionId !== currentSession) break;
      changesState.loaded = true;
      changesState.failed = true;
      showChangesError(fileAccessMessage(msg.reason, null));
      break;
    case "commitFiles":
    case "commitFilesFailed":
      if (msg.sessionId !== currentSession || msg.sha !== commitView.sha) break;
      commitView.files = msg.type === "commitFiles" ? msg.files || [] : { error: fileAccessMessage(msg.reason, null) };
      commitView.truncated = !!msg.truncated;
      renderChanges();
      break;
    case "commitDiffResult":
      if (msg.sessionId === currentSession && isActiveDiff(msg.path, "commit:" + msg.sha)) {
        renderDiff(msg.path, "commit:" + msg.sha, msg.hunks || [], !!msg.truncated, msg.metadataNote || null);
      }
      break;
    case "commitDiffFailed":
      if (msg.sessionId === currentSession && isActiveDiff(msg.path, "commit:" + msg.sha)) {
        clearDiff();
        $("diff-rows").append(el("p", "placeholder-card", fileAccessMessage(msg.reason, null)));
      }
      break;
    case "fileDiffResult":
      if (msg.sessionId !== currentSession) break;
      renderDiff(msg.path, msg.stage || null, msg.hunks || [], !!msg.truncated, msg.metadataNote || null);
      break;
    case "fileDiffFailed":
      if (msg.sessionId !== currentSession) break;
      if (isActiveDiff(msg.path, msg.stage || null)) {
        clearDiff();
        $("diff-rows").append(el("p", "placeholder-card", fileAccessMessage(msg.reason, null)));
        showFileCommentList($("diff-rows"), msg.path, msg.stage || null);
      }
      break;
    case "fileTree": {
      if (msg.sessionId !== currentSession) break;
      const treeKey = msg.path === undefined || msg.path === null ? "" : msg.path;
      if (treeKey === "") {
        // Starting a fresh refresh (or an ad-hoc root reload): whatever
        // error a PRIOR cycle left behind no longer applies.
        $("file-error").classList.add("hidden");
      } else if (expandedPathsRefreshInFlight > 0) {
        // Part of an in-flight refreshFileTree() batch — refreshing
        // several expanded directories independently succeeds or fails
        // per directory. Clearing the shared banner on every individual
        // success would hide a still-outstanding (or already failed)
        // sibling's error while that directory keeps showing its stale
        // cached children with no indication anything went wrong. Only
        // clear once every request in this batch has resolved AND none
        // of them failed.
        expandedPathsRefreshInFlight -= 1;
        if (expandedPathsRefreshInFlight === 0 && !expandedPathsRefreshHadFailure) {
          $("file-error").classList.add("hidden");
        }
      } else {
        // An ad-hoc, user-initiated directory expansion outside any
        // refresh batch — its own success clearing the banner is fine.
        $("file-error").classList.add("hidden");
      }
      if (msg.truncated) fileTreeTruncatedPaths.add(treeKey);
      else fileTreeTruncatedPaths.delete(treeKey);
      changesTree.applyNodes(msg.path === undefined ? null : msg.path, msg.nodes || []);
      // Only AFTER applying the root response — not synchronously alongside
      // the root request in `refreshFileTree()` — does `expandedPaths()`
      // reflect any directory that response just pruned (deleted/renamed
      // since the last listing). Requesting descendants any earlier would
      // still include a since-vanished path, which the server processes
      // right after the (by-then-already-superseded) root response and
      // fails, leaving a stale error banner over the freshly refreshed tree.
      if (treeKey === "" && pendingExpandedPathsRefresh) {
        pendingExpandedPathsRefresh = false;
        const expandedPaths = changesTree.expandedPaths();
        expandedPathsRefreshInFlight = expandedPaths.length;
        expandedPathsRefreshHadFailure = false;
        for (const path of expandedPaths) {
          send({ type: "listFiles", sessionId: currentSession, path });
        }
      }
      renderFileTree();
      break;
    }
    case "fileTreeFailed":
      if (msg.sessionId !== currentSession) break;
      if (msg.path === undefined || msg.path === null) {
        pendingExpandedPathsRefresh = false;
      } else if (expandedPathsRefreshInFlight > 0) {
        expandedPathsRefreshInFlight -= 1;
        expandedPathsRefreshHadFailure = true;
      }
      showFileError(fileAccessMessage(msg.reason, null));
      break;
    case "transcriptImage":
      transcriptImageLoader.receive(msg);
      break;
    case "artifactContents":
    case "artifactUnavailable":
      artifactReader.receive(msg);
      break;
    case "fileContents":
      if (msg.sessionId !== currentSession) break;
      fileRefreshLanded(msg.path);
      renderFileContents(msg.path, msg.text || "", !!msg.truncated, msg.version || null);
      break;
    case "fileUnavailable":
      if (msg.sessionId !== currentSession) break;
      fileRefreshLanded(msg.path);
      if ($("file-view-path").textContent === msg.path) {
        // Followed even while it can't be read, so it shows once it's back (a reconnect's read can fail).
        if (!$("file-view").classList.contains("hidden")) followOpenFile(msg.path);
        // A replayed read failing keeps an open editor, so its text can still be copied.
        if (fileEdit.path === msg.path && fileEdit.draft !== null) {
          fileEdit.error = fileAccessMessage(msg.reason, msg.byteSize);
          renderFileEditor();
          break;
        }
        // It no longer shows the text it read, so a file put back as it was is read again.
        if (fileEdit.path === msg.path) fileEdit.version = null;
        // As for a read that worked: not into a closed view, nor over History (Back to file reads it again).
        if ($("file-view").classList.contains("hidden") || fileHistoryOpen) break;
        $("file-view-body").innerHTML = "";
        $("file-view-body").append(el("p", "placeholder-card", fileAccessMessage(msg.reason, msg.byteSize)));
      }
      break;
    case "error": setStatus("Error", "bad"); $("status").title = msg.message ?? ""; break;
    default: console.warn("unknown message type", msg.type);
  }
}

let repoOverrides = new Map();   // projectId → explicit true(expanded)/false(collapsed) from a user tap; absent = use the computed default

let repoSearchQuery = "";
let repoActiveFilter = "all";

function filterVisibleSections(sections) {
  // The synthetic "Other" section's worktree entries are safe to run
  // through the same predicates as a real repo's: worktreeIsActive/
  // worktreeIsDirty/sectionMatchesQuery all guard on the fields Other's
  // entry doesn't have (no `.summary`), so it narrows like everything else
  // instead of always bypassing search and filters.
  return sections.filter(section =>
    RemoteRepoFilter.sectionMatchesFilter(section, repoActiveFilter)
      && RemoteRepoFilter.sectionMatchesQuery(section, repoSearchQuery));
}

function renderRepoFilterCounts(sections) {
  sections = sections.filter(s => !s.isOther);
  const counts = RemoteRepoFilter.sectionCounts(sections);
  $("repo-filters").querySelectorAll(".filter-chip").forEach(chip => {
    const key = chip.dataset.filter;
    chip.querySelector(".filter-chip-n").textContent = String(counts[key] ?? 0);
  });
}

function sectionSearchOrFilterActive() {
  return repoSearchQuery.trim() !== "" || repoActiveFilter !== "all";
}

function sectionMatchesActiveSearchAndFilter(section) {
  return RemoteRepoFilter.sectionMatchesFilter(section, repoActiveFilter)
    && RemoteRepoFilter.sectionMatchesQuery(section, repoSearchQuery);
}

// Default: expanded only if the repo has at least one active session — a
// quiet repo starts collapsed so the list stays glanceable. `repoOverrides`
// remembers an explicit tap so it survives re-renders even while a
// search/filter is temporarily forcing everything open.
function defaultSectionExpanded(section) {
  return section.worktrees.some(RemoteRepoFilter.worktreeIsActive);
}

$("repo-search").addEventListener("input", (event) => {
  repoSearchQuery = event.target.value;
  renderSessions([...listedSessions.values()]);
});

$("repo-filters").addEventListener("click", (event) => {
  const chip = event.target.closest(".filter-chip");
  if (!chip) return;
  repoActiveFilter = chip.dataset.filter;
  $("repo-filters").querySelectorAll(".filter-chip").forEach(c => c.classList.toggle("is-active", c === chip));
  renderSessions([...listedSessions.values()]);
});

function renderSessions(sessions) {
  const list = $("session-list"); list.innerHTML = "";
  listedSessions.clear();
  sessions.forEach(s => listedSessions.set(s.id, s));
  sessionTitles = new Map(sessions.map(s => [s.id, s.title]));
  const allSections = RemoteSessionOrdering.groupSessionsByServer(sessions);
  const sections = filterVisibleSections(allSections);
  renderRepoFilterCounts(allSections);
  sections.forEach(section => list.appendChild(renderSection(section)));
  // Projects show here once they have a session, so a fresh host would
  // otherwise list nothing at all.
  if (!allSections.length) list.append(el("p", "placeholder-card", "No sessions yet. Start one with New session."));
  else if (!sections.length) list.append(el("p", "placeholder-card", "No sessions match."));
  if (currentSession) { setDetailTitle(currentSession); updateChangesTabBadge(); }
  markCurrentSession();
}

function renderSection(section) {
  const element = el("section", "grp");
  if (section.isOther) {
    element.append(el("div", "other-title", section.title));
    const kids = el("div", "kids");
    section.worktrees.forEach(worktree => kids.append(renderWorktreeGroup(section, worktree)));
    element.append(kids);
    return element;
  }

  const forceExpanded = sectionSearchOrFilterActive() && sectionMatchesActiveSearchAndFilter(section);
  const ownExpanded = repoOverrides.has(section.id) ? repoOverrides.get(section.id) : defaultSectionExpanded(section);
  const expanded = forceExpanded || ownExpanded;
  element.append(renderRepoHeader(section, expanded, forceExpanded));
  if (expanded) {
    const kids = el("div", "kids");
    section.worktrees.forEach(worktree => kids.append(renderWorktreeGroup(section, worktree)));
    element.append(kids);
  }
  return element;
}

function renderRepoHeader(section, expanded, forceExpanded) {
  const header = el("div", "rh");
  if (forceExpanded) header.classList.add("rh-static");

  const chev = icon(expanded ? "chevD" : "chevR", "chev");
  // A forwarded peer's section draws that Mac's icon, as the gateway reported
  // it in hello.peers, instead of initials.
  const tile = section.isPeer
    ? peerIcon((activeServer()?.peerIcons || {})[section.serverId], "tile")
    : el("span", "tile", RemoteRepoFilter.repoInitials(section.title));
  tile.style.background = RemoteRepoFilter.repoTileColor(section.title);
  const name = el("span", "rn", section.title);

  header.append(chev, tile, name);
  if (!expanded) {
    header.append(el("span", "cnt", String(section.worktrees.length)));
  }

  if (!forceExpanded) {
    header.tabIndex = 0;
    header.setAttribute("role", "button");
    header.setAttribute("aria-expanded", String(expanded));
    header.addEventListener("click", () => {
      repoOverrides.set(section.id, !expanded);
      renderSessions([...listedSessions.values()]);
    });
    header.addEventListener("keydown", (event) => {
      if (event.key === "Enter" || event.key === " ") {
        event.preventDefault();
        header.click();
      }
    });
  }

  return header;
}

// Each worktree renders as one `.wt` card: an identity row (branch + running
// agent badge) and a status row (state · diff · relative time). A worktree
// with exactly one session opens it directly. A worktree with several
// sessions expands into an indented chooser so the user selects the exact
// session instead of the card guessing for them.
function renderWorktreeGroup(section, worktree) {
  const totalSessions = worktree.activeSessions.length + worktree.closedSessions.length;
  const singleSession = totalSessions === 1 ? (worktree.activeSessions[0] || worktree.closedSessions[0]) : null;
  const expansionKey = `${section.id}\u0000${worktree.id}`;
  const searchExpanded = !singleSession && RemoteRepoFilter.worktreeSessionTitleMatchesQuery(worktree, repoSearchQuery);
  const expanded = !singleSession && (searchExpanded || expandedWorktrees.has(expansionKey));

  const card = el("div", "wt");
  if (singleSession) {
    card.classList.add("tap");
    if (!RemoteSessionOrdering.sessionIsActive(singleSession)) card.classList.add("closed");
    card.tabIndex = 0;
    card.setAttribute("role", "button");
    card.dataset.sessionId = singleSession.id;
    card.title = (singleSession.worktree && singleSession.worktree.path) || "";
    card.onclick = () => openSession(singleSession.id);
    card.onkeydown = (event) => {
      if (event.key === "Enter" || event.key === " ") { event.preventDefault(); card.click(); }
    };
    card.append(worktreeRow1(section, worktree, singleSession, false), worktreeRow2(worktree));
    return card;
  }

  const summary = document.createElement(searchExpanded ? "div" : "button");
  summary.className = "wt-summary";
  if (searchExpanded) {
    summary.classList.add("wt-summary-static");
  } else {
    summary.type = "button";
    summary.setAttribute("aria-expanded", String(expanded));
    summary.setAttribute("aria-label", `${expanded ? "Hide" : "Show"} ${totalSessions} sessions for ${worktree.title}`);
    summary.onclick = () => {
      if (expanded) expandedWorktrees.delete(expansionKey);
      else expandedWorktrees.add(expansionKey);
      renderSessions([...listedSessions.values()]);
    };
  }
  summary.append(worktreeRow1(section, worktree, null, expanded), worktreeRow2(worktree));
  card.append(summary);

  if (expanded) {
    card.append(sessionCardList([...worktree.activeSessions, ...worktree.closedSessions]));
  }
  return card;
}

function appendSessionDisclosure(row, worktree, expanded) {
  const count = worktree.activeSessions.length + worktree.closedSessions.length;
  row.append(el("span", "session-count", String(count)), icon(expanded ? "chevD" : "chevR", "worktree-chev"));
}

function worktreeRow1(section, worktree, singleSession, expanded) {
  const row = el("div", "r1");
  // The "Other" group has no real worktree — no branch to show, so the
  // session's own title (or the group label, once it holds several) stands
  // in as the identity instead. A peer section's own inner "Other" bucket
  // (orphan sessions forwarded with no project/worktree info) is the same
  // shape even though the section itself isn't the top-level "Other"
  // section, so gate on the worktree actually carrying a summary rather
  // than on the section flag alone — otherwise this reads summary.branch
  // off a bucket that never has one and throws.
  if (section.isOther || !worktree.summary) {
    const title = singleSession ? (sessionTitles.get(singleSession.id) || singleSession.title) : "Other";
    row.append(el("span", "wt-title", title));
    if (!singleSession) appendSessionDisclosure(row, worktree, expanded);
    return row;
  }

  const summary = worktree.summary;
  const isPrimary = RemoteRepoFilter.worktreeIsPrimaryBranch(summary.branch);
  const iconWrap = el("span", "ico" + (RemoteRepoFilter.worktreeIsRunning(worktree) ? " run" : ""));
  iconWrap.append(icon(isPrimary ? "home" : "branch"));
  // The shared prefix dim and the leaf plain, as on the Mac; a narrow row gives up the prefix first.
  const slash = summary.branch.lastIndexOf("/") + 1;
  const branch = el("span", "br");
  if (slash > 0 && slash < summary.branch.length) branch.append(el("span", "br-prefix", summary.branch.slice(0, slash)));
  branch.append(el("span", "br-leaf", summary.branch.slice(slash > 0 && slash < summary.branch.length ? slash : 0)));
  row.append(iconWrap, branch);
  const runningAgentIds = [...new Set(
    worktree.activeSessions
      .filter(RemoteRepoFilter.sessionIsRunning)
      .map(session => session.agentId)
      .filter(Boolean)
  )];
  if (runningAgentIds.length) {
    const agents = el("span", "running-agents");
    agents.title = `${runningAgentIds.join(", ")} running`;
    runningAgentIds.forEach(agentId => agents.append(agentLogo(agentId)));
    row.append(agents);
  }
  if (!singleSession) appendSessionDisclosure(row, worktree, expanded);
  return row;
}

function worktreeRow2(worktree) {
  const row = el("div", "r2");
  const status = RemoteRepoFilter.worktreeStatus(worktree);
  const st = el("span", `st st-${status.kind}`);
  st.append(el("span", `dot ${status.kind}`), document.createTextNode(status.label));
  row.append(st);

  const summary = worktree.summary;
  if (summary && (summary.addedLines > 0 || summary.deletedLines > 0)) {
    const bar = el("span", "bar");
    RemoteRepoFilter.diffBarSegments(summary.addedLines, summary.deletedLines).forEach(isAdd => {
      bar.append(el("i", isAdd ? "a" : "d"));
    });
    row.append(bar);
    const diff = el("span", "diff");
    diff.append(el("span", "add", "+" + summary.addedLines), el("span", "del", "−" + summary.deletedLines));
    row.append(diff);
  }

  const when = el("span", "when", RemoteRepoFilter.relativeTimeShort(RemoteRepoFilter.worktreeRecencyMs(worktree, Date.now()), Date.now()));
  when.dataset.recencyMs = String(RemoteRepoFilter.worktreeRecencyMs(worktree, Date.now()));
  row.append(when);
  return row;
}

function sessionCardList(sessions) {
  const list = el("div", "session-card-list");
  sessions.forEach(session => list.append(sessionCard(session)));
  return list;
}

function sessionCard(session) {
  const active = RemoteSessionOrdering.sessionIsActive(session);
  const running = active && RemoteRepoFilter.sessionIsRunning(session);
  const button = document.createElement("button");
  button.type = "button";
  button.className = "session-card" + (active ? "" : " closed");
  button.dataset.sessionId = session.id;
  button.onclick = () => openSession(session.id);

  const identity = el("div", "r1");
  const iconWrap = el("span", "ico" + (running ? " run" : ""));
  iconWrap.append(agentLogo(session.agentId));
  identity.append(iconWrap, el("span", "session-title", sessionTitles.get(session.id) || session.title));

  const status = el("div", "r2");
  const statusKind = running ? "run" : "idle";
  const statusLabel = active ? (running ? "running" : "idle") : "closed";
  const state = el("span", `st st-${statusKind}`);
  state.append(el("span", `dot ${statusKind}`), document.createTextNode(statusLabel));
  status.append(state);
  if (session.agentId) status.append(el("span", "session-agent", session.agentId));
  const when = el("span", "when", RemoteRepoFilter.relativeTimeShort(sessionRecencyMs(session), Date.now()));
  when.dataset.recencyMs = String(sessionRecencyMs(session));
  status.append(when);

  button.append(identity, status);
  return button;
}

function sessionRecencyMs(session) {
  const updatedAt = Number(session.updatedAt);
  // The wire's `updatedAt` is Unix seconds (matches RemoteSessionSummary /
  // the app's general Date().timeIntervalSince1970 convention) — convert to
  // milliseconds to match Date.now() and RemoteRepoFilter.relativeTimeShort.
  return Number.isFinite(updatedAt) ? updatedAt * 1000 : Date.now();
}

const REPO_LIST_RELATIVE_TIME_REFRESH_MS = 60 * 1000;

// Relative timestamps ("21 min", "4 hr") are computed once, at the moment
// renderSessions() runs — with no live timer they'd freeze there until the
// next full re-render (a search keystroke, a filter tap, a fresh sessionList
// push). Refresh the text in place from the recency each node cached at
// render time, instead of re-rendering the whole list, which would blow away
// scroll position, search focus, and collapse state.
setInterval(() => {
  if ($("sessions").classList.contains("hidden")) return;
  const now = Date.now();
  document.querySelectorAll(".when[data-recency-ms]").forEach(node => {
    node.textContent = RemoteRepoFilter.relativeTimeShort(Number(node.dataset.recencyMs), now);
  });
}, REPO_LIST_RELATIVE_TIME_REFRESH_MS);

// The gateway pushes `sessionList` whenever a session, worktree or project
// changes on the host. A page the browser suspended may have missed pushes
// while its socket was frozen, so it asks again when it becomes visible.
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState !== "visible") return;
  send({ type: "listSessions" });
  if (createState.open) requestCreateLists();
});

function plural(count, singular) {
  return `${count} ${singular}${count === 1 ? "" : "s"}`;
}

function resetChangesAndFilesDOM() {
  unfollowOpenFile();   // its file view goes with it
  $("changes-list").innerHTML = "";
  $("changes-summary").textContent = "";
  $("changes-error").textContent = ""; $("changes-error").classList.add("hidden");
  $("file-list").innerHTML = "";
  $("file-error").textContent = ""; $("file-error").classList.add("hidden");
  clearDiff(); $("diff-path").textContent = "";
  $("file-view-body").innerHTML = ""; $("file-view-path").textContent = "";
  $("diff-view").classList.add("hidden"); $("file-view").classList.add("hidden");
  if (centerTab === "document") setCenter(terminalTitle ? "terminal" : "chat"); else renderCenterTabs();
}

function openSession(id) {
  if (!leaveFileEdit()) return;   // opening a session, even this one again, redraws its files
  // Leaving closes its side question; reopening re-follows it for its requests.
  if (sideQuestion && sideQuestion.parent !== id) closeSideQuestion();
  else if (sideQuestion && sideQuestion.sideSessionId) send({ type: "subscribe", sessionId: sideQuestion.sideSessionId });
  clearSessionSheetsForOpen();
  const sameSession = currentSession === id;
  // A wide window opens a session straight from the sidebar, without going
  // back to the list first, so leave the previous one here.
  if (currentSession && !sameSession) {
    send({ type: "unsubscribe", sessionId: currentSession });
    transcriptImageLoader.reset();
  }
  if (!sameSession) { visualDrafts.clear(); visualSubmitted.clear(); }   // drafts and answered flags belong to one session
  if (!sameSession) unsettledSends = [];
  currentSession = id; messages = new Map(); messageNodes = new Map(); transcriptMeta = null; olderFetchInFlight = false;
  turnCaptions = new Map();
  dismissedQuestion = null; canDrive = false; canDriveKnown = false;
  sessionConfig = null; clearAttachments(); markStopping(false);
  lastStreamingState = "idle";
  hasCancellableBackgroundWork = false;
  $("bar").classList.add("is-detail");
  $("back").classList.remove("hidden"); $("nav-title").classList.add("hidden");   // bar becomes ‹ title · rename
  $("detail-title-block").classList.remove("hidden"); $("detail-rename").classList.remove("hidden"); setDetailTitle(id);
  $("detail-recap").classList.toggle("hidden", !activeCapabilities().includes("host.sessions.recap.v1")); setDetailSubtitle(id);
  $("sessions").classList.add("hidden"); $("transcript").classList.remove("hidden");
  $("bottom-tabbar").classList.add("hidden");
  resetVisualCards(sameSession); $("messages").innerHTML = ""; renderConfigAffordances();
  queueItems = []; renderQueue();
  renderDriveBar("idle"); send({ type: "subscribe", sessionId: id });
  changesTree.reset();
  changesState = { comparisonRef: null, metricsAvailable: true, files: [], staged: [], unstaged: [], commits: [], truncated: false, loaded: false };
  reviewState = { sessionId: id, comments: [], sent: {}, readError: "" };
  reviewSending = null;
  prState = { pr: null, shepherd: null, shepherdLoaded: false, shipsStack: false, running: null, error: "", checksOpen: false };
  prReview = emptyPullRequestReview();
  gitState = { running: null, error: "" };
  commitView = { sha: null, files: null };
  commitMessage = null; commitMessageForm = null;
  closeCommitForm();
  renderPullRequestCard();
  renderPullRequestReview();
  watchShepherd();
  renderReviewBar();   // now, not on the next change list: that may never come, and its buttons act on this session
  fileTreeTruncatedPaths = new Set();
  detailStack = [];
  resetChangesAndFilesDOM();
  if (changesRefreshDebounceTimer) { clearTimeout(changesRefreshDebounceTimer); changesRefreshDebounceTimer = null; }
  previousChangesStreamingState = "idle";
  pendingListRefresh = false;
  pendingExpandedPathsRefresh = false;
  const summary = listedSessions.get(id);
  $("detail-tabs").classList.toggle("hidden", !summary || !summary.worktree);
  // A folder project has no git, so it has no Changes tab.
  $("tab-changes").classList.toggle("hidden", isFolderSummary(summary));
  // The session summary's changedFileCount is working-tree status only —
  // request the actual change list (comparison-ref scope, what the Changes
  // tab itself shows) so a freshly opened session's badge isn't stuck
  // showing/hiding based on a different scope until some other trigger
  // (a turn, a reconnect, a tab switch) happens to refresh it.
  if (summary && summary.worktree) requestChanges();
  updateChangesTabBadge();
  terminals.setWorktree(summary && summary.worktree ? summary.worktreeId : null);
  updateTerminalTab();
  showTab(homeTab());
  markCurrentSession();
}

// A wide window keeps the list beside the open session, so mark which row it is.
function markCurrentSession() {
  document.querySelectorAll("#session-list [data-session-id]").forEach(node => {
    node.classList.toggle("sel", node.dataset.sessionId === currentSession);
  });
}

function showTabListLevel() {
  $("changes-list").classList.remove("hidden");
  $("changes-header").classList.remove("hidden");
  $("file-list").classList.remove("hidden");
}

function showTab(name, keepDocument = false) {
  if (!wideLayout.matches && !keepDocument && !leaveFileEdit()) return;   // narrow: the editor would close
  activeTab = name;
  if (!wideLayout.matches && !keepDocument) {   // wide: a document keeps its tab in the middle
    closeDocument();
    pendingListRefresh = false;   // this switch's own fetch below covers it
    pendingExpandedPathsRefresh = false;   // ditto
  }
  for (const [id, tab] of [["tab-chat", "chat"], ["tab-changes", "changes"], ["tab-files", "files"], ["tab-terminal", "terminal"]]) {
    $(id).classList.toggle("is-active", tab === name);
    $(id).setAttribute("aria-selected", String(tab === name));
  }
  $("transcript").classList.toggle("hidden", name !== "chat" && !wideLayout.matches);   // wide: chat stays beside the panel
  $("changes").classList.toggle("hidden", name !== "changes");
  $("files").classList.toggle("hidden", name !== "files");
  if (name === "changes") requestChanges();
  // Always re-fetch on reopening (not just the first time,
  // `needsChildren(null)`) — the agent may have created, deleted, or
  // renamed files since the tree was last loaded, and there's no other
  // signal that would invalidate the cached listing otherwise.
  if (name === "files") refreshFileTree();
  $("terminal").classList.toggle("hidden", name !== "terminal");
  if (name === "terminal") terminals.show(); else terminals.hide();
}

// Drops the open diff or file. A phone does so whenever it switches tab; a wide window when another
// document replaces it, or its tab closes.
function closeDocument() {
  unfollowOpenFile();
  detailStack = [];
  clearDiff();
  $("diff-view").classList.add("hidden");
  $("file-view").classList.add("hidden");
  showTabListLevel();
  if (centerTab === "document") setCenter(terminalTitle ? "terminal" : "chat");
}

function isFolderSummary(summary) {
  return Boolean(summary && summary.worktree && summary.worktree.isFolder);
}

function requestChanges() {
  if (!currentSession || isFolderSummary(listedSessions.get(currentSession))) return;
  send({ type: "listChanges", sessionId: currentSession });
}

/// Re-requests the Files root PLUS every currently-expanded directory, so a
/// refresh doesn't collapse the tree back to just the root — `applyNodes`
/// overwrites a path's children in place, so this is safe to call whether
/// or not anything actually changed on the host.
// Set by `refreshFileTree()`; consumed by the `fileTree`/`fileTreeFailed`
// handlers once the ROOT response for that refresh comes back. See the
// `fileTree` case for why the expanded-descendant requests wait for it
// instead of going out in the same burst as the root request.
let pendingExpandedPathsRefresh = false;
// Number of expanded-directory `listFiles` requests still outstanding for
// the CURRENT refresh batch (0 when no batch is in flight), and whether any
// of them has failed so far — together these let the `fileTree`/
// `fileTreeFailed` handlers clear the shared error banner only once every
// sibling directory in the batch has resolved AND none of them failed,
// instead of one sibling's success wiping out another's still-visible
// failure.
let expandedPathsRefreshInFlight = 0;
let expandedPathsRefreshHadFailure = false;

function refreshFileTree() {
  if (!currentSession) return;
  send({ type: "listFiles", sessionId: currentSession });
  pendingExpandedPathsRefresh = true;
}

$("tab-chat").addEventListener("click", () => showTab("chat"));
$("tab-changes").addEventListener("click", () => showTab("changes"));
$("tab-files").addEventListener("click", () => showTab("files"));
$("tab-terminal").addEventListener("click", () => showTab("terminal"));

const terminals = RemoteTerminals.createTerminals({
  send,
  el: {
    listLevel: $("terminal-list-level"), list: $("terminal-list"), openButton: $("terminal-new"), error: $("terminal-error"),
    viewLevel: $("terminal-view"), back: $("terminal-back"), title: $("terminal-title"), control: $("terminal-control"),
    status: $("terminal-status"), screen: $("terminal-screen"),
  },
  keepView: () => wideLayout.matches,
  onView: title => {
    terminalTitle = title;
    if (title) setCenter("terminal");
    else if (centerTab === "terminal") setCenter(detailStack.length ? "document" : "chat");
    else renderCenterTabs();
  },
});

// The host says in its hello whether this browser is served terminals: only once its owner allowed it.
function applyActiveCapabilities() {
  terminals.setCapabilities((links.activeLink() || {}).capabilities);
  updateTerminalTab();
}

function updateTerminalTab() {
  const summary = currentSession ? listedSessions.get(currentSession) : null;
  const available = terminals.available && !!(summary && summary.worktree && summary.worktreeId);
  $("tab-terminal").classList.toggle("hidden", !available);
  if (!available && activeTab === "terminal") showTab(homeTab());
}
$("changes-refresh").addEventListener("click", requestChanges);

function renderChanges() {
  updateChangesTabBadge();
  renderReviewBar();
  renderGitBar();
  const list = $("changes-list");
  // A kept form's field that had focus gets it back once the list is drawn again.
  keptFocus = document.activeElement && document.activeElement.closest && document.activeElement.closest(".kept-form") ? document.activeElement : null;
  list.innerHTML = "";
  $("changes-summary").textContent = changesState.loaded
    ? RemoteChangesView.formatSummary({ ...changesState, upstream: upstreamState.key === upstreamKey() ? upstreamState.status : null })
    : "Loading changes…";

  if (changesState.loaded && !changesState.metricsAvailable) {
    list.append(el("p", "placeholder-card", "Change metrics are unavailable for this worktree."));
    return appendWorktreeExtras(list);
  }

  const sections = RemoteChangesView.changeSections(changesState);
  if (changesState.loaded && sections.length === 0) {
    list.append(el("p", "placeholder-card", "No changes yet."));
    return appendWorktreeExtras(list);
  }

  const git = !!gitTarget();
  for (const section of sections) {
    // The Working tree band totals its staged and unstaged files; a file in both counts once per side.
    const files = section.files || (section.commits ? [] : (changesState.staged || []).concat(changesState.unstaged || []));
    const title = sectionTitle(section.title, section.stage ? null : section.commits ? "commit" : "diff",
      section.commits ? section.commits.length : new Set(files.map(file => file.path)).size, section.commits ? null : files);
    // A truncated list doesn't name every file, so "all" would not be all.
    if (git && section.stage && !changesState.truncated) title.append(changeActions(section.stage, section.files.map(file => file.path), true));
    list.append(title);
    for (const item of RemoteChangesView.fileRows(section.files)) {
      if (item.type === "directory") {
        list.append(el("div", "change-directory", item.dir));
        continue;
      }
      const file = item.file;
      const row = document.createElement("button");
      row.type = "button";
      row.className = "change-row" + (item.dir ? " change-row-nested" : "");
      row.onclick = () => openDiff(file.path, section.stage || null);
      row.append(el("span", "change-name", item.name));
      if (file.conflict) row.append(el("span", "change-conflict", "conflict"));
      const commentCount = RemoteChangesView.fileComments(reviewState.comments, section.stage, file.path).length;
      if (commentCount) row.append(el("span", "change-comments", String(commentCount)));
      row.append(el("span", "change-status status-" + file.status, file.status));
      if (file.add || file.del) {   // a binary file has no line counts to show
        const counts = el("span", "change-counts");
        if (file.add) counts.append(el("span", "count-add", "+" + file.add));
        if (file.del) counts.append(el("span", "count-del", "−" + file.del));
        row.append(counts);
      }
      const resolvable = file.conflict && activeCapabilities().includes("host.worktrees.operations.v1");
      if (git && section.stage) {
        const item = el("div", "change-item");
        item.append(row, resolvable ? conflictActions(file) : changeActions(section.stage, [file.path], false));
        list.appendChild(item);
      } else {
        list.appendChild(row);
      }
    }
    for (const commit of section.commits || []) {
      // Older peers list commits without their full SHA, which reading a commit's files needs.
      const row = document.createElement(commit.sha ? "button" : "div");
      row.className = "commit-row";
      if (commit.sha) {
        row.type = "button";
        row.setAttribute("aria-expanded", String(commitView.sha === commit.sha));
        row.onclick = () => toggleCommit(commit.sha);
      }
      row.append(el("code", "commit-sha", commit.shortSha), el("span", "commit-subject", commit.subject), el("span", "commit-author", commit.author));
      const counts = el("span", "change-counts");
      counts.append(el("span", "count-add", "+" + (commit.add || 0)), el("span", "count-del", "−" + (commit.del || 0)));
      row.append(counts);
      list.appendChild(row);
      if (commit.sha && commitView.sha === commit.sha) appendCommitFiles(list, commit.sha);
    }
  }

  const notice = RemoteChangesView.truncationNotice(changesState.truncated, "files");
  if (notice) list.append(el("p", "placeholder-card", notice));
  if (changesState.commitsTruncated) list.append(el("p", "placeholder-card", "Commit list truncated — showing the first 100 commits."));
  appendWorktreeExtras(list);
}

let keptFocus = null;

// A section's header, as the Mac's right pane draws it: a band with the section's icon, its name, a
// count and the line totals. `icon` null makes a plain sub-header (Staged, Unstaged).
const sectionIcons = {
  diff: '<path d="M4 13V5.5M4 5.5L2 7.5M4 5.5L6 7.5M12 3v7.5M12 10.5l2-2M12 10.5l-2-2"/>',
  commit: '<circle cx="8" cy="8" r="2.5"/><path d="M1.5 8h4M10.5 8h4"/>',
  stash: '<path d="M2.5 4.5h11v3h-11zM3.5 7.5v5h9v-5M6.5 10h3"/>',
  checkpoint: '<path d="M2.5 8a5.5 5.5 0 1 0 1.6-3.9M2.5 2.5v2.5H5M8 5v3l2 1.5"/>',
  stack: '<path d="M8 2.5l5.5 3-5.5 3-5.5-3zM2.5 8.5l5.5 3 5.5-3M2.5 11l5.5 3 5.5-3"/>',
};
function sectionTitle(text, icon, count, files) {
  const title = el("h2", "changes-section-title " + (icon ? "is-band" : "is-sub"));
  if (icon) {
    const svg = el("span", "section-icon");
    svg.innerHTML = `<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${sectionIcons[icon]}</svg>`;
    title.append(svg);
  }
  title.append(el("span", "section-name", text));
  if (icon && count) title.append(el("span", "section-count", String(count)));
  const add = (files || []).reduce((sum, file) => sum + (file.add || 0), 0);
  const del = (files || []).reduce((sum, file) => sum + (file.del || 0), 0);
  if (icon && (add || del)) {
    const stats = el("span", "section-stats change-counts");
    stats.append(el("span", "count-add", "+" + add), el("span", "count-del", "−" + del));
    title.append(stats);
  }
  return title;
}

// The session worktree's branch against its upstream, as last fetched; the host never fetches for it.
let upstreamState = { key: null, status: null };
function upstreamKey() {
  const target = sessionWorktree();
  return target && activeCapabilities().includes("host.worktrees.upstream.v1") ? currentSession + "|" + target.worktree.path : null;
}
async function loadUpstream() {
  const key = upstreamKey();
  if (!key) return;
  const result = await hostRequest({ upstreamStatus: { worktree: sessionWorktree().worktree } });
  if (upstreamKey() !== key || !result || !result.upstreamStatus) return;   // a failed read keeps the last one
  upstreamState = { key, status: result.upstreamStatus.status || null };
  renderChanges();
}

// The commit whose files show under its row, and those files once read: an array, or { error }.
let commitView = { sha: null, files: null };
function isCommitStage(stage) { return typeof stage === "string" && stage.startsWith("commit:"); }

// ---- Editing a branch commit's message, as the Mac's commit editor does: the host rewrites it and replays
// the commits above it. message: null, or { sha, subject, body, loading, error } while its form is open.
let commitMessage = null;
let commitMessageForm = null;   // kept across the list's redraws, so typing keeps its place

function commitEditable() {
  return activeCapabilities().includes("host.worktrees.commitEdit.v1") && !!gitTarget();
}

async function openCommitMessage(sha) {
  const target = gitTarget();
  if (!target) return;
  const draft = commitMessage = { sha, subject: "", body: "", loading: true, error: "" };
  commitMessageForm = null;
  renderChanges();
  const result = await hostRequest({ commitDetails: { worktree: target.worktree, sha } });
  if (commitMessage !== draft) return;   // closed or reopened since: a later read owns the form
  const details = result && result.commitDetails && result.commitDetails.details;
  const info = details && details.info;
  if (!info) Object.assign(commitMessage, { loading: false, error: hostFailure(result) || "Could not read this commit." });
  // The subject as written, with its conventional prefix.
  else Object.assign(commitMessage, { loading: false, subject: info.rawSubject || info.subject || "", body: details.body || "" });
  commitMessageForm = null;
  renderChanges();
  commitMessageForm?.querySelector("input")?.focus();
}

async function saveCommitMessage() {
  const draft = commitMessage;
  if (!draft || draft.loading || gitState.running || !draft.subject.trim()) return;
  const done = await runGit({ editCommit: { sha: draft.sha, edit: { message: { subject: draft.subject.trim(), body: draft.body.trim() } }, comparisonMode: null } });
  if (commitMessage !== draft) return;
  if (done) { commitMessage = null; commitMessageForm = null; }   // its new SHA closes the old row
  renderChanges();
}

// Drops a file or one hunk from branch commit `sha`, as the Mac's commit editor does: the host rewrites it
// and replays the commits above it, and what was dropped is gone. Returns whether the host did it, or
// null when its user said no.
async function dropFromCommit(sha, edit, what) {
  if (!confirm(`Drop ${what} from commit ${sha.slice(0, 7)}? This rewrites the commit now, and the change is gone.`)) return null;
  const done = await runGit({ editCommit: { sha, edit, comparisonMode: null } });
  if (done && commitView.sha === sha) commitView = { sha: null, files: null };   // its new SHA is a new row
  if (done) renderChanges();
  return done;
}

function appendCommitMessageEditor(list, sha) {
  if (!commitEditable()) return;
  const draft = commitMessage && commitMessage.sha === sha ? commitMessage : null;
  if (!draft) {
    const box = el("div", "file-edit-bar");
    const edit = el("button", "change-action", "Edit message…");
    edit.type = "button";
    edit.disabled = !!gitState.running;
    edit.onclick = () => openCommitMessage(sha);
    box.append(edit);
    return list.append(box);
  }
  if (draft.loading) return list.append(el("p", "perm-meta checkpoint-note", "Loading message…"));
  if (draft.error && !commitMessageForm) return list.append(el("p", "sheet-error checkpoint-note", draft.error));
  if (!commitMessageForm) {
    const form = el("div", "git-integrate checkpoint-form kept-form commit-message-form");
    const subject = document.createElement("input");
    subject.type = "text";
    subject.setAttribute("aria-label", "Commit subject");
    subject.value = draft.subject;
    subject.oninput = () => {
      draft.subject = subject.value;
      form.querySelector(".is-primary").disabled = !!gitState.running || !draft.subject.trim();
    };
    const body = document.createElement("textarea");
    body.setAttribute("aria-label", "Commit body");
    body.rows = 4;
    body.value = draft.body;
    body.oninput = () => { draft.body = body.value; };
    const save = el("button", "review-btn is-primary", "Save");
    save.type = "button";
    save.onclick = saveCommitMessage;
    const cancel = el("button", "review-btn", "Cancel");
    cancel.type = "button";
    cancel.onclick = () => { commitMessage = null; commitMessageForm = null; renderChanges(); };
    const note = el("p", "perm-meta", "Rewrites this commit and replays the ones above it. A pushed branch needs a force push afterwards.");
    form.append(subject, body, note, save, cancel);
    commitMessageForm = form;
  }
  const save = commitMessageForm.querySelector(".is-primary");
  save.textContent = gitState.running === "editCommit" ? "Saving…" : "Save";
  save.disabled = !!gitState.running || !draft.subject.trim();
  list.append(commitMessageForm);
}

function toggleCommit(sha) {
  const open = commitView.sha !== sha;
  commitView = { sha: open ? sha : null, files: null };
  commitMessage = null; commitMessageForm = null;
  if (open) send({ type: "listCommitFiles", sessionId: currentSession, sha });
  renderChanges();
}

function appendCommitFiles(list, sha) {
  appendCommitMessageEditor(list, sha);
  const files = commitView.files;
  if (!files) list.append(el("p", "perm-meta checkpoint-note", "Loading files…"));
  else if (files.error) list.append(el("p", "sheet-error checkpoint-note", files.error));
  for (const file of Array.isArray(files) ? files : []) {
    const row = document.createElement("button");
    row.type = "button";
    row.className = "change-row change-row-nested";
    row.onclick = () => openDiff(file.path, "commit:" + sha);
    row.append(el("span", "change-name", file.renameFrom ? `${file.renameFrom} → ${file.path}` : file.path));
    row.append(el("span", "change-status status-" + file.status, file.status));
    if (file.add || file.del) {
      const counts = el("span", "change-counts");
      if (file.add) counts.append(el("span", "count-add", "+" + file.add));
      if (file.del) counts.append(el("span", "count-del", "−" + file.del));
      row.append(counts);
    }
    if (!commitEditable()) { list.append(row); continue; }
    const item = el("div", "change-item");
    const actions = el("span", "change-actions");
    const drop = el("button", "change-action is-danger", "Drop…");
    drop.type = "button";
    drop.disabled = !!gitState.running;
    drop.onclick = (event) => { event.stopPropagation(); dropFromCommit(sha, { dropFile: { path: file.path } }, file.path); };
    actions.append(drop);
    item.append(row, actions);
    list.append(item);
  }
  if (commitView.truncated) list.append(el("p", "perm-meta checkpoint-note", "Showing the first files only."));
}

function appendWorktreeExtras(list) {
  appendGGStack(list);
  appendStashes(list);
  appendCheckpoints(list);
  if (keptFocus && keptFocus.isConnected) keptFocus.focus();
  keptFocus = null;
}

// ---- Git actions on the session's worktree, as the phone offers them: no amend, no force push.

let gitState = { running: null, error: "" };   // running: the change's name while the host does it
let commitDraft = null;   // { subject, body } while the commit form is open

// The session's own worktree and the branch it was listed on, which the host checks is still checked out.
function gitTarget() {
  const caps = activeCapabilities();
  if (!caps.includes("host.worktrees.git.browser.v1") && !caps.includes("host.worktrees.git.v1")) return null;
  const own = sessionWorktree();
  const summary = own && listedSessions.get(currentSession);
  const branch = summary && summary.worktree && summary.worktree.branch;
  return own && typeof branch === "string" && branch ? { worktree: own.worktree, branch } : null;
}

// Returns whether the host did it; its refusal shows over the changes.
async function runGit(change) {
  const target = gitTarget();
  if (!target || gitState.running) return false;
  const sessionId = currentSession;
  gitState = { running: Object.keys(change)[0], error: "" };
  renderChanges();
  // Push and pull wait on the network, a commit on its hooks.
  const result = await hostRequest({ mutateWorktree: { ...target, change } }, 300000);
  if (sessionId !== currentSession) return false;
  const failure = hostFailure(result);
  gitState = { running: null, error: failure || "" };
  renderChanges();
  requestChanges();
  return !failure;
}

// Stage, Unstage and Discard for `paths` of `stage`: a file's, or its whole section's.
function changeActions(stage, paths, all) {
  const box = el("span", "change-actions" + (all ? " is-section" : ""));
  const add = (label, run, danger) => {
    const button = el("button", "change-action" + (danger ? " is-danger" : ""), label + (all ? " all" : ""));
    button.type = "button";
    button.disabled = !!gitState.running;
    button.onclick = (event) => { event.stopPropagation(); run(); };
    box.append(button);
  };
  if (stage === "staged") add("Unstage", () => runGit({ unstage: { paths } }));
  else {
    add("Stage", () => runGit({ stage: { paths } }));
    add("Discard", () => { if (confirm(discardPrompt(paths))) runGit({ discard: { paths } }); }, true);
  }
  return box;
}

// Working-tree hunks, one at a time, as the phone changes them.
function canChangeHunks(stage) {
  const caps = activeCapabilities();
  if (isCommitStage(stage)) return commitEditable();   // a branch commit's hunks can be dropped from it
  return (stage === "staged" || stage === "unstaged") && !!gitTarget()
    && (caps.includes("host.worktrees.git.browser.v1") || caps.includes("host.worktrees.hunks.v1"));
}

let hunkFailure = null;   // { path, stage, index, text } of the hunk the host last refused

function renderHunkActions(index) {
  const box = el("div", "diff-hunk-actions");
  if (!diffContext) return box;
  const { path, stage, hunks } = diffContext;
  const hunk = hunks[index];
  const run = async (action) => {
    hunkFailure = null;
    const change = { hunk: { path, stage, index, header: hunk.header, linesHash: RemoteChangesView.hunkLinesHash(hunk), action } };
    const done = runGit(change);
    refreshDiffAnnotations();   // shows the buttons disabled while it runs
    finish(await done);
  };
  const finish = (ok) => {
    if (!ok && gitState.error) hunkFailure = { path, stage, index, text: gitState.error };
    if (!isActiveDiff(path, stage)) return;
    // Its only hunk gone, the diff has nothing left to show.
    if (ok && hunks.length === 1) closeDetailLevel();
    // Either way the diff moved on: the hunk left it, or it changed under the request.
    else replayActiveDetailRequest();
  };
  const add = (label, action, danger) => {
    const button = el("button", "change-action" + (danger ? " is-danger" : ""), label);
    button.type = "button";
    button.disabled = !!gitState.running;
    button.onclick = () => run(action);
    if (danger) button.onclick = () => { if (confirm("Discard this hunk? Its changes are lost.")) run(action); };
    box.append(button);
  };
  if (isCommitStage(stage)) {
    const sha = stage.slice("commit:".length);
    const drop = el("button", "change-action is-danger", "Drop hunk…");
    drop.type = "button";
    drop.disabled = !!gitState.running;
    drop.onclick = async () => {
      hunkFailure = null;
      const done = dropFromCommit(sha, { dropHunk: { path, index, header: hunk.header } }, "this hunk");
      refreshDiffAnnotations();
      const ok = await done;
      if (ok === null) return;
      // The commit it showed is gone: the rewritten one is a new row under Changes.
      if (ok && isActiveDiff(path, stage)) return closeDetailLevel();
      finish(ok);
    };
    box.append(drop);
  } else if (stage === "staged") add("Unstage hunk", "unstage");
  else {
    add("Stage hunk", "stage");
    add("Discard hunk", "discard", true);
  }
  const failure = hunkFailure;
  if (failure && failure.path === path && failure.stage === stage && failure.index === index) {
    box.append(el("span", "diff-hunk-error", failure.text));
  }
  return box;
}

// The host restores a whole file from HEAD, so a file also staged loses that too.
function discardPrompt(paths) {
  const staged = new Set((changesState.staged || []).map(file => file.path));
  const what = paths.length === 1 ? "Discard changes to " + paths[0] + "?" : "Discard changes to " + paths.length + " files?";
  return what + (paths.some(path => staged.has(path)) ? " Their staged changes are discarded too." : "") + " This can't be undone.";
}

function renderGitBar() {
  const bar = $("git-bar");
  const shown = !!gitTarget() && changesState.loaded && !changesState.failed;
  bar.classList.toggle("hidden", !shown);
  if (!shown || (integrateDraft && integrateDraft.sessionId !== currentSession)) integrateDraft = null;
  if (!shown) return closeCommitForm();
  const actions = $("git-actions");
  actions.innerHTML = "";
  const running = gitState.running;
  const staged = (changesState.staged || []).length;
  const button = (label, name, onclick, primary) => {
    const node = el("button", "review-btn" + (primary ? " is-primary" : ""), running === name ? label.replace(/…$/, "") + "…" : label);
    node.type = "button";
    node.disabled = !!running;
    node.onclick = onclick;
    actions.append(node);
    return node;
  };
  const commit = button("Commit…", "commit", openCommitForm, true);
  commit.disabled = !!running || !staged || !!commitDraft;
  // The Mac's Prepare card words the commit button's second line so; only the wide layout shows it.
  const stagedFiles = changesState.staged || [];
  const lines = stagedFiles.reduce((sum, file) => [sum[0] + (file.add || 0), sum[1] + (file.del || 0)], [0, 0]);
  commit.append(el("span", "btn-sub desk-only", staged ? `${staged} staged · +${lines[0]} −${lines[1]}` : "0 staged"));
  if (!staged && !running) commit.title = "Stage changes to commit them.";
  button("Push", "push", () => runGit({ push: { forceWithLease: false } }));
  button("Pull", "pull", () => runGit({ pull: {} }));
  button("Fetch", "fetch", () => runGit({ fetch: {} }));
  const caps = activeCapabilities();
  const operation = changesState.operation;
  if (!operation && caps.includes("host.worktrees.integrate.v1")) {
    button("Merge…", "merge", () => openIntegrate("merge")).disabled = !!running || !!integrateDraft;
    button("Rebase…", "rebase", () => openIntegrate("rebase")).disabled = !!running || !!integrateDraft;
    if (integrateDraft) actions.append(integrateForm());
  }
  if (operation && caps.includes("host.worktrees.operations.v1")) actions.append(operationCard(operation));
  if (gitState.error) actions.append(el("p", "sheet-error", gitState.error));
  syncCommitForm();
}

// ---- Merge and rebase, and the operation they can leave paused on a conflict, as the Mac's card shows it.

let integrateDraft = null;   // { kind: "merge"|"rebase", sessionId, projectId, branch, branches, error }

function openIntegrate(kind) {
  const summary = listedSessions.get(currentSession);
  if (!summary || !summary.projectId) return;
  integrateDraft = { kind, sessionId: currentSession, projectId: summary.projectId, branch: "", branches: null, error: "" };
  send({ type: "listBranches", projectId: summary.projectId });
  renderGitBar();
}

function receiveIntegrateBranches(msg) {
  const draft = integrateDraft;
  if (!draft || draft.branches || msg.projectId !== draft.projectId) return;
  const own = (gitTarget() || {}).branch;
  draft.branches = (msg.branches || []).filter(branch => branch && branch !== own);
  draft.branch = draft.branches.includes(msg.preferredBase) ? msg.preferredBase : draft.branches[0] || "";
  if (msg.type === "branchListFailed") draft.error = msg.message || "Could not load branches.";
  else if (!draft.branches.length) draft.error = "No other branch to " + draft.kind + (draft.kind === "merge" ? " in." : " onto.");
  renderGitBar();
}

function integrateForm() {
  const draft = integrateDraft;
  const form = el("div", "git-integrate");
  form.append(el("span", "git-integrate-label", draft.kind === "merge" ? `Merge into ${(gitTarget() || {}).branch || "this branch"}:` : "Rebase onto:"));
  if (!draft.branches) form.append(el("span", "perm-meta", "Loading branches…"));
  else if (draft.branches.length) {
    const select = document.createElement("select");
    select.setAttribute("aria-label", draft.kind === "merge" ? "Branch to merge" : "Branch to rebase onto");
    for (const branch of draft.branches) select.append(new Option(branch, branch, false, branch === draft.branch));
    select.onchange = () => { draft.branch = select.value; };
    const go = el("button", "review-btn is-primary", draft.kind === "merge" ? "Merge" : "Rebase");
    go.type = "button";
    go.onclick = () => {
      integrateDraft = null;
      runGit(draft.kind === "merge" ? { merge: { branch: draft.branch } } : { rebase: { onto: draft.branch } });
    };
    form.append(select, go);
  }
  const cancel = el("button", "review-btn", "Cancel");
  cancel.type = "button";
  cancel.onclick = () => { integrateDraft = null; renderGitBar(); };
  form.append(cancel);
  if (draft.error) form.append(el("p", "sheet-error", draft.error));
  return form;
}

// Worded as the Mac's operation card words it. `operation` is the host's MergeOperation.
function operationTitle(operation) {
  const [kind] = Object.keys(operation);
  const body = operation[kind] || {};
  if (kind === "merge") return `Merging ${body.sourceBranch ? body.sourceBranch + " " : ""}into current branch`;
  if (kind === "rebase") {
    const plan = body.plan || {};
    const commits = plan.commits || [];
    const current = commits.findIndex(commit => commit.state === "current");
    const position = current >= 0 ? `commit ${current + 1} of ${commits.length}` : "in progress";
    // A rebase onto a commit names it by its full SHA.
    const onto = /^[0-9a-f]{40}$/.test(plan.ontoBranch || "") ? plan.ontoBranch.slice(0, 7) : plan.ontoBranch;
    return `Rebasing ${[plan.sourceBranch, onto && "onto " + onto].filter(Boolean).join(" ")}`.trim() + ` · ${position}`;
  }
  const verb = kind === "cherryPick" ? "Cherry-picking" : "Reverting";
  return `${verb} ${String(body.sha || "").slice(0, 7)} · ${body.summary || ""}`;
}

function operationCard(operation) {
  const [kind] = Object.keys(operation);
  const card = el("div", "git-operation");
  card.append(el("span", "git-operation-title", operationTitle(operation)));
  const conflicts = new Set([...(changesState.files || []), ...(changesState.staged || []), ...(changesState.unstaged || [])]
    .filter(file => file.conflict).map(file => file.path)).size;
  if (conflicts) card.append(el("span", "perm-meta", `Resolve ${conflicts} conflicted file${conflicts === 1 ? "" : "s"}, then continue.`));
  const buttons = el("div", "git-operation-actions");
  const add = (label, change, primary, disabled) => {
    const node = el("button", "review-btn" + (primary ? " is-primary" : ""), gitState.running === Object.keys(change)[0] ? label + "…" : label);
    node.type = "button";
    node.disabled = !!gitState.running || disabled;
    node.onclick = () => runGit(change);
    buttons.append(node);
  };
  add("Continue", { continueOperation: { kind } }, true, conflicts > 0);
  if (kind !== "merge") add("Skip", { skipOperation: { kind } });
  add("Abort", { abortOperation: { kind } });
  card.append(buttons);
  return card;
}

// A conflicted file's ways out, as the Mac's Conflicts section offers them.
function conflictActions(file) {
  const box = el("span", "change-actions");
  const path = file.path;
  const add = (label, change, danger) => {
    const button = el("button", "change-action" + (danger ? " is-danger" : ""), label);
    button.type = "button";
    button.disabled = !!gitState.running;
    button.onclick = (event) => { event.stopPropagation(); runGit(change); };
    box.append(button);
  };
  switch (file.conflict) {
    case "bothModified": case "bothAdded":
      add("Use ours", { useOurs: { path } });
      add("Use theirs", { useTheirs: { path } });
      break;
    case "addedByUs": add("Keep ours", { useOurs: { path } }); break;
    case "addedByThem": add("Keep theirs", { useTheirs: { path } }); break;
    case "deletedByUs": add("Keep theirs", { useTheirs: { path } }); add("Keep deleted", { keepDeleted: { path } }, true); break;
    case "deletedByThem": add("Keep ours", { useOurs: { path } }); add("Keep deleted", { keepDeleted: { path } }, true); break;
    case "bothDeleted": add("Keep deleted", { keepDeleted: { path } }, true); break;
  }
  if (file.conflict !== "bothDeleted") add("Mark resolved", { markResolved: { path } });
  return box;
}

// ---- The session worktree's gg stack, as the Mac's stack drawer shows a host's: its entries and their
// pull requests, Sync and Rebase (Continue and Abort while paused), Land up to an entry, and Reorder.

// read: the host's HostGGStackRead. running: "sync", "rebase", … , "land:<id>" or "reorder". order: the
// entries bottom first while a reorder is being arranged.
let ggState = { key: null, read: null, readError: "", loading: false, reload: false, refreshing: false, running: null, error: "", order: null };

function ggKey() {
  const target = gitTarget();
  return target && activeCapabilities().includes("host.worktrees.ggStack.v1") ? currentSession + "|" + target.worktree.path : null;
}

async function loadGGStack(refresh) {
  const key = ggKey();
  if (!key) return;
  if (ggState.key !== key) Object.assign(ggState, { key, read: null, readError: "", loading: false, reload: false, refreshing: false, running: null, error: "", order: null });
  refresh = refresh || !ggState.read;   // the first read shows the pull requests too
  if (ggState.loading) { ggState.reload = refresh || ggState.reload || "local"; return; }
  ggState.loading = true;
  ggState.reload = false;
  ggState.refreshing = refresh;
  if (refresh && (ggState.read || ggState.readError)) renderChanges();   // the first read draws nothing until it lands
  const result = await hostRequest({ ggStack: { worktree: gitTarget().worktree, refresh } }, refresh ? 120000 : 30000);
  if (ggState.key !== key) return;
  Object.assign(ggState, { loading: false, refreshing: false });
  const read = result && result.ggStack && result.ggStack.read;
  // A failed read keeps the section, with what it last showed, so Refresh can try again.
  ggState.readError = read ? "" : hostFailure(result) || "Could not read the gg stack.";
  if (read) {
    if (!refresh && read.stack) read.stack = RemoteChangesView.ggWithRemoteMetadata(read.stack, ggState.read && ggState.read.stack);
    ggState.read = read;
    // A draft order is of the stack it was made from: a pause, a missing stack or other entries end it.
    if (ggState.order && !RemoteChangesView.ggOrderStillFits(ggState.order, read)) ggState.order = null;
  }
  if (ggState.reload) return loadGGStack(ggState.reload === true);
  renderChanges();
}

async function runGGStackRequest(running, request) {
  const key = ggState.key;
  Object.assign(ggState, { running, error: "" });
  renderChanges();
  // gg pushes, merges and talks to the code host: far longer than a read.
  const result = await hostRequest(request, 600000);
  if (ggState.key !== key) return;
  Object.assign(ggState, { running: null, error: result && result.done ? "" : hostFailure(result) || "The host's answer couldn't be read." });
  if (!ggState.error) ggState.order = null;
  requestChanges();   // a pause, a pushed stack or a rebase show in both
  loadGGStack(true);
}

function ggStackRequest(verb, fields) {
  return { [verb]: { worktree: gitTarget().worktree, stackName: ggState.read.stack ? ggState.read.stack.name : "", ...fields } };
}

function ggEntryStatus(entry) {
  if (entry.prNumber == null) return null;
  const parts = ["#" + entry.prNumber + (entry.prState ? " " + entry.prState : "")];
  if (entry.ciStatus && entry.ciStatus !== "unknown") parts.push("CI " + entry.ciStatus);
  if (entry.approved) parts.push("approved");
  return parts.join(" · ");
}

function ggLand(stack, entry) {
  const scope = RemoteChangesView.ggLandScope(stack, entry);
  const merges = `${scope.length} pull request${scope.length === 1 ? "" : "s"}`;
  if (!confirm(`Land the stack up to and including “${entry.title}”? The host merges ${merges} from the bottom of the stack.`)) return;
  runGGStackRequest("land:" + RemoteChangesView.ggEntryID(entry), ggStackRequest("ggStackLand", { through: RemoteChangesView.ggEntryID(entry), scope }));
}

function ggStartReorder(stack) {
  if (!stack.entries.every(entry => entry.ggId)) {
    ggState.error = "Every stack commit needs a GG ID before it can be reordered.";
    return renderChanges();
  }
  ggState.order = [...stack.entries].sort((a, b) => a.position - b.position);
  renderChanges();
}

// Moves an entry one place, never past a merged one: those stay where they are.
function ggMove(index, by) {
  const order = ggState.order, other = index + by;
  if (!order[other] || order[index].prState === "merged" || order[other].prState === "merged") return;
  [order[index], order[other]] = [order[other], order[index]];
  renderChanges();
}

function appendGGStack(list) {
  const key = ggKey();
  if (!key) return;
  if (ggState.key !== key) { loadGGStack(false); return; }
  const read = ggState.read;
  if (!ggState.readError && !(read && (read.stack || read.problem || read.isPaused))) return;
  const stack = read && read.stack, paused = !!read && read.isPaused === true, running = ggState.running;
  const caps = activeCapabilities();
  const title = sectionTitle(stack ? "Stack " + stack.name : "gg stack", "stack");
  const summary = paused ? "paused" : stack ? `${stack.entries.filter(entry => entry.prState === "merged").length}/${stack.totalCommits} merged` : "unavailable";
  title.append(el("span", "checkpoint-meta gg-summary", summary));
  const box = el("span", "change-actions is-section");
  const refresh = el("button", "change-action", ggState.refreshing ? "Refreshing…" : "Refresh");
  refresh.type = "button";
  refresh.title = "Refresh stack and PR status";
  refresh.disabled = ggState.refreshing;
  refresh.onclick = () => loadGGStack(true);
  box.append(refresh);
  title.append(box);
  list.append(title);
  if (paused) list.append(el("p", "perm-meta checkpoint-note", "A gg operation is paused on conflicts. Resolve them in the changes list, then Continue, or Abort to roll back."));
  if (ggState.readError) list.append(el("p", "sheet-error checkpoint-note", ggState.readError));
  if (read && read.problem) list.append(el("p", "sheet-error checkpoint-note", read.problem));
  if (ggState.error) list.append(el("p", "sheet-error checkpoint-note", ggState.error));
  if (!stack) return read && appendGGActions(list, read);
  if (stack.behindBase > 0) list.append(el("p", "perm-meta checkpoint-note", `${stack.behindBase} behind ${stack.base}`));
  const lands = caps.includes("host.worktrees.ggStackLand.v1") && !paused;
  const order = ggState.order;
  (order || stack.entries).forEach((entry, index) => {
    const row = el("div", "checkpoint-row gg-entry" + (entry.isCurrent ? " is-current" : ""));
    const text = el("span", "checkpoint-text");
    text.append(el("span", "checkpoint-label", entry.title), el("span", "checkpoint-meta", [String(entry.position), ggEntryStatus(entry)].filter(Boolean).join(" · ")));
    text.title = entry.title;
    const actions = el("span", "change-actions");
    const add = (label, run, disabled) => {
      const button = el("button", "change-action", label);
      button.type = "button";
      button.disabled = !!running || disabled;
      button.onclick = run;
      actions.append(button);
    };
    if (order) {
      add("↑", () => ggMove(index, -1), index === 0 || entry.prState === "merged" || order[index - 1].prState === "merged");
      add("↓", () => ggMove(index, 1), index === order.length - 1 || entry.prState === "merged" || order[index + 1].prState === "merged");
    } else if (lands && RemoteChangesView.ggLandable(stack, entry)) {
      add(running === "land:" + RemoteChangesView.ggEntryID(entry) ? "Landing…" : "Land", () => ggLand(stack, entry));
      actions.lastChild.title = "Merge this pull request and every one below it";
    }
    row.append(text, actions);
    list.append(row);
  });
  appendGGActions(list, read);
}

function appendGGActions(list, read) {
  const caps = activeCapabilities(), stack = read.stack, running = ggState.running;
  const buttons = el("div", "git-operation-actions gg-actions");
  const add = (label, busyLabel, run, primary) => {
    const button = el("button", "review-btn" + (primary ? " is-primary" : ""), running === busyLabel[0] ? busyLabel[1] : label);
    button.type = "button";
    button.disabled = !!running;
    button.onclick = run;
    buttons.append(button);
  };
  if (ggState.order) {
    const ids = ggState.order.map(RemoteChangesView.ggEntryID);
    const changed = ids.join() !== [...stack.entries].sort((a, b) => a.position - b.position).map(RemoteChangesView.ggEntryID).join();
    add("Apply order", ["reorder", "Reordering…"], () => runGGStackRequest("reorder", ggStackRequest("ggStackReorder", { order: ids })), true);
    buttons.lastChild.disabled = !!running || !changed;
    add("Cancel", [], () => { ggState.order = null; renderChanges(); });
  } else {
    if (caps.includes("host.worktrees.ggStackActions.v1")) {
      const offered = read.isPaused === true ? ["continueOperation", "abortOperation"] : !stack ? [] : stack.behindBase > 0 ? ["sync", "rebase"] : ["sync"];
      const names = { sync: ["Sync", "Syncing…"], rebase: ["Rebase", "Rebasing…"], continueOperation: ["Continue", "Continuing…"], abortOperation: ["Abort", "Aborting…"] };
      for (const action of offered) {
        add(names[action][0], [action, names[action][1]], () => runGGStackRequest(action, ggStackRequest("ggStackAction", { action })));
      }
    }
    if (caps.includes("host.worktrees.ggStackLand.v1") && read.isPaused !== true && stack && stack.entries.length > 1) {
      add("Reorder…", [], () => ggStartReorder(stack));
    }
  }
  if (buttons.childElementCount) list.append(buttons);
}

// ---- Stashes of the session's repository, as the Mac's Stashes list offers them: stash the changes,
// look through a stash's files and diffs, apply, pop or drop one.

// open: the sha of the stash whose files show. draft: { message, untracked } while the form is open.
let stashState = { key: null, stashes: null, loading: false, reload: false, error: "", open: null, files: null, draft: null };
let stashFormNode = null;   // kept across the list's redraws

// HostWorktreeChange's apply, pop and drop take the stash unlabeled.
function stashChangeRef(stash) { return { _0: { ref: stash.ref, sha: stash.sha } }; }
function isStashStage(stage) { return typeof stage === "string" && stage.startsWith("stash:"); }

function stashKey() {
  const target = gitTarget();
  return target && activeCapabilities().includes("host.worktrees.stash.v1") ? currentSession + "|" + target.worktree.path : null;
}

async function loadStashes() {
  const key = stashKey();
  if (!key) return;
  // Another worktree's reads still in flight land nowhere: they check the key.
  if (stashState.key !== key) Object.assign(stashState, { key, stashes: null, loading: false, reload: false, error: "", open: null, files: null, draft: null });
  if (stashState.loading) { stashState.reload = true; return; }
  stashState.loading = true;
  stashState.reload = false;
  const result = await hostRequest({ listStashes: { worktree: gitTarget().worktree } });
  if (stashState.key !== key) return;
  stashState.loading = false;
  if (stashState.reload) return loadStashes();
  const stashes = result && result.stashes && result.stashes.stashes;
  stashState.error = stashes ? "" : hostFailure(result) || "Could not list stashes.";
  if (stashes) {
    stashState.stashes = stashes;
    // Stash refs shift as stashes come and go; the sha names one.
    if (stashState.open && !stashes.some(stash => stash.sha === stashState.open)) Object.assign(stashState, { open: null, files: null });
  }
  renderChanges();
}

async function toggleStash(stash) {
  if (stashState.open === stash.sha) {
    Object.assign(stashState, { open: null, files: null });
    return renderChanges();
  }
  const key = stashState.key;
  Object.assign(stashState, { open: stash.sha, files: null });
  renderChanges();
  const result = await hostRequest({ stashFiles: { worktree: gitTarget().worktree, stash: { ref: stash.ref, sha: stash.sha } } });
  if (stashState.key !== key || stashState.open !== stash.sha) return;
  const files = result && result.stashFiles && result.stashFiles.files;
  stashState.files = files || { error: hostFailure(result) || "Could not read the stash's files." };
  renderChanges();
}

let stashDiffRead = 0;   // only the latest read lands: a reconnect replays one while the first may still time out

async function loadStashDiff(path, stage) {
  const read = ++stashDiffRead;
  const stash = (stashState.stashes || []).find(entry => "stash:" + entry.sha === stage);
  if (!stash || !gitTarget()) {
    clearDiff();
    $("diff-rows").append(el("p", "placeholder-card", "This stash is gone."));
    return;
  }
  const result = await hostRequest({ stashDiff: { worktree: gitTarget().worktree, stash: { ref: stash.ref, sha: stash.sha }, path } });
  if (read !== stashDiffRead || !isActiveDiff(path, stage)) return;
  const diff = result && result.diff && result.diff.diff;
  if (diff) return renderDiff(path, stage, diff.hunks || [], !!diff.truncated, diff.note || null);
  clearDiff();
  $("diff-rows").append(el("p", "placeholder-card", hostFailure(result) || "Could not read this diff."));
}

async function runStashChange(change) {
  const ok = await runGit(change);   // its change list lists the stashes again
  if (ok) stashState.draft = null;
  renderChanges();
}

// Built once when it opens, so the list's redraws never take the message being typed.
function stashForm() {
  const draft = () => stashState.draft;
  const form = el("div", "git-integrate checkpoint-form kept-form");
  const input = document.createElement("input");
  input.type = "text";
  input.placeholder = "Message (optional)";
  input.setAttribute("aria-label", "Stash message");
  input.value = draft().message;
  input.oninput = () => { draft().message = input.value; };
  const untracked = el("label", "stash-untracked");
  const box = document.createElement("input");
  box.type = "checkbox";
  box.checked = draft().untracked;
  box.onchange = () => { draft().untracked = box.checked; };
  untracked.append(box, document.createTextNode("Include untracked"));
  const save = el("button", "review-btn is-primary", "Stash");
  save.type = "button";
  save.onclick = () => runStashChange({ stash: { message: draft().message.trim(), includeUntracked: draft().untracked } });
  input.onkeydown = (event) => { if (event.key === "Enter" && !save.disabled) save.onclick(); };
  const cancel = el("button", "review-btn", "Cancel");
  cancel.type = "button";
  cancel.onclick = () => { stashState.draft = null; renderChanges(); };
  form.append(input, untracked, save, cancel);
  return form;
}

function stashRow(stash) {
  const running = !!gitState.running;
  const item = el("div", "checkpoint-item");
  const row = el("div", "checkpoint-row");
  const text = document.createElement("button");
  text.type = "button";
  text.className = "checkpoint-text stash-toggle";
  text.setAttribute("aria-expanded", String(stashState.open === stash.sha));
  text.onclick = () => toggleStash(stash);
  text.append(el("span", "checkpoint-label", stash.subject || stash.ref), el("span", "checkpoint-meta", [stash.ref, stash.relativeTime].filter(Boolean).join(" · ")));
  text.title = stash.subject || stash.ref;
  const actions = el("span", "change-actions");
  const add = (label, run, danger) => {
    const button = el("button", "change-action" + (danger ? " is-danger" : ""), label);
    button.type = "button";
    button.disabled = running;
    button.onclick = run;
    actions.append(button);
  };
  add("Apply", () => runStashChange({ applyStash: stashChangeRef(stash) }));
  add("Pop", () => runStashChange({ popStash: stashChangeRef(stash) }));
  add("Drop", () => {
    if (confirm(`Drop ${stash.ref}, “${stash.subject}”? It can't be brought back from here.`)) runStashChange({ dropStash: stashChangeRef(stash) });
  }, true);
  row.append(text, actions);
  item.append(row);
  if (stashState.open === stash.sha) {
    const files = stashState.files;
    if (!files) item.append(el("p", "perm-meta checkpoint-note", "Loading files…"));
    else if (files.error) item.append(el("p", "sheet-error checkpoint-note", files.error));
    for (const file of Array.isArray(files) ? files : []) {
      const fileRow = document.createElement("button");
      fileRow.type = "button";
      fileRow.className = "change-row change-row-nested";
      fileRow.onclick = () => openDiff(file.path, "stash:" + stash.sha);
      fileRow.append(el("span", "change-name", file.path));
      fileRow.append(el("span", "change-status status-" + file.status, file.isUntracked ? "untracked" : file.status));
      if (file.add || file.del) {
        const counts = el("span", "change-counts");
        if (file.add) counts.append(el("span", "count-add", "+" + file.add));
        if (file.del) counts.append(el("span", "count-del", "−" + file.del));
        fileRow.append(counts);
      }
      item.append(fileRow);
    }
  }
  return item;
}

function appendStashes(list) {
  const key = stashKey();
  if (!key) return;
  if (stashState.key !== key) { loadStashes(); return; }
  const title = sectionTitle("Stashes", "stash", stashState.stashes && stashState.stashes.length);
  if (stashState.draft === null) {
    const box = el("span", "change-actions is-section");
    const button = el("button", "change-action", "Stash changes");
    button.type = "button";
    button.disabled = !!gitState.running;
    button.onclick = () => { stashState.draft = { message: "", untracked: true }; renderChanges(); stashFormNode?.querySelector("input").focus(); };
    box.append(button);
    title.append(box);
  }
  list.append(title);
  if (stashState.draft === null) stashFormNode = null;
  else {
    stashFormNode = stashFormNode || stashForm();
    const save = stashFormNode.querySelector(".is-primary");
    save.textContent = gitState.running === "stash" ? "Stashing…" : "Stash";
    save.disabled = !!gitState.running;
    list.append(stashFormNode);
  }
  if (stashState.error) list.append(el("p", "sheet-error", stashState.error));
  if (!stashState.stashes) list.append(el("p", "perm-meta checkpoint-note", "Loading stashes…"));
  else if (!stashState.stashes.length) list.append(el("p", "perm-meta checkpoint-note", "No stashes."));
  for (const stash of stashState.stashes || []) list.append(stashRow(stash));
}

// ---- Checkpoints of the session's worktree, as the Mac's Checkpoints list offers them: save one,
// restore one after previewing what it changes, delete one, recover an interrupted restore.

// One object for the page's life, changed in place: the kept name field's handlers hold it.
// key: the session and worktree the list belongs to. draft: the label being typed, or null.
// preview: the host's restore preview, with `selected` group ids, shown under its checkpoint.
let checkpointState = { key: null, catalog: null, interrupted: false, loading: false, running: null, draft: null, preview: null, selected: null, error: "", note: "" };

function checkpointKey() {
  const target = gitTarget();
  return target && activeCapabilities().includes("host.worktrees.checkpoints.v1") ? currentSession + "|" + target.worktree.path : null;
}

async function loadCheckpoints() {
  const key = checkpointKey();
  if (!key) return;
  // Another worktree's requests still in flight land nowhere: they check the key.
  if (checkpointState.key !== key) Object.assign(checkpointState, { key, catalog: null, interrupted: false, loading: false, reload: false, running: null, draft: null, preview: null, selected: null, error: "", note: "" });
  // One read at a time; one asked for meanwhile runs after it, so a change it missed still lands.
  if (checkpointState.loading) { checkpointState.reload = true; return; }
  checkpointState.loading = true;
  checkpointState.reload = false;
  const result = await hostRequest({ listCheckpoints: { worktree: gitTarget().worktree } });
  if (checkpointState.key !== key) return;
  checkpointState.loading = false;
  if (checkpointState.reload) return loadCheckpoints();
  const listed = result && result.checkpoints;
  if (listed) {
    checkpointState.catalog = listed.catalog;
    checkpointState.interrupted = !!listed.interruptedRestore;
  } else checkpointState.error = hostFailure(result) || "Could not list checkpoints.";
  renderChanges();
}

// Runs one checkpoint change; true once the host did it. A restore can take a while on a big worktree.
async function runCheckpointChange(change, note) {
  const key = checkpointState.key;
  const target = gitTarget();
  if (!target || checkpointState.running || checkpointKey() !== key) return false;
  Object.assign(checkpointState, { running: Object.keys(change)[0], error: "", note: "" });
  renderChanges();
  const result = await hostRequest({ mutateWorktree: { ...target, change } }, 300000);
  if (checkpointState.key !== key) return false;
  const failure = hostFailure(result);
  Object.assign(checkpointState, { running: null, error: failure || "", note: failure ? "" : note });
  if (!failure) { checkpointState.draft = null; checkpointState.preview = null; }
  renderChanges();
  requestChanges();   // its answer lists the checkpoints again
  return !failure;
}

async function previewCheckpointRestore(id) {
  const key = checkpointState.key;
  Object.assign(checkpointState, { running: "preview", preview: null, error: "", note: "" });
  renderChanges();
  const result = await hostRequest({ checkpointRestorePreview: { worktree: gitTarget().worktree, id } }, 120000);
  if (checkpointState.key !== key) return;
  const preview = result && result.checkpointRestorePreview && result.checkpointRestorePreview.preview;
  checkpointState.running = null;
  if (preview) {
    checkpointState.preview = preview;
    checkpointState.selected = new Set(preview.selectedGroupIDs || []);
  } else checkpointState.error = hostFailure(result) || "Could not preview the restore.";
  renderChanges();
}

// Worded as CheckpointRestoreBlocker's description.
const checkpointBlockers = {
  interruptedRestore: "An interrupted checkpoint restore needs recovery.",
  lineageMismatch: "The worktree identity no longer matches this checkpoint.",
  changedHEAD: "HEAD has changed since this checkpoint was captured.",
  gitOperation: "Finish the current Git operation before restoring.",
  indexLock: "The Git index is locked.",
  otherGitMutation: "Another Git mutation is active.",
  activeSession: "Stop active terminal and agent sessions before restoring.",
};

// What restoring a group does to its working-tree files, in a word each.
function checkpointGroupEffect(group) {
  const words = (group.effects || []).filter(effect => effect.layer && "worktree" in effect.layer).map(effect => {
    if (effect.removesUntrackedFile) return "removed";
    const before = effect.before && effect.before.kind, after = effect.after && effect.after.kind;
    if (before === after && JSON.stringify(effect.before) === JSON.stringify(effect.after)) return null;
    return after === "absent" ? "deleted" : before === "absent" ? "brought back" : "changed";
  }).filter(Boolean);
  return [...new Set(words)].join(", ") || "staging only";
}

function checkpointRow(summary) {
  const state = checkpointState;
  const busy = !!state.running || state.interrupted;
  const item = el("div", "checkpoint-item");
  const row = el("div", "checkpoint-row");
  // Seconds since 2001, as Foundation encodes a Date.
  const when = RemoteRepoFilter.relativeTimeShort((summary.createdAt + 978307200) * 1000, Date.now());
  const files = (summary.stagedFileCount || 0) + (summary.unstagedFileCount || 0) + (summary.untrackedFileCount || 0);
  const meta = [summary.kind === "automatic" ? "auto" : summary.kind === "recovery" ? "before a restore" : null, when,
    `${files} file${files === 1 ? "" : "s"}`].filter(Boolean).join(" · ");
  const text = el("span", "checkpoint-text");
  text.append(el("span", "checkpoint-label", summary.label), el("span", "checkpoint-meta", summary.unavailableReason || meta));
  text.title = summary.label;
  const actions = el("span", "change-actions");
  const add = (label, run, danger) => {
    const button = el("button", "change-action" + (danger ? " is-danger" : ""), label);
    button.type = "button";
    button.disabled = busy;
    button.onclick = run;
    actions.append(button);
  };
  if (!summary.unavailableReason) add(state.running === "preview" && state.previewing === summary.id ? "Checking…" : "Restore…", () => {
    checkpointState.previewing = summary.id;
    previewCheckpointRestore(summary.id);
  });
  add("Delete", () => {
    if (confirm(`Delete the checkpoint “${summary.label}”?`)) runCheckpointChange({ deleteCheckpoint: { id: summary.id } }, "");
  }, true);
  row.append(text, actions);
  item.append(row);
  if (state.preview && state.preview.checkpointID === summary.id) item.append(checkpointRestoreCard(state.preview));
  return item;
}

function checkpointRestoreCard(preview) {
  const state = checkpointState;
  const card = el("div", "checkpoint-restore");
  const groups = preview.groups || [];
  if (!groups.length) card.append(el("span", "perm-meta", "The worktree already matches this checkpoint."));
  for (const group of groups) {
    const label = el("label", "checkpoint-group");
    const box = document.createElement("input");
    box.type = "checkbox";
    box.checked = state.selected.has(group.id);
    box.disabled = !!state.running;
    box.onchange = () => { box.checked ? state.selected.add(group.id) : state.selected.delete(group.id); renderChanges(); };
    const path = group.renameSource ? `${group.renameSource} → ${group.primaryPath}` : group.primaryPath;
    label.append(box, el("span", "checkpoint-group-path", path), el("span", "checkpoint-meta", checkpointGroupEffect(group)));
    card.append(label);
  }
  const blocker = preview.blocker && (checkpointBlockers[preview.blocker] || "The checkpoint is unavailable or has missing or corrupt data.");
  card.append(el("span", "perm-meta", blocker || "Alas saves a checkpoint of the worktree first, so the restore can be undone."));
  const buttons = el("div", "git-operation-actions");
  const restore = el("button", "review-btn is-primary", state.running === "restoreCheckpoint" ? "Restoring…" : "Restore");
  restore.type = "button";
  restore.disabled = !!state.running || !!blocker || !state.selected.size;
  restore.onclick = () => runCheckpointChange(
    { restoreCheckpoint: { id: preview.checkpointID, groupIDs: [...state.selected], fingerprint: preview.currentFingerprint } },
    `Restored “${preview.checkpointLabel}”.`);
  const cancel = el("button", "review-btn", "Cancel");
  cancel.type = "button";
  cancel.disabled = !!state.running;
  cancel.onclick = () => { checkpointState.preview = null; renderChanges(); };
  buttons.append(restore, cancel);
  card.append(buttons);
  return card;
}

let checkpointFormNode = null;   // kept across the list's redraws

// Built once when it opens, so the list's redraws never take the label being typed.
function checkpointForm() {
  const state = checkpointState;
  const form = el("div", "git-integrate checkpoint-form kept-form");
  const input = document.createElement("input");
  input.type = "text";
  input.maxLength = 120;
  input.placeholder = "Checkpoint name";
  input.setAttribute("aria-label", "Checkpoint name");
  input.value = state.draft;
  input.oninput = () => { state.draft = input.value; save.disabled = !!state.running || !input.value.trim(); };
  const save = el("button", "review-btn is-primary", state.running === "createCheckpoint" ? "Saving…" : "Save");
  save.type = "button";
  save.disabled = !!state.running || !state.draft.trim();
  save.onclick = () => runCheckpointChange({ createCheckpoint: { label: state.draft.trim() } }, "");
  input.onkeydown = (event) => { if (event.key === "Enter" && !save.disabled) save.onclick(); };
  const cancel = el("button", "review-btn", "Cancel");
  cancel.type = "button";
  cancel.onclick = () => { state.draft = null; renderChanges(); };
  form.append(input, save, cancel);
  return form;
}

function appendCheckpoints(list) {
  const key = checkpointKey();
  if (!key) return;
  if (checkpointState.key !== key) { loadCheckpoints(); return; }
  const state = checkpointState;
  const title = sectionTitle("Checkpoints", "checkpoint");
  if (state.draft === null) {
    const save = el("span", "change-actions is-section");
    const button = el("button", "change-action", "Save checkpoint");
    button.type = "button";
    button.disabled = !!state.running || state.interrupted;
    button.onclick = () => { checkpointState.draft = ""; renderChanges(); checkpointFormNode?.querySelector("input").focus(); };
    save.append(button);
    title.append(save);
  }
  list.append(title);
  if (state.draft === null) checkpointFormNode = null;
  else {
    checkpointFormNode = checkpointFormNode || checkpointForm();
    const save = checkpointFormNode.querySelector(".is-primary");
    save.textContent = state.running === "createCheckpoint" ? "Saving…" : "Save";
    save.disabled = !!state.running || !state.draft.trim();
    list.append(checkpointFormNode);
  }
  if (state.interrupted) {
    const card = el("div", "git-operation");
    card.append(el("span", "git-operation-title", "A checkpoint restore was interrupted"),
      el("span", "perm-meta", "Recover returns the worktree to how it was before that restore. Checkpoints can't be saved or restored until then."));
    if (activeCapabilities().includes("host.worktrees.checkpointRecovery.v1")) {
      const buttons = el("div", "git-operation-actions");
      const recover = el("button", "review-btn is-primary", state.running === "recoverCheckpointRestore" ? "Recovering…" : "Recover");
      recover.type = "button";
      recover.disabled = !!state.running;
      recover.onclick = () => runCheckpointChange({ recoverCheckpointRestore: {} }, "Recovered the interrupted restore.");
      buttons.append(recover);
      card.append(buttons);
    }
    list.append(card);
  }
  if (state.error) list.append(el("p", "sheet-error", state.error));
  if (state.note) list.append(el("p", "perm-meta checkpoint-note", state.note));
  const summaries = (state.catalog && state.catalog.summaries) || [];
  if (!state.catalog) list.append(el("p", "perm-meta checkpoint-note", "Loading checkpoints…"));
  else if (!summaries.length) list.append(el("p", "perm-meta checkpoint-note", "No checkpoints yet."));
  for (const summary of summaries) list.append(checkpointRow(summary));
}

// Built once when it opens, so the list's redraws never take what's being typed.
function openCommitForm() {
  if (commitDraft) return;
  commitDraft = { subject: "", body: "" };
  const form = $("git-commit");
  form.innerHTML = "";
  const subject = document.createElement("input");
  subject.type = "text";
  subject.placeholder = "Summary";
  subject.id = "git-commit-subject";
  const body = document.createElement("textarea");
  body.rows = 3;
  body.placeholder = "Description (optional)";
  const cancel = el("button", "review-btn", "Cancel");
  const go = el("button", "review-btn is-primary", "Commit");
  go.id = "git-commit-go";
  cancel.type = go.type = "button";
  // As the phone's does, the host's AI tool replaces what is there.
  const write = el("button", "review-btn", "Write with an agent");
  write.type = "button";
  write.id = "git-commit-write";
  const writeError = el("p", "sheet-error hidden");
  write.onclick = async () => {
    const draft = commitDraft, target = gitTarget();
    if (!draft || !target) return;
    write.disabled = true;
    write.textContent = "Writing…";
    writeError.classList.add("hidden");
    // The agent's own deadline is 120 s.
    const result = await hostRequest({ writeCommitMessage: { worktree: target.worktree } }, 150000);
    write.disabled = false;
    write.textContent = "Write with an agent";
    if (commitDraft !== draft) return;
    const message = result && result.commitMessage;
    if (!message) {
      writeError.textContent = hostFailure(result) || "The machine didn't write a message.";
      return writeError.classList.remove("hidden");
    }
    subject.value = draft.subject = message.subject || "";
    body.value = draft.body = message.body || "";
    syncCommitForm();
  };
  subject.oninput = () => { commitDraft.subject = subject.value; syncCommitForm(); };
  body.oninput = () => { commitDraft.body = body.value; };
  cancel.onclick = () => { closeCommitForm(); renderGitBar(); };
  go.onclick = async () => {
    const draft = commitDraft;
    if (!draft || !draft.subject.trim()) return;
    // What's sent is what's committed: no edits while the host commits.
    subject.readOnly = body.readOnly = true;
    const done = await runGit({ commit: { subject: draft.subject.trim(), body: draft.body.trim(), amend: false } });
    subject.readOnly = body.readOnly = false;
    if (done && commitDraft === draft) { closeCommitForm(); renderGitBar(); }
  };
  for (const input of [subject, body]) {
    input.addEventListener("keydown", (event) => {
      if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) go.click();
      if (event.key === "Escape") { event.stopPropagation(); cancel.click(); }
    });
  }
  const actions = el("div", "review-actions");
  if (activeCapabilities().includes("host.commitMessage.agent.phone.v1")) actions.append(write);
  actions.append(cancel, go);
  form.append(subject, body, writeError, actions);
  form.classList.remove("hidden");
  renderGitBar();
  subject.focus();
}

function syncCommitForm() {
  const go = $("git-commit-go");
  if (!go || !commitDraft) return;
  go.disabled = !!gitState.running || !commitDraft.subject.trim() || !(changesState.staged || []).length;
  go.textContent = gitState.running === "commit" ? "Committing…" : "Commit";
}

function closeCommitForm() {
  commitDraft = null;
  const form = $("git-commit");
  form.innerHTML = "";
  form.classList.add("hidden");
}

function updateChangesTabBadge() {
  const badge = $("tab-changes-count");
  // Prefer the loaded, live changesState (kept fresh by every listChanges
  // response, including the idle-transition refresh while a session is
  // open) — it reflects edits the session-list snapshot below doesn't get
  // repushed for. Fall back to the worktree summary before that first
  // successful load (which includes a failed request: `loaded` becomes true
  // on failure too, so `changeListFailed` also sets `failed` — otherwise the
  // untouched, empty-by-default files/staged/unstaged would read as zero and
  // wipe out a perfectly good summary count). It's also a different git
  // computation (working-tree status) from the change list (diff against
  // the comparison ref), so once truncated it's not a valid substitute for
  // the capped count — show "N+" instead of pretending the capped array
  // length is exact or swapping in an unrelated number.
  let count, suffix;
  if (changesState.loaded && changesState.metricsAvailable && !changesState.failed) {
    count = RemoteChangesView.changedFileCount(changesState);
    suffix = changesState.truncated ? "+" : "";
  } else {
    count = (currentSession ? listedSessions.get(currentSession) : null)?.worktree?.changedFileCount || 0;
    suffix = "";
  }
  badge.textContent = String(count) + suffix;
  badge.classList.toggle("hidden", count === 0);
}

// The folder quiet, the file's name plain. Its text stays the whole path, which replies match against.
function setDetailPath(id, path) {
  const slash = path.lastIndexOf("/") + 1;
  $(id).replaceChildren(el("span", "detail-dir", path.slice(0, slash)), el("span", "detail-name", path.slice(slash)));
}

function openDiff(path, stage = null) {
  if (!leaveFileEdit()) return;
  if (wideLayout.matches) closeDocument();   // one document tab: this diff replaces what it showed
  detailStack.push({ tab: "changes", path, stage });
  $("changes-list").classList.add("hidden");
  $("changes-header").classList.add("hidden");
  $("diff-view").classList.remove("hidden");
  setDetailPath("diff-path", path);
  clearDiff();
  // A pull request's files come with its review, already read.
  if (isPullRequestStage(stage)) redrawPullRequestDiff();
  else if (isStashStage(stage)) loadStashDiff(path, stage);
  else if (isCommitStage(stage)) send({ type: "commitFileDiff", sessionId: currentSession, sha: stage.slice(7), path });
  else send({ type: "fileDiff", sessionId: currentSession, path, stage });
  setCenter("document");
}

function closeDetailLevel() {
  if (!leaveFileEdit()) return;
  unfollowOpenFile();   // the file view closes with this level
  detailStack.pop();
  clearDiff();
  $("diff-view").classList.add("hidden");
  $("file-view").classList.add("hidden");
  showTabListLevel();
  if (pendingListRefresh && detailStack.length === 0) {
    pendingListRefresh = false;
    scheduleListRefresh();
  }
  if (centerTab === "document") setCenter(terminalTitle ? "terminal" : "chat");
  else renderCenterTabs();
}

// If the socket drops while a file or diff detail view is open, `onopen`'s
// `subscribe` only re-syncs the session's transcript — the `readFile`/
// `fileDiff` request itself was in flight on the OLD socket and is gone
// with it, so without this the viewer is stuck on "Loading…" (files) or an
// empty diff (changes) indefinitely, until the user backs out and reopens
// it. `detailStack`'s top entry is whichever detail view is currently
// showing (or none, if the user is at a list level), so replaying its
// request on every reconnect (a no-op when the stack is empty) covers both
// "dropped mid-request" and "dropped while idly viewing" the same way.
function replayActiveDetailRequest() {
  if (!currentSession || detailStack.length === 0) return;
  const top = detailStack[detailStack.length - 1];
  if (top.tab === "files") {
    refreshOpenFile(top.path);
  } else if (top.tab === "changes" && isPullRequestStage(top.stage)) {
    redrawPullRequestDiff();
  } else if (top.tab === "changes" && isStashStage(top.stage)) {
    loadStashDiff(top.path, top.stage);
  } else if (top.tab === "changes" && isCommitStage(top.stage)) {
    send({ type: "commitFileDiff", sessionId: currentSession, sha: top.stage.slice(7), path: top.path });
  } else if (top.tab === "changes") {
    send({ type: "fileDiff", sessionId: currentSession, path: top.path, stage: top.stage || null });
  }
}

// Same reconnect problem as `replayActiveDetailRequest`, one level up: if
// the socket drops right after the INITIAL `listChanges`/root `listFiles`
// request but before its response, `detailStack` is still empty (the user
// never got past the list level), so `replayActiveDetailRequest` has
// nothing to replay — the Changes list or Files root would otherwise sit
// blank/loading indefinitely until the user switches tabs or manually
// refreshes. Only fires at the list level (`detailStack` empty); once a
// detail view is open, replaying its request above takes priority.
//
// The Files branch uses `refreshFileTree()` rather than a bare root
// `listFiles` — a plain root request only repopulates top-level nodes and
// leaves every already-expanded directory's cached children untouched, so
// an edit made to a file beneath an expanded directory while disconnected
// stayed stale until another manual refresh or tab switch. Also covers the
// case where the socket dropped WHILE already showing the Files list (not
// just before its first response ever arrived) — same code path, since
// `detailStack` is empty in both.
function replayActiveListRequest() {
  if (!currentSession || (detailStack.length > 0 && !wideLayout.matches)) return;   // wide: lists show beside a document
  // Chat shares this on reconnect for the same reason it shares the
  // idle-transition refresh: a dropped connection can hide edits made
  // during the outage, and requestChanges() only touches hidden DOM plus
  // the badge when Chat is the active tab.
  if (activeTab === "changes" || activeTab === "chat") {
    requestChanges();
  } else if (activeTab === "files") {
    refreshFileTree();
  }
}

function isActiveDiff(path, stage) {
  const top = detailStack[detailStack.length - 1];
  return top && top.tab === "changes" && top.path === path && top.stage === stage;
}

// @pierre/diffs (diffs/, built by scripts/remote-web-bundle) loads the first time a diff opens.
// Without it the diff shows as plain rows.
let diffsModule = null;
function loadDiffs() {
  diffsModule = diffsModule || import("/diffs/diffs.js?v=1").catch(error => {
    diffsModule = null;
    throw error;
  });
  return diffsModule;
}

// CodeMirror (editor/, also built by scripts/remote-web-bundle) loads the first time a file is edited.
// Without it the file edits in a plain textarea.
let editorModule = null;
let editorLib = null;
function loadEditor() {
  editorModule = editorModule || import("/editor/editor.js?v=1").then(lib => (editorLib = lib), error => {
    editorModule = null;
    throw error;
  });
  return editorModule;
}

let diffView = null;   // the FileDiff showing in #diff-rows
let diffRender = 0;    // bumped whenever #diff-rows changes, so a late load knows it is stale

function clearDiff() {
  diffRender += 1;
  diffContext = null;
  diffCommentList = null;
  reviewDraft = null;
  if (diffView) diffView.cleanUp();
  diffView = null;
  $("diff-rows").innerHTML = "";
}

// The diff takes the app's own surface, type and add/delete colours; its theme only colours the code.
const DIFF_CSS = `:host, pre {
  --diffs-bg: var(--bg);
  background-color: var(--bg);
  --diffs-addition-color: var(--add);
  --diffs-deletion-color: var(--del);
  --diffs-font-family: var(--font-mono);
  --diffs-header-font-family: var(--font-ui);
  --diffs-font-size: 12px;
  --diffs-line-height: 19px;
  --diffs-bg-separator-override: var(--bg-2);
}
/* pierre-dark's #737373 comments fade into the add and delete tints. */
[data-line] span[style*="#737373"] { color: #9a9a9a !important; }`;

async function renderDiff(path, stage, hunks, truncated, metadataNote) {
  if (!isActiveDiff(path, stage)) return;
  // A redraw of the same diff (a reconnect, or the file changing) keeps the comment being written.
  const keptDraft = diffContext && diffContext.path === path && diffContext.stage === stage ? reviewDraft : null;
  clearDiff();
  const container = $("diff-rows");
  const notice = RemoteChangesView.truncationNotice(truncated, "diff");
  const metadataNotice = RemoteChangesView.metadataOnlyNotice(hunks, metadataNote);
  if (metadataNotice) {
    container.append(el("p", "placeholder-card", metadataNotice));
    showFileCommentList(container, path, stage);
    return;
  }
  const current = diffRender;
  try {
    const { FileDiff, getSingularPatch } = await loadDiffs();
    if (current !== diffRender) return;
    const fileDiff = getSingularPatch(RemoteChangesView.unifiedPatch(path, hunks));
    diffContext = { path, stage, hunks };
    // Working-tree and pull request diffs: the local-changes review takes no branch changes.
    const commentable = !!stage && !isStashStage(stage) && !isCommitStage(stage) && !!diffReview(stage).target;
    if (commentable) reviewDraft = replacedDraft(keptDraft);
    diffView = new FileDiff({
      theme: "pierre-dark", themeType: "dark", disableFileHeader: true, overflow: "scroll", hunkSeparators: "line-info-basic",
      unsafeCSS: DIFF_CSS,
      diffStyle: container.clientWidth >= 760 ? "split" : "unified",   // side by side only where both sides fit
      // The gutter's + comments on a line; dragging it comments on a range.
      enableGutterUtility: commentable,
      onGutterUtilityClick: commentable ? startComment : undefined,
      renderAnnotation: renderCommentAnnotation,
    });
    const holder = el("div", "diff-rich");
    container.append(holder);
    diffView.render({ fileDiff, containerWrapper: holder, lineAnnotations: diffAnnotations() });
  } catch (error) {
    if (current !== diffRender) return;
    console.warn("Showing a plain diff:", error);
    clearDiff();
    showFileCommentList(container, path, stage);
    renderPlainDiff(container, hunks);
  }
  if (notice) container.append(el("p", "placeholder-card", notice));
}

function renderPlainDiff(container, hunks) {
  for (const row of RemoteChangesView.diffRows(hunks)) {
    if (row.type === "hunk") {
      container.append(el("div", "diff-hunk", row.text));
      continue;
    }
    const line = el("div", "diff-line " + row.kind);
    line.append(
      el("span", "diff-gutter", row.oldNumber === null ? "" : String(row.oldNumber)),
      el("span", "diff-gutter", row.newNumber === null ? "" : String(row.newNumber)),
      el("span", "", row.text));
    if (row.noTrailingNewline) {
      line.append(el("span", "diff-no-newline", " (no newline at end of file)"));
    }
    container.appendChild(line);
  }
}

// --- Host requests and draft review comments ----------------------------------
// Host-protocol requests ride the socket as { type: "host" }; each answer names its request's id.

const HOST_PROTOCOL_VERSION = 1;
let hostRequestSeq = 0;
const hostRequests = new Map();   // id → resolve
let fileFollow = { key: null, subscribed: null };   // the open file the host reports changes to

// Resolves with the request's result: { failure: { error } } when the host refused it or never answered.
function hostRequest(request, timeoutMs = 30000) {
  const id = ++hostRequestSeq;
  return new Promise((resolve) => {
    const timer = setTimeout(() => finishHostRequest(id, { failure: { error: { timedOut: { message: "The host didn't answer." } } } }), timeoutMs);
    hostRequests.set(id, (result) => { clearTimeout(timer); resolve(result); });
    send({ type: "host", host: { version: HOST_PROTOCOL_VERSION, id, request } });
  });
}

function finishHostRequest(id, result) {
  const resolve = hostRequests.get(id);
  if (!resolve) return;
  hostRequests.delete(id);
  resolve(result || {});
}

function receiveHostReply(message) {
  const response = message && message.response;
  if (response) finishHostRequest(response.id, response.result);
  const events = message && message.events && message.events.events;
  if (Array.isArray(events)) for (const event of events) {
    if (event && event.fileChanged) followedFileChanged(event.fileChanged);
    // Events were dropped, maybe the open file's change among them: read it again as if it changed.
    if (event && event.resync && fileFollow.key) followedFileChanged({ worktreeID: fileFollow.worktreeId, path: fileFollow.path, version: null });
  }
}

function failHostRequests() {
  for (const id of [...hostRequests.keys()]) finishHostRequest(id, { failure: { error: { disconnected: { message: "Switched to another host." } } } });
}

function hostFailure(result) {
  const error = result && result.failure && result.failure.error;
  if (!error) return null;
  // A session's refusal names a case, worded as the phone words it.
  const refusal = error.session && error.session.refusal;
  if (refusal) {
    if (refusal.notWriter) return "Take over this session first.";
    if (refusal.notFound) return "The host no longer lists this session.";
    if (refusal.promptRejected) return "The session didn't take the prompt.";
    if (refusal.ownerUnavailable && refusal.ownerUnavailable.reason) return refusal.ownerUnavailable.reason;
  }
  const detail = Object.values(error)[0];
  const text = detail && (detail.reason || detail.message || detail.what);
  return typeof text === "string" && text ? text : "The host refused it.";
}

let reviewState = { sessionId: null, comments: [], sent: {}, readError: "" };
let reviewDraft = null;    // { anchor, error } while a comment is being written in the open diff
let diffContext = null;    // { path, stage, hunks } of the diff showing in #diff-rows
let diffCommentList = null;   // { path, stage, box } when that diff lists its comments instead of annotating
let reviewSending = null;  // { targets, error } while Send to agent picks a chat; targets null while they load
const reviewSendsInFlight = new Set();   // review session ids being sent, so a second send waits for the first

function activeCapabilities() {
  return (links.activeLink() || {}).capabilities || [];
}

// The current session's worktree and its local-changes review, when this host serves the browser
// its reviews. A session a gateway relays lives on another machine, whose worktrees this one can't name.
function reviewTarget() {
  const caps = activeCapabilities();
  if (!caps.includes("host.reviews.v1") && !caps.includes("host.reviews.browser.v1")) return null;
  const own = sessionWorktree();
  return own && { worktree: own.worktree, sessionID: RemoteChangesView.localChangesReviewID(own.worktreeId, own.worktree.path) };
}

// The current session's own worktree on this host. A session a gateway relays lives on another machine.
function sessionWorktree() {
  const summary = currentSession ? listedSessions.get(currentSession) : null;
  const path = summary && summary.worktree && summary.worktree.path;
  if (!summary || summary.serverId || !summary.projectId || !summary.worktreeId || typeof path !== "string" || !path.startsWith("/")) return null;
  return { worktree: { projectID: summary.projectId, path }, worktreeId: summary.worktreeId };
}

// ---- Pull request card: the worktree's pull request and the session's shepherd

// `pr`: the reviewStatus pull request, null once read without one. `shepherd`: the session list's, once loaded.
let prState = { pr: null, shepherd: null, shepherdLoaded: false, shipsStack: false, running: null, error: "", checksOpen: false };
let prReadGeneration = 0;
let shepherdReadGeneration = 0;
let shepherdPollTimer = null;

function pullRequestWorktree() {
  const caps = activeCapabilities();
  if (!caps.includes("host.reviewStatus.browser.v1") && !caps.includes("host.worktrees.git.v1")) return null;
  const own = sessionWorktree();
  return own && own.worktree;
}

function canShepherd() {
  const caps = activeCapabilities();
  return (caps.includes("host.shepherds.v1") || caps.includes("host.shepherds.phone.v1")) && !!sessionWorktree();
}

// A failed read keeps what was shown: the card is a status, and the next change list reads it again.
async function refreshPullRequest() {
  const worktree = pullRequestWorktree();
  const sessionId = currentSession;
  if (!worktree) return;
  const generation = ++prReadGeneration;
  // The host asks the code host first, which can be slow.
  const result = await hostRequest({ reviewStatus: { worktree } }, 60000);
  if (generation !== prReadGeneration || sessionId !== currentSession || !result.reviewStatus) return;
  const snapshot = result.reviewStatus.snapshot;
  prState.pr = (snapshot && snapshot.reviewRequest) || null;
  prState.remote = (snapshot && snapshot.remote) || null;
  renderPullRequestCard();
  // The same request's status leaves its threads alone: redrawing them would take focus from a reply being written.
  if (prState.pr && pullRequestKey() !== prReview.key) refreshPullRequestReview();
  else if (!prState.pr) renderPullRequestReview();
}

async function refreshShepherd() {
  if (!canShepherd()) return;
  const sessionId = currentSession;
  const generation = ++shepherdReadGeneration;
  const result = await hostRequest({ listSessions: {} });
  if (generation !== shepherdReadGeneration || sessionId !== currentSession) return;
  const sessions = result.sessions && result.sessions.sessions;
  const session = Array.isArray(sessions) ? sessions.find(entry => entry && entry.id === sessionId) : null;
  if (!session) return;
  prState.shepherd = session.shepherd || null;
  prState.shipsStack = !!session.shipsStack;
  prState.shepherdLoaded = true;
  renderPullRequestCard();
}

// ponytail: polls while a session is open, as the phone does, since the host pushes no shepherd changes.
function watchShepherd() {
  clearInterval(shepherdPollTimer);
  shepherdPollTimer = setInterval(() => { if (!document.hidden) refreshShepherd(); }, 20000);
  refreshShepherd();
}

async function shepherdAct(action) {
  const sessionId = currentSession;
  if (prState.running || !canShepherd()) return;
  prState.running = action;
  prState.error = "";
  renderPullRequestCard();
  const result = await hostRequest({ shepherdSession: { sessionID: sessionId, action } }, 120000);
  if (sessionId !== currentSession) return;
  prState.running = null;
  prState.error = hostFailure(result) || (result.done ? "" : "The host's answer couldn't be read.");
  renderPullRequestCard();
  refreshShepherd();
}

function safeLink(url) {
  return typeof url === "string" && /^https?:\/\//i.test(url) ? url : null;
}

function linkOut(text, url, className) {
  const href = safeLink(url);
  const node = el(href ? "a" : "span", className, text);
  if (href) { node.href = href; node.target = "_blank"; node.rel = "noopener noreferrer"; }
  return node;
}

// The card's own part, redrawn on every shepherd poll; the review threads below it are drawn apart,
// so a poll never drops a reply being written.
function renderPullRequestCard() {
  const card = $("pr-main");
  const { pr, shepherd } = prState;
  const shepherds = canShepherd() && prState.shepherdLoaded;
  card.innerHTML = "";
  $("pr-card").classList.toggle("hidden", !pr && !shepherds);
  if (!pr && !shepherds) return;
  const detail = (shepherd && shepherd.detail) || null;
  const title = pr ? pr.title : detail && detail.title;
  if (title) card.append(linkOut(title, pr ? pr.url : detail.url, "pr-card-title"));
  const line = pr ? RemoteChangesView.pullRequestLine(pr)
    : [shepherd && shepherd.number, detail && detail.branch].filter(Boolean).join(" · ");
  if (line) card.append(el("p", "pr-card-line", line));
  // The shepherd's checks when it has read them: it is read every 20 seconds, the pull request per change list.
  const checks = detail && detail.checks ? detail.checks
    : pr ? (pr.checks || []).map(check => ({ name: check.name, bucket: check.bucket, url: check.detailURL })) : [];
  if (checks.length) card.append(renderChecks(checks));
  if (shepherds) card.append(renderShepherd());
}

// ---- Pull request review: its threads, answered and resolved as the host's user, and submitting a review.
// Each action checks it still has the same `prReview`: one for another session or pull request drops the answer.

let prReview = emptyPullRequestReview();
let prReviewGeneration = 0;

// The card's pull request by its repository and number: which review the threads below it are of.
function pullRequestKey() {
  const { pr, remote } = prState;
  return pr ? JSON.stringify([remote && remote.kind, remote && remote.host, remote && remote.owner, remote && remote.repository, pr.number]) : null;
}

function emptyPullRequestReview() {
  return { key: null, number: null, sessionId: null, missing: false, data: null, draftCount: 0, error: "", notice: "", loading: false,
    replies: {}, acting: {}, threadErrors: {}, submit: null, focus: null, comments: [], files: null, filesOpen: false };
}

function pullRequestReviewWorktree() {
  const caps = activeCapabilities();
  const reviews = caps.includes("host.reviews.v1") || caps.includes("host.reviews.browser.v1");
  const provider = caps.includes("host.reviews.provider.v1") || caps.includes("host.reviews.provider.browser.v1");
  const own = reviews && provider ? sessionWorktree() : null;
  return own && own.worktree;
}

function unreadable(result) {
  return RemoteChangesView.providerFailureMessage(hostFailure(result) || "The host's answer couldn't be read.");
}

// Finds the worktree's review of the card's pull request, then reads its threads and drafts. A failed read
// keeps the threads shown, with the reason.
async function refreshPullRequestReview() {
  const worktree = pullRequestReviewWorktree();
  const pr = prState.pr;
  if (!worktree || !pr) return renderPullRequestReview();
  if (prReview.key !== pullRequestKey()) prReview = { ...emptyPullRequestReview(), number: pr.number, key: pullRequestKey() };
  const mine = prReview;
  const generation = ++prReviewGeneration;
  const stale = () => generation !== prReviewGeneration || prReview !== mine;
  mine.loading = true;
  renderPullRequestReview();
  const listed = await hostRequest({ listReviews: { worktree } });
  if (stale()) return;
  const reviews = listed.reviews && listed.reviews.reviews;
  if (!Array.isArray(reviews)) {
    Object.assign(mine, { loading: false, error: unreadable(listed) });
    return renderPullRequestReview();
  }
  const reviewId = RemoteChangesView.pullRequestReviewID(reviews, prState.remote, pr.number);
  if (!reviewId) {
    Object.assign(mine, { loading: false, error: "", sessionId: null, missing: true, data: null });
    return renderPullRequestReview();
  }
  // With its diff once the files were first opened, folded since or not: a submission pins the head
  // read here, which must be the head of the diff its drafts were written on.
  const withDiff = mine.filesOpen || !!mine.files;
  const [provider, drafts] = await Promise.all([
    hostRequest({ readProviderReview: { worktree, sessionID: reviewId, withDiff } }, withDiff ? 120000 : 60000),
    hostRequest({ readReview: { worktree, sessionID: reviewId } })
  ]);
  if (stale()) return;
  const review = provider.providerReview && provider.providerReview.review;
  Object.assign(mine, { loading: false, sessionId: reviewId, missing: false, error: review ? "" : unreadable(provider) });
  if (review) mine.data = review;
  if (review && withDiff) mine.files = RemoteChangesView.pullRequestFiles(review.diff, !!review.diffTruncated);
  takePullRequestDrafts(mine, drafts);
  renderPullRequestReview();
  if (review) redrawPullRequestDiff();
}

function takePullRequestDrafts(mine, drafts) {
  const comments = drafts.review && drafts.review.review && drafts.review.review.comments;
  if (!Array.isArray(comments)) return;
  mine.comments = comments;
  mine.draftCount = RemoteChangesView.publishableDrafts(comments).length;
}

// After a draft changed: only the drafts, which the host reads without asking the provider.
async function refreshPullRequestDrafts() {
  const worktree = pullRequestReviewWorktree();
  const mine = prReview;
  if (!worktree || !mine.sessionId) return;
  const drafts = await hostRequest({ readReview: { worktree, sessionID: mine.sessionId } });
  if (prReview !== mine) return;
  takePullRequestDrafts(mine, drafts);
  renderPullRequestReview();
  refreshDiffAnnotations();
}

function pullRequestStage() {
  const data = prReview.data;
  return RemoteChangesView.pullRequestNamespace(data && data.remote && data.remote.kind);
}

function isPullRequestStage(stage) {
  return stage === "github-pr" || stage === "gitlab-mr";
}

// The open diff of a pull request file, drawn again from the files last read; a file gone from them
// shows as such.
function redrawPullRequestDiff() {
  const top = detailStack[detailStack.length - 1];
  if (!top || top.tab !== "changes" || !isPullRequestStage(top.stage)) return;
  const file = (prReview.files || []).find(entry => entry.path === top.path);
  if (!file) {
    clearDiff();
    $("diff-rows").append(el("p", "placeholder-card", prReview.files ? "This file isn't in the pull request's diff any more." : "Loading…"));
    return;
  }
  renderDiff(file.path, top.stage, file.hunks, file.truncated, file.note);
}

// A headless host opens the review itself, as an agent would; an app host leaves that to the Mac.
async function openPullRequestReview() {
  const worktree = pullRequestReviewWorktree();
  const mine = prReview;
  if (!worktree || !mine.number || mine.acting.open) return;
  mine.acting.open = true;
  renderPullRequestReview();
  const result = await hostRequest({ openProviderReview: { worktree, number: mine.number } }, 60000);
  delete mine.acting.open;
  if (prReview !== mine) return;
  mine.error = result.review ? "" : unreadable(result);
  renderPullRequestReview();
  if (result.review) refreshPullRequestReview();
}

async function changeThread(thread, kind) {
  const worktree = pullRequestReviewWorktree();
  const mine = prReview;
  if (!worktree || !mine.sessionId || mine.acting[thread.id]) return;
  const reply = mine.replies[thread.id];
  const body = kind === "reply" ? String((reply && reply.body) || "").trim() : "";
  if (kind === "reply" && !body) return;
  mine.acting[thread.id] = kind;
  delete mine.threadErrors[thread.id];
  renderPullRequestReview();
  const request = { worktree, sessionID: mine.sessionId, threadID: thread.id, kind };
  if (body) request.body = body;
  const result = await hostRequest({ mutateReviewThread: request }, 60000);
  delete mine.acting[thread.id];
  if (prReview !== mine) return;
  // Only the host's answer counts as done: anything else keeps the reply with what was typed.
  if (!result.reviewThreadMutated) mine.threadErrors[thread.id] = unreadable(result);
  else if (kind === "reply") delete mine.replies[thread.id];
  renderPullRequestReview();
  if (result.reviewThreadMutated) refreshPullRequestReview();
}

async function submitPullRequestReview() {
  const worktree = pullRequestReviewWorktree();
  const mine = prReview;
  const submit = mine.submit;
  if (!worktree || !submit || submit.sending || !mine.data || !mine.sessionId) return;
  const caps = mine.data.capabilities || {};
  const decisions = RemoteChangesView.reviewDecisions(mine.draftCount, caps.canComment, caps.canSubmitReview);
  if (!RemoteChangesView.canSubmitDecision(decisions, submit.decision, submit.body)) return;
  // With the diff read, its head is the one pinned: a draft whose code moved since would post on other lines.
  const moved = mine.files ? RemoteChangesView.movedDrafts(mine.files, RemoteChangesView.publishableDrafts(mine.comments), pullRequestStage()) : [];
  if (moved.length) {
    const where = moved.map(draft => draft.fileID ? draft.fileID.path : draft.path).filter(Boolean);
    submit.error = (moved.length === 1 ? "A line comment's code" : moved.length + " line comments' code") + " moved since "
      + (moved.length === 1 ? "it was" : "they were") + " written (" + [...new Set(where)].join(", ") + "). Delete or resolve "
      + (moved.length === 1 ? "it" : "them") + " under Files changed, then comment again on the lines as they are now.";
    return renderPullRequestReview();
  }
  submit.sending = true;
  submit.error = "";
  renderPullRequestReview();
  // Pinned to the head the threads were read at, so drafts land on the lines they were written on.
  const publish = { decision: submit.decision, body: submit.body.trim() };
  const head = mine.data.request && mine.data.request.headSHA;
  if (head) publish.headSHA = head;
  // Each draft may be its own provider call; giving up early would invite a second submission.
  const result = await hostRequest({ publishReview: { worktree, sessionID: mine.sessionId, publish } }, 300000);
  submit.sending = false;
  if (prReview !== mine || mine.submit !== submit) return;
  const published = result.reviewPublished && result.reviewPublished.result;
  if (!published) {
    submit.error = hostFailure(result) ? unreadable(result) : "The host's answer couldn't be read, so the review may have been submitted.";
    return renderPullRequestReview();
  }
  const problems = [...(published.failed || []).map(failed => failed.message), ...(published.warnings || [])].filter(Boolean);
  mine.submit = null;
  mine.notice = problems.length ? "Submitted, but: " + problems.join(" ") : "Review submitted.";
  renderPullRequestReview();
  refreshPullRequestReview();
  refreshPullRequest();
}

function renderPullRequestReview() {
  const box = $("pr-review");
  box.innerHTML = "";
  const mine = prReview;
  const pr = prState.pr;
  const shown = !!pr && !!pullRequestReviewWorktree() && mine.key === pullRequestKey();
  box.classList.toggle("hidden", !shown);
  if (!shown) return;
  const data = mine.data;
  const request = (data && data.request) || {};
  const caps = (data && data.capabilities) || {};
  const providerName = data && data.remote && data.remote.kind === "gitlab" ? "GitLab" : "GitHub";
  const threads = RemoteChangesView.sortThreads(request.threads);
  const open = threads.filter(thread => !thread.isResolved && !thread.isOutdated);
  const head = el("div", "pr-review-head");
  head.append(el("span", "pr-review-title", !data ? "Review threads"
    : open.length ? (open.length === 1 ? "1 open thread" : open.length + " open threads") : "No open review threads"));
  const refresh = el("button", "review-btn", mine.loading ? "Loading…" : "Refresh");
  refresh.type = "button";
  refresh.disabled = mine.loading;
  refresh.onclick = refreshPullRequestReview;
  head.append(refresh);
  box.append(head);
  if (mine.error) box.append(el("p", "sheet-error", mine.error));
  if (mine.missing) {
    if (activeCapabilities().includes("host.reviews.provider.v1")) {
      const start = el("button", "review-btn", mine.acting.open ? "Opening…" : "Open review");
      start.type = "button";
      start.disabled = !!mine.acting.open;
      start.onclick = openPullRequestReview;
      box.append(el("p", "pr-card-line", "Open a review of this pull request to read and answer its threads here."), start);
    } else {
      box.append(el("p", "pr-card-line", "Open this pull request's review on the Mac to read and answer its threads here."));
    }
    return;
  }
  if (!data) return;
  if (request.areThreadsComplete === false) box.append(el("p", "pr-card-line", providerName + " listed only some of the threads."));
  for (const thread of open) box.append(renderThread(thread, caps));
  const closed = threads.filter(thread => thread.isResolved || thread.isOutdated);
  if (closed.length) {
    const fold = document.createElement("details");
    fold.className = "pr-threads-closed";
    fold.open = !!mine.closedOpen;
    fold.ontoggle = () => { mine.closedOpen = fold.open; };
    fold.append(el("summary", "", closed.length + " resolved or outdated"));
    for (const thread of closed) fold.append(renderThread(thread, caps));
    box.append(fold);
  }
  box.append(renderPullRequestFiles(threads));
  if (mine.notice) box.append(el("p", "pr-card-line", mine.notice));
  renderReviewSubmit(box, caps);
}

// The pull request's files, its diff read once this opens; each opens in the diff view, where its
// threads sit on their lines and its lines take draft comments.
function renderPullRequestFiles(threads) {
  const mine = prReview;
  const fold = document.createElement("details");
  fold.className = "pr-files";
  fold.open = mine.filesOpen;
  fold.ontoggle = () => {
    if (mine.filesOpen === fold.open) return;
    mine.filesOpen = fold.open;
    if (fold.open && !mine.files) refreshPullRequestReview();
  };
  const files = mine.files;
  const count = n => n + (n === 1 ? " file changed" : " files changed");
  fold.append(el("summary", "", files ? count(files.length) : "Files changed"));
  if (!files) {
    if (mine.loading) fold.append(el("p", "pr-card-line", "Loading the diff…"));
    return fold;
  }
  const drafts = diffReview(pullRequestStage()).comments;
  for (const file of files) {
    const row = el("button", "pr-file");
    row.type = "button";
    row.append(el("span", "pr-file-path", file.path), el("span", "pr-file-counts", RemoteChangesView.formatFileCounts(file)));
    const open = threads.filter(thread => thread.path === file.path && !thread.isResolved && !thread.isOutdated).length;
    const drafted = RemoteChangesView.fileComments(drafts, pullRequestStage(), file.path).length;
    if (open) row.append(el("span", "pr-badge", open + (open === 1 ? " thread" : " threads")));
    if (drafted) row.append(el("span", "pr-badge", drafted + (drafted === 1 ? " draft" : " drafts")));
    row.onclick = () => openDiff(file.path, pullRequestStage());
    fold.append(row);
  }
  if (mine.data && mine.data.diffTruncated) fold.append(el("p", "pr-card-line", "The diff was too large to show in full, so the last file may be cut short."));
  // Drafts on files the diff no longer has can't show in it, and would keep Submit refused: they show
  // here, to read and delete.
  const paths = new Set(files.map(file => file.path));
  const orphans = RemoteChangesView.openComments(drafts).filter(comment => !comment.fileID || !paths.has(comment.fileID.path));
  if (orphans.length) {
    fold.append(el("p", "review-unlisted-title", "Not in the diff now"));
    for (const comment of orphans) fold.append(renderCommentCard(comment, null, comment.fileID ? comment.fileID.path : comment.path || ""));
  }
  return fold;
}

function renderThread(thread, caps) {
  const mine = prReview;
  const closed = thread.isResolved || thread.isOutdated;
  const card = el("div", "pr-thread" + (closed ? " is-closed" : ""));
  const head = el("div", "pr-thread-head");
  head.append(linkOut(RemoteChangesView.threadLocation(thread), thread.url, "pr-thread-location"));
  if (thread.isOutdated) head.append(el("span", "pr-badge", "Outdated"));
  if (thread.isResolved) head.append(el("span", "pr-badge", "Resolved"));
  card.append(head);
  for (const comment of thread.comments || []) {
    const row = el("div", "pr-thread-comment");
    row.append(el("span", "review-comment-author", comment.author || "Someone"), el("div", "review-comment-body", comment.body || ""));
    card.append(row);
  }
  const acting = mine.acting[thread.id];
  const reply = mine.replies[thread.id];
  const canReply = !!caps.canReply && !!thread.viewerCanReply;
  const canResolve = !!caps.canResolve && (thread.isResolved ? !!thread.viewerCanUnresolve : !!thread.viewerCanResolve);
  const actions = el("div", "review-actions");
  if (reply && canReply) {
    const input = document.createElement("textarea");
    input.rows = 3;
    input.placeholder = "Reply…";
    input.value = reply.body;
    input.readOnly = acting === "reply";
    input.oninput = () => { reply.body = input.value; };
    const cancel = el("button", "review-btn", "Cancel");
    const send = el("button", "review-btn is-primary", acting === "reply" ? "Replying…" : "Reply");
    cancel.type = send.type = "button";
    cancel.disabled = send.disabled = !!acting;
    cancel.onclick = () => { delete mine.replies[thread.id]; delete mine.threadErrors[thread.id]; renderPullRequestReview(); };
    send.onclick = () => changeThread(thread, "reply");
    input.addEventListener("keydown", (event) => {
      if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) send.click();
      if (event.key === "Escape") { event.stopPropagation(); cancel.click(); }
    });
    card.append(input);
    actions.append(cancel, send);
    if (mine.focus === thread.id) { mine.focus = null; setTimeout(() => input.focus(), 0); }
  } else if (canReply) {
    const open = el("button", "review-btn", "Reply");
    open.type = "button";
    open.disabled = !!acting;
    open.onclick = () => { mine.replies[thread.id] = { body: "" }; mine.focus = thread.id; renderPullRequestReview(); };
    actions.append(open);
  }
  if (canResolve && !reply) {
    const kind = thread.isResolved ? "unresolve" : "resolve";
    const label = thread.isResolved ? "Unresolve" : "Resolve";
    const button = el("button", "review-btn", acting === kind ? label.replace(/e$/, "") + "ing…" : label);
    button.type = "button";
    button.disabled = !!acting;
    button.onclick = () => changeThread(thread, kind);
    actions.append(button);
  }
  if (mine.threadErrors[thread.id]) card.append(el("p", "sheet-error", mine.threadErrors[thread.id]));
  if (actions.childElementCount) card.append(actions);
  return card;
}

const REVIEW_DECISION_LABELS = { comment: "Comment", approve: "Approve", requestChanges: "Request changes" };

function renderReviewSubmit(box, caps) {
  const mine = prReview;
  const decisions = RemoteChangesView.reviewDecisions(mine.draftCount, caps.canComment, caps.canSubmitReview);
  if (!decisions.length) return;
  const submit = mine.submit;
  if (!submit) {
    const start = el("button", "review-btn is-primary", "Submit review…");
    start.type = "button";
    start.onclick = () => { mine.submit = { decision: decisions[0], body: "", sending: false, error: "" }; mine.notice = ""; renderPullRequestReview(); };
    const row = el("div", "review-actions");
    row.append(start);
    box.append(row);
    return;
  }
  if (!decisions.includes(submit.decision)) submit.decision = decisions[0];
  const form = el("div", "pr-submit");
  const choices = el("div", "pr-submit-decisions");
  for (const decision of decisions) {
    const label = el("label", "pr-toggle");
    const radio = document.createElement("input");
    radio.type = "radio";
    radio.name = "pr-review-decision";
    radio.checked = submit.decision === decision;
    radio.disabled = submit.sending;
    radio.onchange = () => { submit.decision = decision; renderPullRequestReview(); };
    label.append(radio, document.createTextNode(" " + REVIEW_DECISION_LABELS[decision]));
    choices.append(label);
  }
  form.append(choices);
  if (mine.draftCount) {
    form.append(el("p", "pr-card-line", "Posts " + mine.draftCount + (mine.draftCount === 1 ? " line comment" : " line comments") + " drafted for this pull request."));
  }
  const input = document.createElement("textarea");
  input.rows = 3;
  input.placeholder = submit.decision === "requestChanges" ? "Say what to change…" : "Summary (optional)";
  input.value = submit.body;
  input.readOnly = submit.sending;
  const cancel = el("button", "review-btn", "Cancel");
  const go = el("button", "review-btn is-primary", submit.sending ? "Submitting…" : "Submit");
  cancel.type = go.type = "button";
  const ready = () => !submit.sending && RemoteChangesView.canSubmitDecision(decisions, submit.decision, submit.body);
  go.disabled = !ready();
  cancel.disabled = submit.sending;
  input.oninput = () => { submit.body = input.value; go.disabled = !ready(); };
  cancel.onclick = () => { mine.submit = null; renderPullRequestReview(); };
  go.onclick = submitPullRequestReview;
  const actions = el("div", "review-actions");
  actions.append(cancel, go);
  form.append(input);
  if (submit.error) form.append(el("p", "sheet-error", submit.error));
  form.append(actions);
  box.append(form);
}

function renderChecks(checks) {
  const box = document.createElement("details");
  box.className = "pr-checks";
  box.open = prState.checksOpen;
  box.ontoggle = () => { prState.checksOpen = box.open; };
  const summary = RemoteChangesView.checksSummary(checks);
  box.append(el("summary", "pr-check is-" + summary.bucket, summary.text));
  for (const check of checks) box.append(linkOut(check.name, check.url, "pr-check is-" + check.bucket));
  return box;
}

function renderShepherd() {
  const { shepherd, running } = prState;
  const box = el("div", "pr-shepherd");
  const detail = (shepherd && shepherd.detail) || null;
  if (shepherd) {
    box.append(el("p", "pr-shepherd-status is-" + shepherd.badge, shepherd.phaseLine || shepherd.tooltip || "Shepherding"));
    if (detail && detail.fixAttemptBudget > 0) box.append(el("p", "pr-card-line", "Attempt " + detail.fixAttempts + " of " + detail.fixAttemptBudget));
    if (detail && typeof detail.openThreads === "number") {
      const open = detail.openThreads;
      box.append(el("p", "pr-card-line", open === 0 ? "No open review threads"
        : open + (open === 1 ? " open thread, " : " open threads, ") + (detail.trustedThreads || 0) + " from trusted reviewers"));
    }
    for (const entry of (detail && detail.stackEntries) || []) {
      const row = el("div", "pr-stack-entry is-" + entry.badge);
      row.append(el("span", "pr-stack-position", String(entry.position)), linkOut(entry.number, entry.url, "pr-stack-number"),
        el("span", "pr-stack-title", entry.title), el("span", "pr-card-line", entry.phaseLine));
      box.append(row);
    }
    const finished = shepherd.badge === "merged" || shepherd.badge === "closed";
    for (const [key, label, on, off] of [["autoFix", "Auto-fix", "enableAutoFix", "disableAutoFix"], ["autoMerge", "Auto-merge", "enableAutoMerge", "disableAutoMerge"]]) {
      if (typeof shepherd[key] !== "boolean") continue;
      const toggle = el("label", "pr-toggle");
      const input = document.createElement("input");
      input.type = "checkbox";
      input.checked = shepherd[key];
      input.disabled = finished || !!running;
      input.onchange = () => shepherdAct(input.checked ? on : off);
      toggle.append(input, document.createTextNode(" " + label));
      box.append(toggle);
    }
  } else {
    box.append(el("p", "pr-card-line", prState.shipsStack
      ? "The agent publishes every stack entry as its own pull request. Alas watches CI and reviews, and sends failures back to this session."
      : "The agent writes the description and opens the pull request. Alas watches CI and reviews, and sends failures back to this session."));
  }
  const busy = lastStreamingState !== "idle";
  const actions = el("div", "review-actions");
  for (const action of RemoteChangesView.shepherdActions(shepherd)) {
    const label = { ship: prState.shipsStack ? "Ship stack" : "Ship with agent", resume: "Resume", stop: "Stop shepherding" }[action];
    const button = el("button", "review-btn" + (action === "ship" ? " is-primary" : ""), running === action ? label + "…" : label);
    button.type = "button";
    // Ship asks the agent, which takes it only between turns.
    button.disabled = !!running || (action === "ship" && busy);
    button.onclick = () => shepherdAct(action);
    actions.append(button);
  }
  if (!shepherd && busy) box.append(el("p", "pr-card-line", "Ship is available after the current turn."));
  if (actions.childElementCount) box.append(actions);
  if (prState.error) box.append(el("p", "sheet-error", prState.error));
  return box;
}

// A failed read keeps what was shown and says so in the review bar, with a Retry that only reads again.
// Only the newest read lands: an older one finishing later, read or timed out, would bring back
// comments since resolved, or an error over a fresh review.
let reviewReadGeneration = 0;
async function refreshReview() {
  const target = reviewTarget();
  const sessionId = currentSession;
  if (!target) return;
  const generation = ++reviewReadGeneration;
  const result = await hostRequest({ readReview: target });
  if (generation !== reviewReadGeneration || sessionId !== currentSession) return;
  const review = result.review && result.review.review;
  reviewState = review
    ? { sessionId, comments: review.comments || [], sent: review.sent || {}, readError: "" }
    : { ...reviewState, readError: "Couldn't load this worktree's review comments: " + (hostFailure(result) || "the host's answer couldn't be read.") };
  renderChanges();
  refreshDiffAnnotations();
}

// The review a diff's comments go to, by its stage: the pull request's for its diff, else the
// worktree's local changes.
function diffReview(stage) {
  if (isPullRequestStage(stage)) {
    const worktree = pullRequestReviewWorktree();
    const target = worktree && prReview.sessionId ? { worktree, sessionID: prReview.sessionId } : null;
    // Posted drafts show as the provider's threads.
    return { target, comments: prReview.comments.filter(comment => !comment.providerPublish), sent: {}, refresh: refreshPullRequestDrafts };
  }
  return { target: reviewTarget(), comments: reviewState.comments, sent: reviewState.sent, refresh: refreshReview };
}

async function changeReview(mutation, stage) {
  const review = diffReview(stage);
  if (!review.target) return "This review can't be changed from here.";
  // Only the host's done counts as saved: anything else keeps a draft open with what was typed.
  const result = await hostRequest({ mutateReview: { ...review.target, mutation } });
  const failure = hostFailure(result) || (result.done ? null : "The host's answer couldn't be read, so this may not have been saved.");
  if (!failure) await review.refresh();
  return failure;
}

function diffAnnotations() {
  if (!diffContext) return [];
  const { path, stage, hunks } = diffContext;
  const annotations = RemoteChangesView.commentAnnotations(hunks, diffReview(stage).comments, stage, path);
  if (isPullRequestStage(stage) && prReview.data) {
    annotations.push(...RemoteChangesView.threadAnnotations(hunks, prReview.data.request && prReview.data.request.threads, path));
  }
  if (canChangeHunks(stage)) annotations.push(...RemoteChangesView.hunkActionAnnotations(hunks));
  if (reviewDraft) {
    const anchor = reviewDraft.anchor;
    annotations.push({ side: anchor.side === "old" ? "deletions" : "additions", lineNumber: anchor.endLine, metadata: { draft: reviewDraft } });
  }
  return annotations;
}

// Not while a comment is being written: redrawing the annotations would drop what was typed.
function refreshDiffAnnotations() {
  renderFileCommentList();
  if (!reviewDraft) showDiffAnnotations();
}

// A diff with no lines to annotate (binary, metadata only, failed, or the plain fallback) lists the
// file's open comments above it instead, so they can still be read and resolved.
function showFileCommentList(container, path, stage) {
  const box = el("div", "review-file-comments");
  container.prepend(box);
  diffCommentList = { path, stage, box };
  renderFileCommentList();
}

function renderFileCommentList() {
  if (!diffCommentList) return;
  const { path, stage, box } = diffCommentList;
  box.innerHTML = "";
  for (const comment of RemoteChangesView.fileComments(diffReview(stage).comments, stage, path)) {
    box.append(renderCommentCard(comment, comment.anchor && comment.anchor.line));
  }
}

function showDiffAnnotations() {
  if (!diffView || !diffContext) return;
  diffView.setLineAnnotations(diffAnnotations());
  diffView.rerender();   // setLineAnnotations only stages them
}

// The kept draft moved to where its quoted lines are now, or dropped once they're gone.
function replacedDraft(draft) {
  if (!draft || !diffContext) return null;
  const { path, stage, hunks } = diffContext;
  const comment = { state: "active", fileID: { namespace: stage, path }, anchor: { line: draft.anchor } };
  const placed = RemoteChangesView.commentAnnotations(hunks, [comment], stage, path)[0].metadata.placed;
  if (!placed) return null;
  draft.anchor = { ...draft.anchor, ...placed };
  return draft;
}

function startComment(range) {
  if (!diffContext || reviewDraft) return;
  const anchor = RemoteChangesView.commentAnchor(diffContext.hunks, range);
  if (!anchor) return;
  reviewDraft = { anchor, body: "", error: "", saving: false };
  showDiffAnnotations();
}

function closeCommentDraft() {
  reviewDraft = null;
  // The gutter keeps the commented lines selected, and its + pinned to them, until told otherwise.
  if (diffView) diffView.setSelectedLines(null);
  refreshDiffAnnotations();
}

function renderCommentAnnotation(annotation) {
  const meta = annotation.metadata || {};
  if (meta.thread) return renderDiffThread(meta.thread);
  if (meta.hunk !== undefined) return renderHunkActions(meta.hunk);
  return meta.draft ? renderCommentComposer(meta.draft) : renderCommentCard(meta.comment, meta.placed);
}

// A provider thread in the diff, to read: it's answered and resolved in the pull request card.
function renderDiffThread(thread) {
  const closed = thread.isResolved || thread.isOutdated;
  const card = el("div", "review-comment pr-diff-thread" + (closed ? " is-closed" : ""));
  const head = el("div", "review-comment-head");
  const anchor = RemoteChangesView.threadAnchor(thread);
  head.append(linkOut(anchor ? RemoteChangesView.commentLines({ anchor: { line: anchor } }, anchor) : "File", thread.url, "review-comment-lines"));
  if (thread.isOutdated) head.append(el("span", "pr-badge", "Outdated"));
  if (thread.isResolved) head.append(el("span", "pr-badge", "Resolved"));
  card.append(head);
  for (const comment of thread.comments || []) {
    const row = el("div", "review-reply");
    row.append(el("span", "review-comment-author", comment.author || "Someone"), el("div", "review-comment-body", comment.body || ""));
    card.append(row);
  }
  return card;
}

function renderCommentComposer(draft) {
  const box = el("div", "review-composer");
  const input = document.createElement("textarea");
  input.rows = 3;
  input.placeholder = "Comment on " + RemoteChangesView.commentLines({ anchor: { line: draft.anchor } }, draft.anchor).toLowerCase() + "…";
  // The text lives in the draft, so a redraw of the diff doesn't lose it.
  input.value = draft.body;
  input.oninput = () => { draft.body = input.value; };
  input.readOnly = draft.saving;   // what's sent is what stays: no edits the save would then drop
  const error = el("p", "sheet-error" + (draft.error ? "" : " hidden"), draft.error);
  const cancel = el("button", "review-btn", "Cancel");
  const submit = el("button", "review-btn is-primary", "Comment");
  cancel.type = submit.type = "button";
  cancel.onclick = closeCommentDraft;
  submit.disabled = draft.saving;
  submit.onclick = async () => {
    const body = draft.body.trim();
    if (!body || !diffContext || draft.saving) return;
    draft.saving = submit.disabled = input.readOnly = true;
    const { path, stage } = diffContext;
    const add = { fileID: { namespace: stage, path }, path, anchor: { line: draft.anchor }, body };
    // A merge request comment on a renamed file needs its old path to publish.
    const file = isPullRequestStage(stage) && (prReview.files || []).find(entry => entry.path === path);
    if (file && file.renameFrom) add.originalPath = file.renameFrom;
    const failure = await changeReview({ add }, stage);
    draft.saving = false;
    if (reviewDraft !== draft) return;
    if (failure) {
      draft.error = failure;
      showDiffAnnotations();   // redraws the composer from the draft, which may not be this one any more
      return;
    }
    closeCommentDraft();
  };
  input.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) submit.click();
    if (event.key === "Escape") { event.stopPropagation(); closeCommentDraft(); }
  });
  const actions = el("div", "review-actions");
  actions.append(cancel, submit);
  box.append(input, error, actions);
  setTimeout(() => input.focus(), 0);
  return box;
}

// `where`: the file and stage, for a card shown outside its diff.
function renderCommentCard(comment, placed, where) {
  const card = el("div", "review-comment");
  const head = el("div", "review-comment-head");
  if (where) head.append(el("span", "review-comment-file", where));
  head.append(el("span", "review-comment-author", RemoteChangesView.commentAuthor(comment)),
    el("span", "review-comment-lines", RemoteChangesView.commentLines(comment, placed)));
  const stage = comment.fileID && comment.fileID.namespace;
  const sent = diffReview(stage).sent[comment.id];
  if (sent && sent.title) head.append(el("span", "review-comment-sent", "Sent to " + sent.title));
  card.append(head, el("div", "review-comment-body", comment.bodyMarkdown || ""));
  for (const reply of comment.replies || []) {
    const row = el("div", "review-reply");
    row.append(el("span", "review-comment-author", RemoteChangesView.commentAuthor(reply)), el("div", "review-comment-body", reply.bodyMarkdown || ""));
    card.append(row);
  }
  const error = el("p", "sheet-error hidden");
  const actions = el("div", "review-actions");
  const act = (label, mutation) => {
    const button = el("button", "review-btn", label);
    button.type = "button";
    button.onclick = async () => {
      button.disabled = true;
      const failure = await changeReview(mutation, stage);
      if (!failure) return;
      button.disabled = false;
      error.textContent = failure;
      error.classList.remove("hidden");
    };
    actions.append(button);
  };
  act("Resolve", { resolve: { commentID: comment.id } });
  if (RemoteChangesView.isUserComment(comment)) act("Delete", { delete: { commentID: comment.id } });
  card.append(error, actions);
  return card;
}

// "N open comments" over the changes, with Send to agent where the host offers it.
function renderReviewBar() {
  const bar = $("review-bar");
  const target = reviewTarget();
  const open = target ? RemoteChangesView.openComments(reviewState.comments).length : 0;
  const readError = target ? reviewState.readError : "";
  bar.classList.toggle("hidden", open === 0 && !readError);
  bar.innerHTML = "";
  if (readError) {
    const retry = el("button", "review-btn", "Retry");
    retry.type = "button";
    retry.onclick = () => { retry.disabled = true; refreshReview(); };
    bar.append(el("p", "sheet-error", readError), retry);
  }
  if (!open) { reviewSending = null; return; }
  bar.append(el("span", "review-bar-count", open === 1 ? "1 open comment" : open + " open comments"));
  // Comments whose file left the list (staged, reverted or committed since) have no diff to show
  // them in, so they show here, where they can still be read and resolved.
  const unlisted = RemoteChangesView.unlistedComments(reviewState.comments, changesState);
  if (unlisted.length) {
    const box = el("div", "review-unlisted");
    box.append(el("p", "review-unlisted-title", "Not in the changes now"));
    for (const comment of unlisted) {
      const file = comment.fileID ? comment.fileID.path + " · " + comment.fileID.namespace : comment.path || "";
      box.append(renderCommentCard(comment, null, file));
    }
    bar.append(box);
  }
  if (!activeCapabilities().includes("host.reviews.agent.phone.v1")) return;
  if (reviewSendsInFlight.has(target.sessionID)) {
    const sending = el("button", "review-btn is-primary", "Sending…");
    sending.type = "button";
    sending.disabled = true;
    bar.append(sending);
    return;
  }
  if (!reviewSending) {
    const send = el("button", "review-btn is-primary", "Send to agent");
    send.type = "button";
    send.onclick = pickReviewAgent;
    bar.append(send);
    return;
  }
  for (const target of reviewSending.targets || []) {
    const button = el("button", "review-btn", agentTargetTitle(target));
    button.type = "button";
    button.onclick = () => sendReviewTo(target);
    bar.append(button);
  }
  const cancel = el("button", "review-btn", reviewSending.targets ? "Cancel" : "Loading…");
  cancel.type = "button";
  cancel.onclick = () => { reviewSending = null; renderReviewBar(); };
  bar.append(cancel);
  if (reviewSending.error) bar.append(el("p", "sheet-error", reviewSending.error));
}

// A ReviewFeedbackAgentTarget as the host encodes it: { newChat: {…} } or { existingSession: {…} }.
function agentTargetTitle(target) {
  const detail = Object.values(target || {})[0] || {};
  return detail.title || "Agent";
}

// The targets' answer counts only for the picker that asked, still open on the same review: one canceled
// or replaced meanwhile drops it, so a canceled lookup never sends.
async function pickReviewAgent() {
  const target = reviewTarget();
  if (!target) return;
  const picker = reviewSending = { targets: null, error: "" };
  renderReviewBar();
  const result = await hostRequest({ reviewAgentTargets: target });
  const current = reviewTarget();
  if (reviewSending !== picker || !current || current.sessionID !== target.sessionID) return;
  const targets = (result.reviewAgentTargets && result.reviewAgentTargets.targets) || [];
  if (targets.length === 1) return sendReviewTo(targets[0]);
  picker.targets = targets;
  picker.error = hostFailure(result) || (targets.length ? "" : "No agent to send to. Open a chat in this worktree first.");
  renderReviewBar();
}

// One send per review at a time: the bar shows Sending… until the host answers, with nothing to click.
async function sendReviewTo(agent) {
  const target = reviewTarget();
  if (!target || reviewSendsInFlight.has(target.sessionID)) return;
  reviewSendsInFlight.add(target.sessionID);
  reviewSending = null;
  renderReviewBar();
  // A new chat on the host can take a while to start; giving up early would invite a second send.
  const result = await hostRequest({ sendReviewToAgent: { ...target, target: agent } }, 300000);
  const failure = hostFailure(result) || (result.reviewSentToAgent ? null : "The host's answer couldn't be read, so the comments may not have been sent.");
  reviewSendsInFlight.delete(target.sessionID);
  const current = reviewTarget();
  if (current && current.sessionID === target.sessionID) reviewSending = failure ? { targets: [agent], error: failure } : null;
  await refreshReview();
  renderReviewBar();
}

function renderFileTree() {
  const list = $("file-list");
  list.innerHTML = "";
  if (fileEditTarget()) {
    const bar = el("div", "file-edit-bar file-create-bar");
    for (const [label, kind] of [["New file…", "file"], ["New folder…", "folder"]]) {
      const button = el("button", "change-action", label);
      button.type = "button";
      button.onclick = () => createInWorktree(kind);
      bar.append(button);
    }
    list.append(bar);
  }
  for (const row of changesTree.visibleRows()) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "file-row";
    button.style.paddingLeft = 12 + row.depth * 14 + "px";

    const isSubmodule = row.node.kind === "dir" && row.node.isSubmodule === true;
    const iconClass = row.node.kind === "dir"
      ? "file-icon folder" + (row.expanded ? " expanded" : "")
      : "file-icon document";
    button.append(el("span", iconClass), el("span", "file-name", row.node.name));
    if (isSubmodule) button.append(el("span", "file-badge", "submodule"));
    else if (row.node.badge) button.append(el("span", "file-badge status-" + row.node.badge, row.node.badge));

    button.onclick = () => {
      if (row.node.kind === "dir") {
        // Submodules are a separate git repo: `git check-ignore` / the
        // server's `listFiles` walk fail on paths inside one ("Pathspec ...
        // is in submodule"). Treat the row as a non-expandable leaf instead
        // of sending a `listFiles` request that can only fail.
        if (isSubmodule) return;
        if (changesTree.toggle(row.node.path)) {
          send({ type: "listFiles", sessionId: currentSession, path: row.node.path });
        }
        renderFileTree();
        return;
      }
      openFileView(row.node.path);
    };
    list.appendChild(button);
  }

  const notice = RemoteChangesView.truncationNotice(fileTreeTruncatedPaths.size > 0, "directory");
  if (notice) list.append(el("p", "placeholder-card", notice));
}

function openFileView(path) {
  if (!leaveFileEdit()) return;
  if (wideLayout.matches) closeDocument();   // one document tab: this file replaces what it showed
  detailStack.push({ tab: "files", path });
  fileHistoryOpen = false;
  $("file-list").classList.add("hidden");
  $("file-view").classList.remove("hidden");
  setDetailPath("file-view-path", path);
  $("file-view-body").textContent = "Loading…";
  refreshOpenFile(path);
  setCenter("document");
}

function renderFileContents(path, text, truncated, version) {
  // A read that lands after its view closed, or while History shows (Back to file reads it again).
  if ($("file-view-path").textContent !== path || $("file-view").classList.contains("hidden") || fileHistoryOpen) return;
  followOpenFile(path);
  // A re-read (a reconnect replays it) never takes the text being edited, but says when it's no longer its base.
  if (fileEdit.path === path && fileEdit.draft !== null) {
    if (version && fileEdit.version && version.contentHash !== fileEdit.version.contentHash) warnDraftOfHostChange();
    return;
  }
  const body = $("file-view-body");
  body.innerHTML = "";
  const lines = text.split("\n");
  const linesTruncated = lines.length > MAX_RENDERED_FILE_LINES;
  fileEdit = { path, text, version, draft: null, saving: false, error: "" };
  dropFileEditorView();
  fileHistoryRead++;   // the file's text replaces any history still loading
  const editable = version && !truncated && !linesTruncated && fileEditTarget();
  if (editable || fileHistoryTarget()) body.append(fileEditBar(!!editable));
  const shown = linesTruncated ? lines.slice(0, MAX_RENDERED_FILE_LINES) : lines;
  shown.forEach((line, index) => {
    const row = el("div", "diff-line");
    row.append(el("span", "diff-gutter", String(index + 1)), el("span", "", line));
    body.appendChild(row);
  });
  if (truncated) body.append(el("p", "placeholder-card", "File truncated."));
  // Distinct from the byte-based `truncated` flag above: a file can be under
  // the server's byte cap (so `truncated` is false) yet still have more
  // lines than we're willing to render as individual DOM rows.
  const notice = RemoteChangesView.truncationNotice(linesTruncated, "lines");
  if (notice) body.append(el("p", "placeholder-card", notice));
}

// ---- Editing a file of the session's worktree: the host writes it only if it is still at the version
// read, so an edit made elsewhere in the meantime is never overwritten.
let fileEdit = { path: null, text: "", version: null, draft: null, saving: false, error: "" };
// The CodeMirror view editing `fileEdit`, { edit, editor }: kept across the editor's re-renders (saving,
// a refused save), which re-append its DOM, so its undo history and selection survive them.
let fileEditorView = null;

function dropFileEditorView() {
  if (fileEditorView) fileEditorView.editor.destroy();
  fileEditorView = null;
}

// Whether the open file's editor may close: nothing unsaved, or its user lets it go.
function leaveFileEdit() {
  if (fileEdit.draft === null) return true;
  // Not while saving: a refused save shows in the editor, with its text.
  if (fileEdit.saving || (fileEdit.draft !== fileEdit.text && !confirm("Discard your changes to " + fileEdit.path + "?"))) return false;
  fileEdit.draft = null;
  dropFileEditorView();
  return true;
}

function fileEditTarget() {
  return activeCapabilities().includes("host.worktrees.files.v1") ? sessionWorktree() : null;
}

function fileEditBar(editable) {
  const bar = el("div", "file-edit-bar");
  if (editable) {
    const edit = el("button", "review-btn", "Edit");
    edit.type = "button";
    edit.onclick = async () => {
      const shown = fileEdit;
      edit.disabled = true;
      await loadEditor().catch(() => {});   // the textarea, then
      // Unless the file moved on meanwhile: another read, another file, History, or closed.
      if (fileEdit !== shown || shown.draft !== null || fileHistoryOpen || $("file-view").classList.contains("hidden")
        || $("file-view-path").textContent !== shown.path) return;
      shown.draft = shown.text;
      renderFileEditor();
    };
    bar.append(edit);
  }
  if (fileHistoryTarget()) {
    const history = el("button", "review-btn", "History");
    history.type = "button";
    history.onclick = () => showFileHistory(fileEdit.path);
    bar.append(history);
  }
  return bar;
}

// ---- A file's history: the commits that touched it, newest first and following renames. Each opens the
// diff that commit made to the file.
function fileHistoryTarget() {
  return activeCapabilities().includes("host.worktrees.fileHistory.v1") ? sessionWorktree() : null;
}

let fileHistoryRead = 0;   // only the latest history read lands, and none once the file shows again
let fileHistoryOpen = false;   // the history list shows in place of the file's text

async function showFileHistory(path) {
  const target = fileHistoryTarget(), sessionId = currentSession, read = ++fileHistoryRead;
  if (!target) return;
  const body = $("file-view-body");
  fileHistoryOpen = true;
  body.innerHTML = "";
  body.append(fileHistoryBar(path), el("p", "perm-meta checkpoint-note", "Loading history…"));
  const result = await hostRequest({ readWorktree: { worktree: target.worktree, read: { fileHistory: { path } } } });
  if (read !== fileHistoryRead || currentSession !== sessionId || $("file-view-path").textContent !== path || fileEdit.draft !== null) return;
  const reply = result && result.worktreeRead && result.worktreeRead.reply;
  body.innerHTML = "";
  body.append(fileHistoryBar(path));
  if (!reply || reply.type !== "fileHistory") {
    const failure = reply && reply.type === "fileHistoryFailed" ? fileAccessMessage(reply.reason, null) : hostFailure(result) || "Could not read this file's history.";
    return body.append(el("p", "sheet-error checkpoint-note", failure));
  }
  const entries = reply.entries || [];
  if (!entries.length) body.append(el("p", "perm-meta checkpoint-note", "No commits have touched this file yet."));
  for (const entry of entries) {
    const commit = entry.commit || {};
    const row = document.createElement("button");
    row.type = "button";
    row.className = "commit-row";
    // Dates are seconds since 2001, as Foundation encodes them.
    const when = typeof commit.date === "number" ? RemoteRepoFilter.relativeTimeShort((commit.date + 978307200) * 1000, Date.now()) : "";
    row.append(el("code", "commit-sha", commit.shortSha || ""), el("span", "commit-subject", commit.rawSubject || commit.subject || ""),
      el("span", "commit-author", [commit.author, when].filter(Boolean).join(" · ")));
    if (entry.pathAtCommit && entry.pathAtCommit !== path) row.title = "Then " + entry.pathAtCommit;
    row.onclick = () => {
      // The diff takes the file's place: one document at a time, whatever the window's width later.
      closeDocument();
      if (!wideLayout.matches) showTab("changes", true);   // a diff shows in Changes on a phone
      openDiff(entry.pathAtCommit || path, "commit:" + commit.sha);
    };
    body.append(row);
  }
  if (reply.truncated) body.append(el("p", "perm-meta checkpoint-note", "Showing the most recent commits only."));
}

function fileHistoryBar(path) {
  const bar = el("div", "file-edit-bar");
  const back = el("button", "review-btn", "Back to file");
  back.type = "button";
  back.onclick = () => {
    fileHistoryRead++;
    fileHistoryOpen = false;
    $("file-view-body").textContent = "Loading…";
    refreshOpenFile(path);
  };
  bar.append(back);
  return bar;
}

function renderFileEditor() {
  const body = $("file-view-body");
  body.innerHTML = "";
  const bar = el("div", "file-edit-bar");
  const save = el("button", "review-btn is-primary", fileEdit.saving ? "Saving…" : "Save");
  save.type = "button";
  save.disabled = fileEdit.saving;
  save.onclick = saveFileEdit;
  const cancel = el("button", "review-btn", "Cancel");
  cancel.type = "button";
  cancel.disabled = fileEdit.saving;
  cancel.onclick = () => {
    const path = fileEdit.path;
    if (!leaveFileEdit()) return;
    $("file-view-body").textContent = "Loading…";
    refreshOpenFile(path);
  };
  bar.append(save, cancel);
  body.append(bar);
  if (fileEdit.error) body.append(el("p", "sheet-error", fileEdit.error));
  if (editorLib) {
    if (!fileEditorView || fileEditorView.edit !== fileEdit) {
      dropFileEditorView();
      const edit = fileEdit;
      const editor = editorLib.createEditor({
        doc: edit.draft, path: edit.path, label: "Contents of " + edit.path,
        onChange: (text) => { if (edit.draft !== null) edit.draft = text; },
        onSave: saveFileEdit,
      });
      fileEditorView = { edit, editor };
    }
    fileEditorView.editor.setReadOnly(fileEdit.saving);
    body.append(fileEditorView.editor.dom);
    if (!fileEdit.saving) fileEditorView.editor.focus();
    return;
  }
  const area = document.createElement("textarea");
  area.className = "file-editor";
  area.spellcheck = false;
  area.setAttribute("aria-label", "Contents of " + fileEdit.path);
  area.value = fileEdit.draft;
  area.readOnly = fileEdit.saving;
  area.oninput = () => { fileEdit.draft = area.value; };
  area.onkeydown = (event) => { if ((event.metaKey || event.ctrlKey) && event.key === "s") { event.preventDefault(); saveFileEdit(); } };
  body.append(area);
  if (!fileEdit.saving) area.focus();
}

async function saveFileEdit() {
  const target = fileEditTarget(), edit = fileEdit;
  if (!target || edit.saving || edit.draft === null) return;
  Object.assign(edit, { saving: true, error: "" });
  renderFileEditor();
  const text = edit.draft;
  const result = await hostRequest({ writeFile: { worktree: target.worktree, path: edit.path, text, expected: edit.version } }, 60000);
  if (fileEdit !== edit) return;
  edit.saving = false;
  const written = result && result.fileWritten;
  const changedWhileSaving = fileFollow.changedWhileSaving === edit.path;
  fileFollow.changedWhileSaving = null;
  if (written) {
    Object.assign(edit, { text, version: written.version, draft: null });
    renderFileContents(edit.path, text, false, written.version);
    requestChanges();
    if (changedWhileSaving && fileFollow.key) refreshOpenFile(edit.path);   // the host may hold newer text than this save
    return;
  }
  const error = result && result.failure && result.failure.error;
  edit.error = error && error.fileChanged
    ? "The file changed on the host since you opened it, so it wasn't saved. Copy your changes, then Cancel to see its current text."
    : hostFailure(result) || "The host's answer couldn't be read, so this may not have been saved.";
  renderFileEditor();
}

// ---- Following the open file: the host sends `fileChanged` when it changes on disk, and the viewer
// reads it again. An open editor keeps its text and says so; its save would be refused anyway.
function fileFollowKey(worktreeId, path) { return worktreeId + "\n" + path; }

// Events reach a connection only once it subscribes; this one asks for no kind but `fileChanged`.
function subscribeToHostFileEvents() {
  if (!fileFollow.subscribed) {
    const state = fileFollow;
    state.subscribed = (async () => {
      const snapshot = await hostRequest({ snapshot: {} });
      const cursor = snapshot && snapshot.snapshot && snapshot.snapshot.snapshot && snapshot.snapshot.snapshot.cursor;
      const result = cursor ? await hostRequest({ subscribeAccepting: { after: cursor, events: ["fileChanged"] } }) : null;
      const ok = Boolean(result && result.subscribed);
      if (!ok && fileFollow === state) state.subscribed = null;   // try again with the next file
      return ok;
    })();
  }
  return fileFollow.subscribed;
}

async function followOpenFile(path) {
  const target = fileEditTarget();
  if (!target) return;
  const key = fileFollowKey(target.worktreeId, path);
  if (fileFollow.key === key) return;
  unfollowOpenFile();
  const state = fileFollow;
  state.key = key;
  state.worktreeId = target.worktreeId;
  state.worktree = target.worktree;
  state.path = path;
  const subscribed = await subscribeToHostFileEvents();
  if (fileFollow !== state || state.key !== key) return;
  if (!subscribed) { state.key = null; return; }   // the next read of the file tries again
  const result = await hostRequest({ followFile: { worktree: target.worktree, path } });
  if (fileFollow !== state) return;   // a connection since then: this one's follows went with the old one
  if (state.key !== key) {
    // Closed while the follow was on its way: an unfollow sent then could reach the host first and
    // remove nothing, so take it back now. (The same file opened again since keeps `key` and lands below.)
    if (!hostFailure(result)) hostRequest({ unfollowFile: { worktree: target.worktree, path } });
    return;
  }
  if (hostFailure(result)) { state.key = null; return; }
  // The watch starts from the file as it is now, so a change since the first read sends no event: read
  // it once more. An open editor keeps its text (`renderFileContents` skips it), and History reads it on Back.
  if ($("file-view-path").textContent === path && !fileHistoryOpen) refreshOpenFile(path);
}

// Every read of the open file goes through here, so a change while one runs is never lost. One read at a time: the host drops a read identical to one still running, which could be holding
// the text from before a newer change. A change meanwhile reads once more after it lands.
function refreshOpenFile(path) {
  if (fileFollow.reading === path) { fileFollow.again = true; return; }
  fileFollow.reading = path;
  fileFollow.again = false;
  send({ type: "readFile", sessionId: currentSession, path });
}

function fileRefreshLanded(path) {
  if (fileFollow.reading !== path) return;
  fileFollow.reading = null;
  if (fileFollow.again && fileFollow.key && fileFollow.path === path) refreshOpenFile(path);
}

function unfollowOpenFile() {
  fileFollow.reading = null;   // a read still on its way belongs to the view being left
  fileFollow.again = false;
  if (!fileFollow.key) return;
  hostRequest({ unfollowFile: { worktree: fileFollow.worktree, path: fileFollow.path } });
  fileFollow.key = null;
}

function warnDraftOfHostChange() {
  if (fileEdit.error) return;
  fileEdit.error = "The file changed on the host. Saving now would be refused: copy your changes, then Cancel to see its current text.";
  $("file-view-body").querySelector(".file-edit-bar")?.after(el("p", "sheet-error", fileEdit.error));
}

function followedFileChanged(change) {
  const target = fileEditTarget();
  if (!change || !target || target.worktreeId !== change.worktreeID || fileFollow.key !== fileFollowKey(change.worktreeID, change.path)) return;
  const path = change.path;
  // The open, followed file, even one whose first read failed (`fileEdit` then still names another).
  if ($("file-view-path").textContent !== path || $("file-view").classList.contains("hidden")) return;
  const shown = fileEdit.path === path;
  // Its own save, or a change after the host took it: read once the save is answered.
  if (shown && fileEdit.saving) { fileFollow.changedWhileSaving = path; return; }
  // A read on its way may hold an older text than this change, even one back to what the view shows.
  const pending = fileFollow.reading === path;
  if (pending) refreshOpenFile(path);
  // The host's version of what this view already shows, such as its own save.
  const hash = change.version && change.version.contentHash;
  const unchanged = shown && hash && fileEdit.version && hash === fileEdit.version.contentHash;
  if (shown && fileEdit.draft !== null) {
    if (!unchanged) warnDraftOfHostChange();
    return;
  }
  if (pending || unchanged || fileHistoryOpen) return;   // History: Back to file reads it again
  refreshOpenFile(path);
}

// New file or folder at a path in the worktree, from the Files list.
async function createInWorktree(kind) {
  const target = fileEditTarget(), sessionId = currentSession, server = hub.activeId;
  if (!target) return;
  const input = prompt(kind === "file" ? "New file path, from the worktree's root:" : "New folder path, from the worktree's root:");
  const path = (input || "").trim().replace(/^\/+|\/+$/g, "");
  if (!path) return;
  const request = kind === "file"
    ? { writeFile: { worktree: target.worktree, path, text: "", expected: null } }
    : { createFolder: { worktree: target.worktree, path } };
  const result = await hostRequest(request, 60000);
  if (currentSession !== sessionId || hub.activeId !== server) return;   // its Files list is gone
  const error = result && result.failure && result.failure.error;
  const failure = error && error.fileChanged ? "Something is already at " + path + "."
    : hostFailure(result) || (result && (result.fileWritten || result.done) ? null : "The host's answer couldn't be read.");
  if (failure) return showFileError(failure);
  $("file-error").classList.add("hidden");
  refreshFileTree();
  if (kind === "file") openFileView(path);
}

function fileAccessMessage(reason, byteSize) {
  switch (reason) {
    case "binary": return "Binary file — not shown.";
    case "tooLarge": return byteSize
      ? "File is " + Math.round(byteSize / 1024) + " KB — too large to view."
      : "File is too large to view.";
    case "pathRejected": return "That path is outside this worktree.";
    case "notFound": return "File not found.";
    case "worktreeUnavailable": return "This session's worktree is unavailable.";
    case "sessionUnknown": return "This session is no longer open on the host.";
    default: return "Could not read this file.";
  }
}

function showChangesError(text) {
  const error = $("changes-error");
  error.textContent = text;
  error.classList.remove("hidden");
}

function showFileError(text) {
  const error = $("file-error");
  error.textContent = text;
  error.classList.remove("hidden");
}

let previousChangesStreamingState = "idle";   // so we can edge-trigger on the idle TRANSITION only
let changesRefreshDebounceTimer = null;
const CHANGES_REFRESH_DEBOUNCE_MS = 500;
// Set when an idle transition wants to refresh the open tab's list but a
// detail view (diff/file) is in the way — closing the detail only toggles
// DOM visibility (`showTabListLevel()`), so without this the list would
// otherwise show the pre-turn snapshot until a manual refresh or tab
// switch. Consumed by `closeDetailLevel()`.
let pendingListRefresh = false;

function scheduleListRefresh() {
  if (changesRefreshDebounceTimer) clearTimeout(changesRefreshDebounceTimer);
  changesRefreshDebounceTimer = setTimeout(() => {
    changesRefreshDebounceTimer = null;
    // Chat shares this refresh (unlike Files) purely to keep the Changes
    // tab's count badge current — requestChanges() only updates changesState
    // and the hidden #changes DOM, nothing visible changes on Chat itself.
    if (activeTab === "changes" || activeTab === "chat") requestChanges();
    else if (activeTab === "files") refreshFileTree();
  }, CHANGES_REFRESH_DEBOUNCE_MS);
}

/// Re-fetch the change list (or the Files tree, if that's the open tab)
/// when the agent stops, but only on the actual transition into idle (not
/// on every idle delta, and not on an already-idle first delta) and only
/// while the relevant tab is open — the server keeps no per-tab state.
/// Debounced as defense in depth: the gateway serializes non-control
/// messages per-connection, so a burst of transitions must not queue up a
/// pile of list requests. Files shares this edge-trigger rather than
/// getting its own: an agent turn is the same underlying signal for both
/// ("something on disk may have changed"), and only one of the two tabs is
/// ever active at a time.
function noteStreamingStateForChanges(state) {
  const wasIdle = previousChangesStreamingState === "idle";
  previousChangesStreamingState = state;
  if (state !== "idle" || wasIdle) return;
  if (activeTab !== "changes" && activeTab !== "files" && activeTab !== "chat") return;
  if (detailStack.length !== 0 && !wideLayout.matches) {   // wide: the list shows beside the document
    pendingListRefresh = true;
    return;
  }
  scheduleListRefresh();
}

function clearSessionSheetsForOpen() {
  heldPrompts = [];
  hidePermission();
  hideQuestion();
  hideElicitation();
  hidePlan();
  hideConfig();
  hideRenameSheet();
  hideCreateSheet(true);
}

function showSessions() {
  transcriptImageLoader.reset();
  closeSideQuestion();   // it belongs to the session being left
  if (currentSession) send({ type: "unsubscribe", sessionId: currentSession });
  currentSession = null; canDrive = false; canDriveKnown = false;
  unsettledSends = [];   // a refusal for them is ignored once the session is left, so they would never clear
  clearInterval(shepherdPollTimer); shepherdPollTimer = null;
  resetVisualCards(false); visualDrafts.clear(); visualSubmitted.clear(); $("messages").innerHTML = "";   // leaving a session ends its frames, timers, drafts and answered flags
  messages = new Map(); messageNodes = new Map(); transcriptMeta = null; olderFetchInFlight = false; turnCaptions = new Map();
  sessionConfig = null; clearAttachments(); hideConfig(); renderConfigAffordances(); markStopping(false);
  hidePermission(); hideQuestion(); hidePlan(); hideElicitation(); hideRenameSheet(); hideCreateSheet(); hideSessionActions(true);   // never leave a sheet over the list
  $("bar").classList.remove("is-detail");
  $("back").classList.add("hidden"); $("nav-title").classList.remove("hidden");   // bar shows app title
  $("detail-title-block").classList.add("hidden"); $("detail-rename").classList.add("hidden"); $("detail-recap").classList.add("hidden");
  $("messages").classList.remove("is-streaming");
  $("drivebar").classList.add("hidden");
  // A wide window can show Settings in the sidebar while a session is open.
  $("transcript").classList.add("hidden"); $("sessions").classList.toggle("hidden", topLevelTab === "settings");
  $("bottom-tabbar").classList.remove("hidden");
  changesTree.reset();
  changesState = { comparisonRef: null, metricsAvailable: true, files: [], truncated: false, loaded: false };
  fileTreeTruncatedPaths = new Set();
  detailStack = [];
  resetChangesAndFilesDOM();
  if (changesRefreshDebounceTimer) { clearTimeout(changesRefreshDebounceTimer); changesRefreshDebounceTimer = null; }
  previousChangesStreamingState = "idle";
  pendingListRefresh = false;
  pendingExpandedPathsRefresh = false;
  activeTab = "chat";
  $("detail-tabs").classList.add("hidden");
  $("changes").classList.add("hidden");
  $("files").classList.add("hidden");
  $("terminal").classList.add("hidden");
  terminals.hide();
  terminals.setWorktree(null);
  send({ type: "listSessions" });
  markCurrentSession();
}

let topLevelTab = "repos";
// Matches the breakpoint in style.css where the list becomes a sidebar.
const wideLayout = window.matchMedia("(min-width: 900px)");

function showRepos() {
  topLevelTab = "repos";
  $("tab-repos").classList.add("is-active");
  $("tab-settings").classList.remove("is-active");
  // A wide window reaches this while a session is open; the list and tab bar
  // stay hidden then, as a phone needs, and the wide layout shows them anyway.
  $("sessions").classList.toggle("hidden", !!currentSession);
  $("settings").classList.add("hidden");
  $("bottom-tabbar").classList.toggle("hidden", !!currentSession);
}

// System notifications for a session that starts needing you while this window
// is in the background. Needs a secure context (localhost or https), so a
// plain-http LAN page hides the setting.
const NOTIFY_OFF_KEY = "alas.notify.off";
const canNotify = "Notification" in window && window.isSecureContext;
let attentionSeen = { serverId: null, ids: null };
let notifiedOpen = null;   // { serverId, sessionId } clicked while another host was active

function notificationsOn() {
  return canNotify && Notification.permission === "granted" && localStorage.getItem(NOTIFY_OFF_KEY) !== "1";
}

function notifyNewAttention(sessions) {
  // Another server's list is a first list too: what already waits there isn't new.
  const seen = attentionSeen.serverId === hub.activeId ? attentionSeen.ids : null;
  const { ids, fresh } = RemoteHubRegistry.newAttention(seen, sessions);
  attentionSeen = { serverId: hub.activeId, ids };
  if (!notificationsOn() || (!document.hidden && document.hasFocus())) return;
  for (const session of fresh) {
    const body = session.status === "awaitingPermission" ? "Needs your permission" : "Is waiting for your answer";
    try {
      const n = new Notification(session.title || "Session", { body, tag: session.id, icon: "icon-192.png" });
      const serverId = hub.activeId;
      n.onclick = () => {
        window.focus(); n.close();
        const action = RemoteHubRegistry.notificationClick(hub, serverId);
        if (action === "open") { openSession(session.id); return; }
        if (action === "none") return;
        // The session lives on the host it came from: switch back, then open it once that list lands.
        switchServer(serverId); showRepos();
        notifiedOpen = { serverId, sessionId: session.id };   // after the switch, which clears it
      };
    } catch (_) { /* Chrome on Android only notifies through a service worker. */ }
  }
}

function openNotifiedSession() {
  if (!notifiedOpen || notifiedOpen.serverId !== hub.activeId || !listedSessions.has(notifiedOpen.sessionId)) return;
  const id = notifiedOpen.sessionId;
  notifiedOpen = null;
  openSession(id);
}

function renderNotifySetting() {
  $("notify-section").hidden = !canNotify;
  if (!canNotify) return;
  const blocked = Notification.permission === "denied";
  $("notify-toggle").checked = notificationsOn();
  $("notify-toggle").disabled = blocked;
  $("notify-note").hidden = !blocked;
}

$("notify-toggle").addEventListener("change", async e => {
  if (!e.target.checked) localStorage.setItem(NOTIFY_OFF_KEY, "1");
  else {
    localStorage.removeItem(NOTIFY_OFF_KEY);
    if (Notification.permission === "default") await Notification.requestPermission();
  }
  renderNotifySetting();
});

function showSettings() {
  if (currentSession && !wideLayout.matches) return;   // a phone hides the tab bar during session detail
  topLevelTab = "settings";
  $("tab-settings").classList.add("is-active");
  $("tab-repos").classList.remove("is-active");
  $("sessions").classList.add("hidden");
  $("settings").classList.remove("hidden");
  renderServerList();
  renderNotifySetting();
  hostProjects = null; projectsState = { busy: false, error: "" };
  renderProjects();
  if (activeCapabilities().includes("host.v1")) send({ type: "listProjects" });
  projectGGModes = {};
  loadProjectGGModes();
}

// ---- Projects on the active server: add one by its path there, or forget one. A Linux host
// has no app to do it in, only its CLI.
let hostProjects = null;   // the server's projects, once listed
let projectsState = { busy: false, error: "" };
let projectGGModes = {};   // project id → "auto", "on" or "off", from the host's snapshot

// Each project's gg mode is in the host's snapshot, not the project list.
async function loadProjectGGModes() {
  if (!activeCapabilities().includes("host.projects.ggMode.v1")) return;
  const server = hub.activeId;
  const result = await hostRequest({ snapshot: {} });
  const projects = result && result.snapshot && result.snapshot.snapshot && result.snapshot.snapshot.projects;
  if (server !== hub.activeId || !projects) return;
  projectGGModes = Object.fromEntries(projects.map(project => [project.id, project.ggMode || "auto"]));
  renderProjects();
}

function renderProjects() {
  const section = $("projects-section");
  section.hidden = !activeCapabilities().includes("host.v1") || hostProjects === null;
  if (section.hidden) return;
  const list = $("project-list");
  list.replaceChildren();
  for (const project of hostProjects) {
    const row = el("div", "project-row");
    row.append(el("span", "project-row-name", project.name));
    if (projectGGModes[project.id]) {
      const mode = document.createElement("select");
      mode.className = "project-gg-mode";
      mode.setAttribute("aria-label", `gg stacks for ${project.name}`);
      mode.title = "gg stacks: Auto turns them on when the repository has a gg config";
      for (const [value, label] of [["auto", "gg: Auto"], ["on", "gg: On"], ["off", "gg: Off"]]) mode.append(new Option(label, value));
      mode.value = projectGGModes[project.id];
      mode.disabled = projectsState.busy;
      mode.onchange = async () => {
        const previous = projectGGModes[project.id];
        projectGGModes[project.id] = mode.value;
        if (!await projectRequest({ setProjectGGMode: { projectID: project.id, mode: mode.value } })) {
          projectGGModes[project.id] = previous;
          renderProjects();
        }
      };
      row.append(mode);
    }
    const remove = el("button", "change-action is-danger", "Remove");
    remove.type = "button";
    remove.disabled = projectsState.busy;
    remove.setAttribute("aria-label", `Remove ${project.name}`);
    remove.onclick = () => {
      if (confirm(`Remove ${project.name} from this server? Its sessions leave the list; the repository and its worktrees stay on disk.`)) projectRequest({ removeProject: { projectID: project.id } });
    };
    row.append(remove);
    list.append(row);
  }
  if (!hostProjects.length) list.append(el("p", "perm-meta", "No projects yet."));
  $("project-error").textContent = projectsState.error;
  $("project-error").classList.toggle("hidden", !projectsState.error);
  $("project-add").disabled = projectsState.busy;
  $("project-path").disabled = projectsState.busy;
}

async function projectRequest(request) {
  if (projectsState.busy) return false;
  const server = hub.activeId;
  projectsState = { busy: true, error: "" };
  renderProjects();
  const result = await hostRequest(request, 120000);
  if (server !== hub.activeId) return false;
  const error = result && result.failure && result.failure.error;
  const failure = error && error.projectBusy ? "Stop the sessions, runs and terminals in its worktrees first." : hostFailure(result);
  projectsState = { busy: false, error: failure || "" };
  renderProjects();
  send({ type: "listProjects" });
  loadProjectGGModes();   // an added project lists its mode too
  return !failure;
}

async function addProject() {
  const path = $("project-path").value.trim().replace(/\/+$/, "");
  if (!path) return;
  if (!path.startsWith("/")) {
    projectsState.error = "Enter the repository's full path on the server.";
    return renderProjects();
  }
  const displayName = path.split("/").pop() || path;
  if (await projectRequest({ addProject: { path, displayName, kind: "git" } })) $("project-path").value = "";
}

$("project-add").onclick = addProject;
listen("project-path", "keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); addProject(); } });

$("tab-repos").addEventListener("click", showRepos);
$("tab-settings").addEventListener("click", showSettings);
$("fab-new-session").onclick = showCreateSheet;
$("status").onclick = () => { if (!currentSession || wideLayout.matches) showSettings(); };

// The tab a session opens on: Chat on a phone. A wide window always shows the chat, so its panel
// starts on Changes, or Files for a folder, which has no changes.
function homeTab() {
  if (!wideLayout.matches) return "chat";
  return isFolderSummary(currentSession ? listedSessions.get(currentSession) : null) ? "files" : "changes";
}

// Crossing the breakpoint only changes what is visible. The one tab change: a window that turns
// wide while on Chat moves the panel to its own first tab, since Chat is the middle column there.
// Any other tab keeps its navigation, such as an open diff or a live terminal.
wideLayout.addEventListener("change", () => {
  if (!currentSession) return;
  if (wideLayout.matches && activeTab === "chat") showTab(homeTab());
  else $("transcript").classList.toggle("hidden", activeTab !== "chat" && !wideLayout.matches);
});

// Desktop panes: either side folds away, and the panel is as wide as it was last dragged.
const paneState = (() => {
  try { return JSON.parse(localStorage.getItem("alas.panes")) || {}; } catch { return {}; }
})();
function applyPanes() {
  document.body.classList.toggle("side-collapsed", !!paneState.sideCollapsed);
  document.body.classList.toggle("panel-collapsed", !!paneState.panelCollapsed);
  if (paneState.panelWidth) document.documentElement.style.setProperty("--panel-w", paneState.panelWidth + "px");
}
function savePanes() {
  localStorage.setItem("alas.panes", JSON.stringify(paneState));
  applyPanes();
}
function togglePane(key) {
  paneState[key] = !paneState[key];
  savePanes();
}
applyPanes();
$("toggle-side").addEventListener("click", () => togglePane("sideCollapsed"));
$("toggle-panel").addEventListener("click", () => togglePane("panelCollapsed"));
// The wide sidebar's own toolbar, as on the Mac: search, new session, hide.
$("side-collapse").addEventListener("click", () => togglePane("sideCollapsed"));
$("side-new").addEventListener("click", showCreateSheet);
function setSideSearch(open) {
  document.body.classList.toggle("side-search", open);
  $("side-search").setAttribute("aria-pressed", String(open));
}
// A search or filter set in a narrow window stays visible when it widens, rather than filtering
// the sidebar from behind a closed search button.
wideLayout.addEventListener("change", () => {
  if (wideLayout.matches && (repoSearchQuery || repoActiveFilter !== "all")) setSideSearch(true);
});
$("side-search").addEventListener("click", () => {
  const open = !document.body.classList.contains("side-search");
  setSideSearch(open);
  if (open) { showRepos(); $("repo-search-input").focus(); return; }
  // Closing drops the query and the filter, which a hidden field would otherwise keep applying.
  $("repo-search-input").value = "";
  repoSearchQuery = "";
  $("repo-filters").querySelector('[data-filter="all"]').click();
});
// The panel's icon rail stays visible while the panel is folded; picking a tab unfolds it.
$("detail-tabs").addEventListener("click", () => { if (wideLayout.matches && paneState.panelCollapsed) togglePane("panelCollapsed"); });
document.addEventListener("keydown", event => {
  if (!wideLayout.matches || !(event.metaKey || event.ctrlKey) || event.shiftKey || event.key.toLowerCase() !== "b") return;
  event.preventDefault();
  togglePane(event.altKey ? "panelCollapsed" : "sideCollapsed");
});
// The middle column of a wide window: the chat, and beside it in tabs the open document (a diff or
// a file) and the open terminal. Their views move out of the panel, which keeps its lists.
let centerTab = "chat";   // "chat" | "document" | "terminal"
let terminalTitle = null;
const centerViews = [["diff-view", "changes"], ["file-view", "files"], ["terminal-view", "terminal"]];

function placeCenterViews() {
  for (const [id, home] of centerViews) {
    const parent = wideLayout.matches ? $("center-detail") : $(home);
    if ($(id).parentElement !== parent) parent.appendChild($(id));
  }
  if (!wideLayout.matches) {
    // A phone shows one section: the one holding what the middle showed, which a tab switch would close.
    if (centerTab === "terminal") showTab("terminal", true);
    else if (detailStack.length) showTab(detailStack[detailStack.length - 1].tab, true);
    setCenter("chat");
  } else if (detailStack.length) setCenter("document");
  else renderCenterTabs();
}

function setCenter(tab) {
  centerTab = tab;
  document.body.dataset.center = tab;
  renderCenterTabs();
}

function renderCenterTabs() {
  const strip = $("center-tabs");
  strip.innerHTML = "";
  const top = detailStack[detailStack.length - 1];
  const tabs = [["chat", (currentSession && sessionTitles.get(currentSession)) || "Chat", null]];
  if (top) tabs.push(["document", top.path.split("/").pop(), () => closeDetailLevel()]);
  if (terminalTitle) tabs.push(["terminal", terminalTitle, () => terminals.closeView()]);
  for (const [id, label, close] of tabs) {
    const tab = el("div", "ctab" + (id === centerTab ? " is-active" : ""));
    tab.setAttribute("role", "tab");
    tab.setAttribute("aria-selected", String(id === centerTab));
    const name = el("button", "ctab-name", label);
    name.type = "button";
    if (id === "document") name.title = top.path;
    name.onclick = () => setCenter(id);
    tab.append(name);
    if (close) {
      const x = el("button", "ctab-close", "×");
      x.type = "button";
      x.setAttribute("aria-label", "Close " + label);
      x.onclick = close;
      tab.append(x);
    }
    strip.append(tab);
  }
}

placeCenterViews();
wideLayout.addEventListener("change", placeCenterViews);
document.addEventListener("keydown", event => {
  if (event.key !== "Escape" || !wideLayout.matches || centerTab !== "document" || document.querySelector(".sheet:not(.hidden)")) return;
  if (event.target.closest && event.target.closest("textarea, input")) return;
  closeDetailLevel();
});
$("panel-resize").addEventListener("pointerdown", event => {
  event.preventDefault();
  const handle = event.currentTarget;
  handle.setPointerCapture(event.pointerId);
  document.body.classList.add("resizing");
  const move = e => {
    // Keep the chat at least 420px wide and the panel at least 300px.
    // The icon rail sits between the panel and the window's edge.
    const side = paneState.sideCollapsed ? 0 : $("sessions").offsetWidth || 280;
    const rail = $("detail-tabs").offsetWidth;
    paneState.panelWidth = Math.round(Math.max(300, Math.min(window.innerWidth - side - rail - 420, window.innerWidth - rail - e.clientX)));
    applyPanes();
  };
  const up = () => {
    handle.removeEventListener("pointermove", move);
    document.body.classList.remove("resizing");
    savePanes();
  };
  handle.addEventListener("pointermove", move);
  handle.addEventListener("pointerup", up, { once: true });
  handle.addEventListener("pointercancel", up, { once: true });
});

// --- hub settings ------------------------------------------------------------

// Ctrl/Cmd+K: jump to a session or run a command by typing part of its name. Ctrl/Cmd+1–9 opens the
// sidebar's sessions in order.
let paletteItems = [];
let paletteShown = [];
let paletteIndex = 0;

function paletteCommands() {
  const items = [];
  const sessions = [...listedSessions.values()].sort((a, b) =>
    RemoteSessionOrdering.sessionIsActive(b) - RemoteSessionOrdering.sessionIsActive(a) || sessionRecencyMs(b) - sessionRecencyMs(a));
  for (const s of sessions) {
    const hint = [s.worktree && s.worktree.branch, RemoteSessionOrdering.sessionIsActive(s) ? "" : "closed"].filter(Boolean).join(" · ");
    items.push({ label: sessionTitles.get(s.id) || s.title || "Session", hint, run: () => openSession(s.id) });
  }
  const command = (label, run, hint = "") => items.push({ label, hint, run });
  command("New session", showCreateSheet);
  if (currentSession) {
    const tabs = !$("detail-tabs").classList.contains("hidden");
    for (const [name, label] of [["changes", "Changes"], ["files", "Files"], ["terminal", "Terminal"]]) {
      if (tabs && !$("tab-" + name).classList.contains("hidden")) command("Show " + label, () => showTab(name));
    }
    if (tabs && !$("tab-terminal").classList.contains("hidden")) command("New terminal", () => { showTab("terminal"); $("terminal-new").click(); });
    command("Rename session", () => showRenameSheet(currentSession));
    command("Session actions…", showSessionActions);
  }
  if (wideLayout.matches) {
    const mod = /Mac|iPhone|iPad/.test(navigator.platform) ? "⌘" : "Ctrl ";
    command("Toggle sidebar", () => togglePane("sideCollapsed"), mod + "B");
    command("Toggle panel", () => togglePane("panelCollapsed"), mod + (mod === "⌘" ? "⌥B" : "Alt B"));
  }
  if (!currentSession || wideLayout.matches) command("Settings", showSettings);
  return items;
}

function showPalette() {
  paletteItems = paletteCommands();
  paletteIndex = 0;
  $("palette-input").value = "";
  $("palette").classList.remove("hidden");
  renderPalette();
  requestAnimationFrame(() => $("palette-input").focus());
}

function hidePalette() {
  $("palette").classList.add("hidden");
}

function renderPalette() {
  const words = $("palette-input").value.toLowerCase().split(/\s+/).filter(Boolean);
  paletteShown = paletteItems.filter(item => words.every(w => `${item.label} ${item.hint}`.toLowerCase().includes(w)));
  paletteIndex = Math.max(0, Math.min(paletteIndex, paletteShown.length - 1));
  const list = $("palette-list");
  list.innerHTML = "";
  paletteShown.forEach((item, i) => {
    const row = el("div", "pal-row" + (i === paletteIndex ? " sel" : ""));
    row.setAttribute("role", "option");
    row.setAttribute("aria-selected", String(i === paletteIndex));
    row.append(el("span", "pal-label", item.label));
    if (item.hint) row.append(el("span", "pal-hint", item.hint));
    row.onmousedown = event => { event.preventDefault(); runPaletteItem(item); };
    list.append(row);
  });
  if (!paletteShown.length) list.append(el("p", "pal-empty", "No matches"));
  if (list.children[paletteIndex]) list.children[paletteIndex].scrollIntoView({ block: "nearest" });
}

function runPaletteItem(item) {
  hidePalette();
  if (item) item.run();
}

listen("palette-input", "input", () => { paletteIndex = 0; renderPalette(); });
listen("palette-input", "keydown", event => {
  if (event.key === "ArrowDown" || event.key === "ArrowUp") {
    event.preventDefault();
    const n = paletteShown.length;
    if (n) paletteIndex = (paletteIndex + (event.key === "ArrowDown" ? 1 : n - 1)) % n;
    renderPalette();
  } else if (event.key === "Enter") {
    event.preventDefault();
    runPaletteItem(paletteShown[paletteIndex]);
  } else if (event.key === "Escape") {
    event.stopPropagation();   // the document's Escape would close an open diff too
    hidePalette();
  }
});
$("palette").onclick = event => { if (event.target.id === "palette") hidePalette(); };
// Capture: a focused terminal swallows keys before they bubble. It keeps plain Ctrl ones, which its
// shell uses (Ctrl+K kills the line), and gives up Cmd ones.
document.addEventListener("keydown", event => {
  if (!(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey) return;
  if (!event.metaKey && event.target.closest && event.target.closest("#terminal-screen")) return;
  const key = event.key.toLowerCase();
  const otherSheet = [...document.querySelectorAll(".sheet:not(.hidden)")].some(sheet => sheet.id !== "palette");
  if (otherSheet || !$("gate").classList.contains("hidden")) return;
  if (key === "k") {
    event.preventDefault();
    event.stopPropagation();
    if ($("palette").classList.contains("hidden")) showPalette(); else hidePalette();
  } else if (/^[1-9]$/.test(key)) {
    const row = document.querySelectorAll("#session-list [data-session-id]")[Number(key) - 1];
    if (!row) return;
    event.preventDefault();
    event.stopPropagation();
    hidePalette();
    openSession(row.dataset.sessionId);
  }
}, true);

function serverDotClass(link, counts) {
  if (!link) return "off";
  switch (link.state) {
    case "online": return counts.running > 0 ? "run" : "idle";
    case "connecting": return "connecting";
    case "unauthorized": return "warn";
    case "blocked": return "warn";
    default: return "off";
  }
}

function serverSubtitle(server, link) {
  const where = (link && link.lastOrigin) || server.lastOrigin || server.origins[0];
  if (!link) return where;
  switch (link.state) {
    case "online": return link.legacy ? `${where} · Older Alas` : where;
    case "connecting": return `${where} · Connecting…`;
    case "unauthorized": return "Pair again";
    case "blocked": return "Address not allowed";
    case "offline": return `${where} · Offline`;
    default: return where;
  }
}

function renderServerList() {
  const box = $("server-list");
  box.innerHTML = "";
  const active = activeServer();
  for (const server of hub.servers) {
    const link = links.get(server.id);
    const counts = RemoteHubRegistry.serverBadgeCounts(server, link && link.counts, active, gatewayCounts);
    const row = el("div", "server-row" + (server.id === hub.activeId ? " is-active" : ""));
    row.setAttribute("role", "button");
    row.tabIndex = 0;
    row.append(el("span", "dot " + serverDotClass(link, counts)));
    row.append(peerIcon(server.icon));
    const main = el("div", "server-main");
    main.append(el("div", "server-name", server.name || server.lastOrigin));
    main.append(el("div", "server-origin", serverSubtitle(server, link)));
    row.append(main);
    if (server.id === hub.activeId) {
      const online = link && link.state === "online" && latency.ms !== null;
      row.append(el("span", "server-latency", online ? `${latency.ms} ms` : ""));
    }
    if (counts.attention > 0) row.append(el("span", "tab-count", String(counts.attention)));
    const menu = el("button", "iconbtn server-menu", "⋯");
    menu.type = "button";
    menu.setAttribute("aria-label", `Actions for ${server.name || server.lastOrigin}`);
    menu.onclick = (e) => { e.stopPropagation(); showServerActions(server.id); };
    row.append(menu);
    const activate = () => { if (server.id !== hub.activeId) { switchServer(server.id); showRepos(); } };
    row.onclick = activate;
    // e.target === row excludes a keydown bubbled up from the menu button —
    // without it, Enter/Space on a focused "⋯" both switched the server by
    // mistake and, via preventDefault(), suppressed the button's own
    // synthesized click, making the Re-pair/Forget menu unreachable by
    // keyboard entirely.
    row.onkeydown = (e) => { if (e.target === row && (e.key === "Enter" || e.key === " ")) { e.preventDefault(); activate(); } };
    box.append(row);
  }
}

function renderSettingsBadge() {
  const badge = $("tab-settings-badge");
  const active = activeServer();
  const effective = hub.servers.map((s) => ({
    id: s.id,
    counts: RemoteHubRegistry.serverBadgeCounts(s, (links.get(s.id) || {}).counts, active, gatewayCounts),
  }));
  const total = RemoteHubRegistry.otherAttentionTotal(effective, hub.activeId);
  badge.textContent = total > 0 ? String(total) : "";
  badge.classList.toggle("hidden", total === 0);
}

let addServerTarget = null;   // client id when re-pairing a specific server, else null
let addServerBusy = false;

function showAddServerSheet(targetId) {
  addServerTarget = targetId || null;
  const target = addServerTarget ? hub.servers.find((s) => s.id === addServerTarget) : null;
  $("add-server-title").replaceChildren(...(target ? [peerIcon(target.icon), `Re-pair ${target.name || target.lastOrigin}`] : ["Add server"]));
  $("add-server-link").value = "";
  $("add-server-address").value = target ? (target.lastOrigin || "") : "";
  $("add-server-code").value = "";
  $("add-server-manual").open = false;
  $("add-server-error").classList.add("hidden");
  $("add-server-submit").disabled = false;
  $("add-server-sheet").classList.remove("hidden");
  $("add-server-link").focus();
}

function hideAddServerSheet() {
  if (addServerBusy) return;
  $("add-server-sheet").classList.add("hidden");
  addServerTarget = null;
}

function showAddServerError(message) {
  const box = $("add-server-error");
  box.textContent = message;
  box.classList.remove("hidden");
}

async function submitAddServer() {
  if (addServerBusy) return;
  let input = RemoteHubRegistry.parsePairingLink($("add-server-link").value);
  if (!input) input = RemoteHubRegistry.parseManualPairing($("add-server-address").value, $("add-server-code").value);
  if (!input) { showAddServerError("That doesn't look like an Alas pairing link."); return; }
  addServerBusy = true;
  $("add-server-submit").disabled = true;
  $("add-server-error").classList.add("hidden");
  const wasEmpty = !hub.activeId;
  try {
    const server = await pairAndAdd(input, { activate: wasEmpty || addServerTarget === hub.activeId, targetId: addServerTarget });
    addServerBusy = false;
    hideAddServerSheet();
    if (wasEmpty) hideGate();
    if (!wasEmpty && server.id !== hub.activeId) renderServerList();
  } catch (err) {
    addServerBusy = false;
    $("add-server-submit").disabled = false;
    showAddServerError(pairingErrorMessage(err));
  }
}

let serverActionsTarget = null;

function showServerActions(id) {
  const server = hub.servers.find((s) => s.id === id);
  if (!server) return;
  serverActionsTarget = id;
  $("server-actions-title").replaceChildren(peerIcon(server.icon), server.name || server.lastOrigin);
  renderServerUpdate();
  $("server-actions-sheet").classList.remove("hidden");
}

// A host advertising host.update.v1 installs the latest release when its own browser asks; requests
// ride the active server's socket, so only that one is offered it.
let hostUpdate = null;   // { id, from, busy, dropped, note } for the one update this browser asked for

function renderServerUpdate() {
  const id = serverActionsTarget;
  const link = id && links.get(id);
  const mine = hostUpdate && hostUpdate.id === id ? hostUpdate : null;
  const offered = !!link && id === hub.activeId && link.state === "online"
    && (link.capabilities || []).includes("host.update.v1");
  const button = $("server-update");
  button.hidden = !offered && !(mine && mine.busy);
  button.disabled = !offered || !!(mine && mine.busy);
  button.textContent = mine && mine.busy ? "Updating…" : "Update host";
  const note = mine ? mine.note : (link && link.hostVersion ? `alas-host ${link.hostVersion}` : "");
  $("server-update-note").textContent = note;
  $("server-update-note").hidden = !note;
}

function finishHostUpdate(note) {
  hostUpdate = { id: hostUpdate.id, busy: false, note };
  if (!$("server-actions-sheet").classList.contains("hidden")) renderServerUpdate();
}

async function updateHost() {
  const id = serverActionsTarget;
  const link = id && links.get(id);
  if (!link || id !== hub.activeId || (hostUpdate && hostUpdate.busy)) return;
  const update = { id, from: link.hostVersion, busy: true, dropped: false,
    note: "Installing the latest release. The host restarts if there is one, which can take a few minutes." };
  hostUpdate = update;
  renderServerUpdate();
  // Homebrew may download a whole release.
  const result = await hostRequest({ updateHost: {} }, 900000);
  if (hostUpdate !== update || !update.busy) return;   // restarted, or replaced, meanwhile
  finishHostUpdate(hostFailure(result) || "This host is up to date.");
}

function hideServerActions() {
  $("server-actions-sheet").classList.add("hidden");
  serverActionsTarget = null;
}

function forgetServer(id) {
  const wasActive = hub.activeId === id;
  if (wasActive) resetServerScopedState();
  RemoteHubRegistry.forgetServer(hub, id);
  RemoteHubRegistry.save(localStorage, hub);
  links.remove(id);
  if (!wasActive) {
    refreshHubViews();
    return;
  }
  const online = links.all().filter((l) => l.state === "online").map((l) => l.id);
  const next = RemoteHubRegistry.fallbackActiveId(hub, online);
  if (next) { switchServer(next); return; }
  refreshHubViews();
  showPairGate();
}

$("add-server").onclick = () => showAddServerSheet(null);
$("add-server-submit").onclick = submitAddServer;
$("add-server-cancel").onclick = hideAddServerSheet;
$("add-server-sheet").onclick = (e) => { if (e.target.id === "add-server-sheet") hideAddServerSheet(); };
listen("add-server-link", "keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); submitAddServer(); } });
listen("add-server-code", "keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); submitAddServer(); } });
$("server-update").onclick = updateHost;
$("server-repair").onclick = () => { const id = serverActionsTarget; hideServerActions(); showAddServerSheet(id); };
$("server-forget").onclick = () => {
  const id = serverActionsTarget;
  const server = hub.servers.find((s) => s.id === id);
  hideServerActions();
  if (server && confirm(`Forget ${server.name || server.lastOrigin}? You will need a new pairing link to add it again.`)) forgetServer(id);
};
$("server-actions-close").onclick = hideServerActions;
$("server-actions-sheet").onclick = (e) => { if (e.target.id === "server-actions-sheet") hideServerActions(); };
$("gate-pair").onclick = () => {
  const active = hub.activeId ? links.get(hub.activeId) : null;
  showAddServerSheet(active && active.state === "unauthorized" ? hub.activeId : null);
};

function setDetailTitle(sessionId) {
  $("detail-title").textContent = sessionTitles.get(sessionId) || "Session";
  renderCenterTabs();
}

function setDetailSubtitle(sessionId) {
  const summary = listedSessions.get(sessionId);
  const branch = summary && summary.worktree ? summary.worktree.branch : null;
  const streamState = lastStreamingState === "idle" ? "idle" : "streaming";
  $("panel-branch").textContent = branch || "";
  const el2 = $("detail-subtitle");
  el2.innerHTML = "";
  el2.classList.toggle("streaming", streamState === "streaming");
  const state = el("span", "subtitle-state");
  state.append(el("span", `dot ${streamState === "streaming" ? "run" : "idle"}`), document.createTextNode(streamState));
  el2.append(state);
  if (branch) {
    el2.append(el("span", "subtitle-sep", "·"), el("span", "subtitle-branch", branch));
  }
}

function handlePromptRequest(kind, sessionId, payload) {
  // A side question's approvals, questions and forms block its answer; they show over the side sheet.
  if (isSideSession(sessionId)) return showPromptRequest(kind, sessionId, payload);
  if (sessionId !== currentSession) return;
  if (createState.open) {
    deferredCreatePrompt = { kind, sessionId, payload };
    return;
  }
  showPromptRequest(kind, sessionId, payload);
}

// One sheet per kind, shared by the open session and its side question: a request
// from the other one waits until the sheet frees up.
let heldPrompts = [];   // [{ kind, sessionId, payload }]

function isSideSession(id) { return !!sideQuestion && !!id && id === sideQuestion.sideSessionId; }

function promptState(kind) {
  return { permission: permState, question: questionState, plan: planState, elicitation: elicitationState }[kind];
}

function hidePromptSheet(kind) {
  ({ permission: hidePermission, question: hideQuestion, plan: hidePlan, elicitation: hideElicitation })[kind]();
}

// Shows the next request held for a sheet of `kind` that just freed up.
function releaseHeldPrompt(kind) {
  const i = heldPrompts.findIndex(p => p.kind === kind && (p.sessionId === currentSession || isSideSession(p.sessionId)));
  if (i < 0) return;
  const [next] = heldPrompts.splice(i, 1);
  showPromptRequest(next.kind, next.sessionId, next.payload);
}

function promptResolved(kind, sessionId) {
  heldPrompts = heldPrompts.filter(p => p.kind !== kind || p.sessionId !== sessionId);
  const state = promptState(kind);
  if (state && state.sessionId === sessionId) hidePromptSheet(kind);
}

function showPromptRequest(kind, sessionId, payload) {
  const shown = promptState(kind);
  if (shown && shown.sessionId !== sessionId && !$(kind).classList.contains("hidden")) {
    // A re-send replaces what was held for that session.
    heldPrompts = heldPrompts.filter(p => p.kind !== kind || p.sessionId !== sessionId);
    heldPrompts.push({ kind, sessionId, payload });
    return;
  }
  if (kind === "permission") {
    showPermission(sessionId, payload);
  } else if (kind === "question") {
    showQuestion(sessionId, payload);
  } else if (kind === "plan") {
    showPlan(sessionId, payload);
  } else {
    showElicitation(sessionId, payload);
  }
}

function replayDeferredCreatePrompt() {
  const prompt = deferredCreatePrompt;
  deferredCreatePrompt = null;
  if (!prompt || prompt.sessionId !== currentSession) return;
  showPromptRequest(prompt.kind, prompt.sessionId, prompt.payload);
}

function clearDeferredCreatePrompt(kind, sessionId) {
  if (deferredCreatePrompt && deferredCreatePrompt.kind === kind && deferredCreatePrompt.sessionId === sessionId) {
    deferredCreatePrompt = null;
  }
}

function showRenameSheet(sessionId) {
  renameTarget = sessionId;
  const input = $("rename-input");
  input.value = sessionTitles.get(sessionId) || "";
  $("rename-sheet").classList.remove("hidden");
  requestAnimationFrame(() => { input.focus(); input.select(); });
}

function hideRenameSheet() {
  $("rename-sheet").classList.add("hidden");
  renameTarget = null;
}

function submitRename() {
  if (!renameTarget) return;
  const title = $("rename-input").value.trim();
  if (!title) return;
  send({ type: "renameSession", sessionId: renameTarget, title });
  hideRenameSheet();
}

// ---- Session actions, as the phone offers them: rename the session or its branch, archive the
// session, and archive or delete its worktree. The sheet keeps what the user saw when they opened it,
// so the host refuses a worktree that has changed since.
let sessionActions = null;   // { sessionId, targets, step, busy, error, overrule, scripts }

function sessionActionTargets() {
  const summary = currentSession && listedSessions.get(currentSession);
  const caps = activeCapabilities();
  const own = sessionWorktree();
  const listed = summary && summary.worktree;
  return {
    branch: own && caps.includes("host.worktrees.renameBranch.v1") && !listed.isFolder && listed.branch ? listed.branch : null,
    worktree: own && own.worktree,
    run: own && caps.includes("host.runs.scripts.v1") ? own.worktree : null,
    // A session a gateway relays lives on another machine.
    archive: Boolean(summary && !summary.serverId && caps.includes("host.sessions.v1")),
    // Never the main checkout or a folder, and only one the host can tell apart from a replacement.
    removal: own && caps.includes("host.worktrees.lifecycle.v1") && !listed.isMain && !listed.isFolder && listed.lineageID && listed.branch
      ? { worktree: own.worktree, lineageID: listed.lineageID, branch: listed.branch } : null,
  };
}

function showSessionActions() {
  if (!currentSession) return;
  sessionActions = { sessionId: currentSession, targets: sessionActionTargets(), step: "menu", busy: "", error: "", overrule: null };
  renderSessionActions();
  $("session-actions-sheet").classList.remove("hidden");
}

function hideSessionActions(force) {
  if (!sessionActions || (sessionActions.busy && !force)) return;
  $("session-actions-sheet").classList.add("hidden");
  sessionActions = null;
}

function renderSessionActions() {
  const state = sessionActions;
  if (!state) return;
  const { targets } = state;
  const body = $("session-actions-body");
  body.replaceChildren();
  $("session-actions-error").textContent = state.error;
  $("session-actions-error").classList.toggle("hidden", !state.error);
  $("session-actions-close").textContent = state.step === "menu" ? "Close" : "Cancel";
  $("session-actions-close").disabled = Boolean(state.busy);
  const note = (text) => body.append(el("p", "sheet-note", text));
  const option = (label, run, destructive) => {
    const button = el("button", "option-btn" + (destructive ? " is-destructive" : ""), label);
    button.type = "button";
    button.disabled = Boolean(state.busy);
    button.onclick = run;
    body.append(button);
  };
  const step = (name) => () => { state.step = name; state.error = ""; renderSessionActions(); };
  if (state.busy) return note(state.busy);
  switch (state.step) {
    case "menu":
      if (targets.run) option("Run…", () => { step("run")(); loadRunScripts(); });
      option("Rename session…", () => { hideSessionActions(); showRenameSheet(state.sessionId); });
      if (targets.branch) option("Rename branch…", step("branch"));
      if (targets.archive) option("Archive session…", step("archiveSession"), true);
      if (targets.removal) {
        option("Archive worktree", () => removeSessionWorktree("archive", false, false));
        option("Delete worktree…", step("delete"), true);
      }
      break;
    case "branch": {
      const input = el("input", "sheet-input");
      input.type = "text"; input.autocomplete = "off"; input.spellcheck = false;
      input.setAttribute("autocapitalize", "none"); input.setAttribute("aria-label", "Branch");
      input.value = targets.branch;
      const submit = () => renameSessionBranch(input.value.trim());
      input.onkeydown = (event) => { if (event.key === "Enter") { event.preventDefault(); submit(); } };
      const rename = el("button", "btn-submit", "Rename");
      rename.type = "button";
      rename.onclick = submit;
      body.append(input, rename);
      requestAnimationFrame(() => { input.focus(); input.select(); });
      break;
    }
    case "run":
      if (!state.scripts) { note("Loading scripts…"); break; }
      if (!state.scripts.length) note("This worktree has no run scripts.");
      for (const script of state.scripts) {
        const row = el("div", "project-row");
        row.append(el("span", "project-row-name", script.name));
        for (const [action, label] of [["start", "Run"], ["restart", "Restart"], ["stop", "Stop"]]) {
          const button = el("button", "change-action" + (action === "stop" ? " is-danger" : ""), label);
          button.type = "button";
          button.setAttribute("aria-label", `${label} ${script.name}`);
          button.onclick = () => runScript(action, script);
          row.append(button);
        }
        body.append(row);
      }
      break;
    case "archiveSession":
      note("The session stops and leaves the session list.");
      option("Archive session", archiveSessionFromActions, true);
      break;
    case "delete":
      note("Its folder is removed from the machine. The branch is deleted too once it's merged.");
      option("Delete worktree", () => removeSessionWorktree("delete", false, false), true);
      break;
    case "overrule": {
      const held = state.overrule;
      note(held.message);
      option(held.kind === "force" ? "Delete anyway" : "Discard changes",
        () => removeSessionWorktree(held.removal, held.force || held.kind === "force", held.discard || held.kind === "discard"), true);
      break;
    }
  }
}

// Sends `request` with the sheet showing `busy`; resolves with the host's result, or null once the sheet has gone.
async function sessionActionRequest(busy, request, timeoutMs) {
  const state = sessionActions;
  state.busy = busy; state.error = "";
  renderSessionActions();
  const result = await hostRequest(request, timeoutMs);
  if (sessionActions !== state) return null;
  state.busy = "";
  return result;
}

// After an archive or delete the session is gone from its list: back to the list.
function finishSessionActions(sessionId) {
  hideSessionActions(true);
  if (currentSession === sessionId) showSessions();
}

async function renameSessionBranch(branch) {
  const state = sessionActions;
  if (!branch || branch === state.targets.branch) return;
  const result = await sessionActionRequest("Renaming branch…",
    { renameBranch: { worktree: state.targets.worktree, from: state.targets.branch, to: branch } });
  if (!result) return;
  const failure = hostFailure(result);
  if (failure) { state.error = failure; return renderSessionActions(); }
  hideSessionActions(true);
  if (currentSession === state.sessionId) requestChanges();
}

async function loadRunScripts() {
  const state = sessionActions;
  const result = await hostRequest({ listRunScripts: { worktree: state.targets.run } });
  if (sessionActions !== state) return;
  state.error = hostFailure(result) || "";
  state.scripts = ((result.runScripts || {}).scripts || [])
    .map(s => ({ key: `${s.scope}:${s.fileName}`, name: s.name }));
  renderSessionActions();
}

async function runScript(action, script) {
  const state = sessionActions;
  const verb = { start: "startRun", restart: "restartRun", stop: "stopRun" }[action];
  const busy = `${action === "stop" ? "Stopping" : action === "restart" ? "Restarting" : "Starting"} ${script.name}…`;
  const result = await sessionActionRequest(busy, { [verb]: { scriptKey: script.key, worktree: state.targets.run } }, 120000);
  if (!result) return;
  // A launch the host refused still answers `runStart`.
  const start = (result.runStart || {}).start || {};
  const failure = start.refused ? start.refused.message || "The machine didn't start it."
    : start.alreadyStarting ? "It's already starting."
    : start.projectUnavailable ? "Its project is no longer on the machine."
    : hostFailure(result);
  if (failure) { state.error = failure; return renderSessionActions(); }
  hideSessionActions(true);
  if (start.started && start.started.runID) followRunConsole(start.started.runID, state.sessionId);
}

// Opens a run's console once the host's run record names it: it can trail the accepted launch.
// ponytail: polls the whole host snapshot for ~10 s; subscribe to run events if that gets heavy.
async function followRunConsole(runID, sessionId) {
  if (!terminals.available) return;
  for (let tries = 0; tries < 30 && currentSession === sessionId; tries++) {
    const result = await hostRequest({ snapshot: {} });
    const runs = (((result.snapshot || {}).snapshot) || {}).runs || [];
    const run = runs.find(r => r.id === runID);
    if (run && !(run.status || {}).starting) {
      if (run.consoleIsHidden === false && run.sessionID && currentSession === sessionId) {
        showTab("terminal");
        terminals.openConsole(run.sessionID);
      }
      return;
    }
    if (!run && tries > 0) return;   // rolled back or superseded
    await new Promise(resolve => setTimeout(resolve, 300));
  }
}

async function archiveSessionFromActions() {
  const state = sessionActions;
  const result = await sessionActionRequest("Archiving session…", { archiveSession: { sessionID: state.sessionId } }, 120000);
  if (!result) return;
  const failure = hostFailure(result);
  if (failure) { state.error = failure; state.step = "menu"; return renderSessionActions(); }
  finishSessionActions(state.sessionId);
}

// `force` and `discard` overrule a refusal the user saw. The host stops the worktree's sessions and
// terminals first, which can take minutes.
async function removeSessionWorktree(removal, force, discard) {
  const state = sessionActions;
  const { worktree, lineageID, branch } = state.targets.removal;
  const request = removal === "archive"
    ? { archiveWorktree: { worktree, lineageID, branch, discardUnsavedEdits: discard } }
    : { deleteWorktree: { worktree, lineageID, branch, force, deleteBranchIfMerged: true, discardUnsavedEdits: discard } };
  const result = await sessionActionRequest(removal === "archive" ? "Archiving worktree…" : "Deleting worktree…", request, 600000);
  if (!result) return;
  const failure = worktreeRemovalFailure(result);
  if (!failure) return finishSessionActions(state.sessionId);
  if (failure.kind) {
    state.step = "overrule";
    state.overrule = { ...failure, removal, force, discard };
  } else {
    state.step = "menu";
    state.error = failure.message;
  }
  renderSessionActions();
}

// A removal's refusal, worded as the phone words it, and whether asking again with force or
// discarding unsaved edits overrules it.
function worktreeRemovalFailure(result) {
  const error = result && result.failure && result.failure.error;
  if (!error) return null;
  const refusal = ((error.worktreeDeletion || error.worktreeArchive) || {}).refusal;
  if (!refusal) return { message: hostFailure(result), kind: null };
  // A refusal with a reason (changed, needsForce, failed, ownedByWorkspaceCheckout) carries its words.
  const worded = Object.values(refusal).map(v => v && typeof v === "object" ? Object.values(v)[0] : null).find(t => typeof t === "string" && t);
  const fixed = {
    mainWorktree: "The main checkout can't be archived or deleted.",
    unsavedEdits: "An editor on the machine has unsaved changes in this worktree.",
    remoteUnsupported: "Worktrees of remote projects can only be archived or deleted on the Mac.",
    operationInProgress: "Wait for the current worktree operation to finish.",
    checkpointRecoveryPending: "Recover the interrupted checkpoint restore in Changes first.",
  };
  return {
    message: worded || fixed[Object.keys(refusal)[0]] || "The host refused it.",
    kind: refusal.needsForce ? "force" : refusal.unsavedEdits ? "discard" : null,
  };
}

function applySessionRenamed(sessionId, title) {
  sessionTitles.set(sessionId, title);
  // listedSessions is renderSessions()'s only source of truth — without this,
  // the next full rerender (a search keystroke, a filter tap) rebuilds rows
  // from the pre-rename snapshot and visibly reverts the acknowledged rename
  // until the gateway's own sessionList refresh eventually lands.
  const cached = listedSessions.get(sessionId);
  if (cached) cached.title = title;
  // A single-session worktree card shows its branch, not the session title;
  // expanded session cards and the "Other" group's title show it directly.
  document.querySelectorAll("[data-session-id]").forEach(node => {
    if (node.dataset.sessionId !== sessionId) return;
    const label = node.querySelector(".session-title, .wt-title");
    if (label) label.textContent = title;
  });
  if (currentSession === sessionId) setDetailTitle(sessionId);
  if (renameTarget === sessionId) $("rename-input").value = title;
}

function showCreateSheet() {
  const preserveRecovery = worktreeCreation.snapshot().outcomeUnknown && !worktreeCreation.canRetry();
  if (!preserveRecovery) worktreeCreation.reset();
  createState = {
    ...createState,
    open: true,
    step: "worktree",
    worktrees: [],
    agents: [],
    selectedWorktreeId: null,
    selectedAgentId: null,
    filter: "",
    busy: false,
    error: ""
  };
  $("worktree-search").value = "";
  $("new-session-sheet").classList.remove("hidden");
  renderCreateSheet();
  requestCreateLists();
  requestAnimationFrame(() => $("worktree-search").focus());
}

function requestCreateLists() {
  send({ type: "listWorktrees" });
  send({ type: "listAgents" });
}

function reloadNewWorktreeCatalog() {
  if (worktreeCreation.snapshot().mode !== "new") return;
  worktreeCreation.reloadCatalog();
}

function startNewWorktree() {
  if (!worktreeCreation.startNewWorktree()) return;
  worktreeCreation.loadProjects();
  requestAnimationFrame(() => $("project-select").focus());
}

function hideCreateSheet(force) {
  const forced = force === true;
  const creationState = worktreeCreation.snapshot();
  const recoveryPending = creationState.outcomeUnknown && !worktreeCreation.canRetry();
  if (recoveryPending || ((createState.busy || creationState.submitting) && !forced)) return;
  createState.open = false;
  createState.busy = false;
  createState.error = "";
  $("new-session-sheet").classList.add("hidden");
  worktreeCreation.reset();
  if (forced) {
    deferredCreatePrompt = null;
  } else {
    replayDeferredCreatePrompt();
  }
}

function failCreateOnDisconnect() {
  const disconnectedWorktreeCreation = worktreeCreation.disconnect();
  if (!createState.open) return;
  if (disconnectedWorktreeCreation) return;
  const wasBusy = createState.busy;
  createState.busy = false;
  createState.error = wasBusy ? "Connection lost. Reconnect and try again." : "Connection lost. Reconnecting...";
  renderCreateSheet();
}

function visibleCreateWorktrees() {
  const query = createState.filter.trim().toLowerCase();
  if (!query) return createState.worktrees;
  return createState.worktrees.filter(w => [
    w.projectName,
    w.worktreeName,
    w.branch,
    w.path,
    w.comparisonRef
  ].some(value => String(value || "").toLowerCase().includes(query)));
}

function renderCreateSheet() {
  if (!createState.open) return;

  const creationState = worktreeCreation.snapshot();
  const isNewWorktree = creationState.mode === "new";
  const busy = createState.busy || creationState.submitting;
  const recoveryPending = creationState.outcomeUnknown && !worktreeCreation.canRetry();
  const inWorktreeStep = isNewWorktree ? creationState.step === "worktree" : createState.step === "worktree";
  $("worktree-step").classList.toggle("hidden", !inWorktreeStep);
  $("agent-step").classList.toggle("hidden", inWorktreeStep);
  $("existing-worktree-picker").classList.toggle("hidden", isNewWorktree);
  $("new-worktree-form").classList.toggle("hidden", !isNewWorktree);
  $("create-back").classList.toggle("hidden", inWorktreeStep && !isNewWorktree);
  $("create-back").disabled = busy || recoveryPending;
  $("create-cancel").disabled = busy || recoveryPending;
  $("worktree-search").disabled = busy;

  const error = $("create-error");
  const creationError = creationState.error && creationState.error.stage !== "branches"
    ? creationState.error
    : null;
  const errorMessage = creationError
    ? creationError.message
    : createState.error;
  error.textContent = errorMessage;
  error.classList.toggle("hidden", !errorMessage);

  renderCreateWorktrees(busy);
  renderNewWorktreeForm(creationState, busy);
  renderCreateAgents(creationState, isNewWorktree, busy);
  renderNewWorktreeReview(creationState, isNewWorktree && !inWorktreeStep);

  const next = $("create-next");
  const canProceed = isNewWorktree
    ? (inWorktreeStep ? worktreeCreation.canAdvance() : worktreeCreation.canSubmit())
    : (inWorktreeStep ? !!createState.selectedWorktreeId : !!createState.selectedWorktreeId && !!createState.selectedAgentId);
  next.disabled = busy || !canProceed;
  next.classList.toggle("hidden", isNewWorktree && !!creationState.repoHook);   // the hook's own buttons answer
  next.textContent = inWorktreeStep
    ? "Next"
    : (busy ? "Creating..." : (isNewWorktree ? "Create worktree and session" : "Create"));
}

function renderNewWorktreeForm(state, busy) {
  const projectSelect = $("project-select");
  projectSelect.innerHTML = "";
  const placeholder = document.createElement("option");
  placeholder.value = "";
  placeholder.disabled = true;
  placeholder.textContent = state.projectsLoading ? "Loading repositories..." : "Choose a repository";
  projectSelect.append(placeholder);
  state.projects.forEach(project => {
    const option = document.createElement("option");
    option.value = project.id;
    option.textContent = project.name || project.id;
    projectSelect.append(option);
  });
  projectSelect.value = state.projectId || "";
  projectSelect.disabled = busy || state.projectsLoading || state.projects.length === 0;
  $("project-guidance").textContent = state.projectsLoading
    ? "Loading repositories..."
    : (state.projects.length === 0 ? "No repositories are available." : "Choose the repository for the new worktree.");

  const baseSelect = $("base-select");
  baseSelect.innerHTML = "";
  const basePlaceholder = document.createElement("option");
  basePlaceholder.value = "";
  basePlaceholder.disabled = true;
  basePlaceholder.textContent = state.branchStatus === "loading" ? "Loading branches..." : "Choose a base branch";
  baseSelect.append(basePlaceholder);
  state.branches.forEach(branch => {
    const option = document.createElement("option");
    option.value = branch;
    option.textContent = branch;
    baseSelect.append(option);
  });
  baseSelect.value = state.base || "";
  baseSelect.disabled = busy || state.branchStatus !== "loaded";
  const branchStatus = $("branch-status");
  branchStatus.textContent = state.branchStatus === "loading"
    ? "Loading branches..."
    : (state.branchStatus === "failed" ? state.branchError || "Could not load branches."
      : (state.branchStatus === "loaded" ? "Choose the branch to base this worktree on." : "Choose a repository to load branches."));
  $("retry-branches").classList.toggle("hidden", state.branchStatus !== "failed");
  $("retry-branches").disabled = busy;

  const branchInput = $("new-branch");
  if (branchInput.value !== state.branch) branchInput.value = state.branch;
  branchInput.disabled = busy;
}

function renderNewWorktreeReview(state, visible) {
  const review = $("new-worktree-review");
  review.classList.toggle("hidden", !visible);
  review.innerHTML = "";
  if (!visible) return;
  const project = state.projects.find(candidate => candidate.id === state.projectId);
  review.append(el("strong", "", "Review"));
  review.append(el("div", "", project ? project.name || project.id : "Repository not selected"));
  review.append(el("div", "", state.base || "Base branch not selected"));
  review.append(el("div", "", state.branch || "New branch not entered"));
  const hook = state.repoHook;
  if (!hook) return;
  // The repository runs this when it creates a worktree: approving runs this text, and only it.
  const card = el("div", "repo-hook-card");
  card.append(el("strong", "", "This repository runs a script when it creates a worktree"),
    el("div", "perm-meta", "From .alas/hooks/" + (hook.event || "worktree-create") + ".sh. Read it before you run it on the host."));
  const script = el("pre", "repo-hook-script", hook.text);
  const buttons = el("div", "git-operation-actions");
  const run = el("button", "review-btn is-primary", "Run it and create");
  run.type = "button";
  run.onclick = () => worktreeCreation.answerRepoHook(true);
  const skip = el("button", "review-btn", "Create without it");
  skip.type = "button";
  skip.onclick = () => worktreeCreation.answerRepoHook(false);
  buttons.append(run, skip);
  card.append(script, buttons);
  review.append(card);
}

function renderCreateWorktrees(busy) {
  const list = $("worktree-list");
  list.innerHTML = "";
  const worktrees = visibleCreateWorktrees();
  if (worktrees.length === 0) {
    list.append(el("div", "create-empty", "No worktrees found."));
    return;
  }

  worktrees.forEach(worktree => {
    const row = el("button", "create-row");
    row.type = "button";
    row.disabled = busy;
    row.classList.toggle("is-selected", worktree.id === createState.selectedWorktreeId);
    row.setAttribute("aria-pressed", String(worktree.id === createState.selectedWorktreeId));
    row.onclick = () => {
      if (busy) return;
      createState.selectedWorktreeId = worktree.id;
      createState.error = "";
      renderCreateSheet();
    };
    row.append(el("div", "create-row-title", `${worktree.projectName} / ${worktree.worktreeName}`));
    if (worktree.path) row.append(el("div", "create-row-detail", worktree.path));
    const meta = createWorktreeMeta(worktree);
    if (meta.length) {
      const box = el("div", "create-row-meta");
      meta.forEach(part => box.append(el("span", "", part)));
      row.append(box);
    }
    list.append(row);
  });
}

function createWorktreeMeta(worktree) {
  if (!worktree.metricsAvailable) return ["changes unavailable"];

  const parts = [];
  if (worktree.branch) parts.push(worktree.branch);
  if (worktree.commitCount > 0) parts.push(plural(worktree.commitCount, "commit"));
  if (worktree.conflictCount > 0) parts.push(plural(worktree.conflictCount, "conflict"));
  if (worktree.changedFileCount > 0) parts.push(plural(worktree.changedFileCount, "file"));

  const line = [];
  if (worktree.addedLines > 0) line.push("+" + worktree.addedLines);
  if (worktree.deletedLines > 0) line.push("-" + worktree.deletedLines);
  if (line.length) parts.push(line.join(" / "));

  return parts.length ? parts : ["clean"];
}

// Project of the worktree picked in the existing-worktree flow.
function selectedWorktreeProjectId() {
  const worktree = createState.worktrees.find(w => w.id === createState.selectedWorktreeId);
  return worktree ? worktree.projectId || null : null;
}

// Keeps the existing-worktree agent choice on one that can run in the
// selected worktree's project, falling back to the default agent.
function reconcileExistingWorktreeAgent() {
  const agents = RemoteWorktreeCreation.agentsForProject(createState.agents, selectedWorktreeProjectId());
  if (createState.selectedAgentId && agents.some(a => a.id === createState.selectedAgentId)) return;
  const preferred = agents.find(a => a.isDefault) || agents[0];
  createState.selectedAgentId = preferred ? preferred.id : null;
}

function renderCreateAgents(creationState, isNewWorktree, busy) {
  const list = $("agent-list");
  list.innerHTML = "";
  const projectId = isNewWorktree ? creationState.projectId : selectedWorktreeProjectId();
  const agents = RemoteWorktreeCreation.agentsForProject(createState.agents, projectId);
  if (agents.length === 0) {
    list.append(el("div", "create-empty", createState.agents.length === 0
      ? "No agents available."
      : "No agents can run in this repository."));
    return;
  }

  agents.forEach(agent => {
    const row = el("button", "create-row");
    row.type = "button";
    const selectedAgentId = isNewWorktree ? creationState.agentId : createState.selectedAgentId;
    row.disabled = busy;
    row.classList.toggle("is-selected", agent.id === selectedAgentId);
    row.setAttribute("aria-pressed", String(agent.id === selectedAgentId));
    row.onclick = () => {
      if (busy) return;
      if (isNewWorktree) {
        worktreeCreation.setAgent(agent.id);
      } else {
        createState.selectedAgentId = agent.id;
        createState.error = "";
        renderCreateSheet();
      }
    };
    row.append(el("div", "create-row-title", agent.name || agent.id));
    if (agent.isDefault) row.append(el("div", "create-row-detail", "Default agent"));
    list.append(row);
  });
}

function advanceCreateSheet() {
  const creationState = worktreeCreation.snapshot();
  if (createState.busy || creationState.submitting) return;
  if (creationState.mode === "new") {
    if (creationState.step === "worktree") worktreeCreation.next();
    // A host that asks sends the repository's worktree-create hook back to approve; others skip it unasked.
    else worktreeCreation.submit(activeCapabilities().includes("host.repoHooks.approval.v1") ? { ask: {} } : undefined);
    return;
  }
  createState.error = "";

  if (createState.step === "worktree") {
    if (!createState.selectedWorktreeId) return;
    createState.step = "agent";
    reconcileExistingWorktreeAgent();
    renderCreateSheet();
    return;
  }

  if (!createState.selectedWorktreeId || !createState.selectedAgentId) return;
  createState.busy = true;
  renderCreateSheet();
  send({ type: "createSession", worktreeId: createState.selectedWorktreeId, agentId: createState.selectedAgentId });
}

function backCreateSheet() {
  const creationState = worktreeCreation.snapshot();
  if (createState.busy || creationState.submitting) return;
  if (creationState.mode === "new") {
    if (worktreeCreation.back() && worktreeCreation.snapshot().mode === "existing") {
      requestAnimationFrame(() => $("worktree-search").focus());
    }
    return;
  }
  createState.step = "worktree";
  createState.error = "";
  renderCreateSheet();
  requestAnimationFrame(() => $("worktree-search").focus());
}

function applyCreatedSession(session) {
  if (!session || !session.id) {
    createState.busy = false;
    createState.error = "Could not create session.";
    renderCreateSheet();
    return;
  }

  hideCreateSheet(true);
  listedSessions.set(session.id, session);
  renderSessions([...listedSessions.values()]);
  openSession(session.id);
}

function applySnapshot(msg) {
  if (msg.sessionId !== currentSession) return;
  hasCancellableBackgroundWork = msg.hasCancellableBackgroundWork === true;
  canDrive = msg.canDrive; canDriveKnown = true;
  transcriptMeta = { epoch: msg.epoch, revision: msg.revision, firstIndex: msg.firstIndex, totalCount: msg.totalCount };
  olderFetchInFlight = false;
  const box = $("messages");
  const open = new Set();
  box.querySelectorAll(".m-collapsible.is-open").forEach(d => { if (d.dataset.sid) open.add(d.dataset.sid); });
  resetVisualCards(true);
  box.innerHTML = "";
  messages = new Map(); messageNodes = new Map();
  msg.messages.forEach(m => insertMessage(m, open));
  visualSubmitted.clear();   // every card the snapshot recreated consumed its entry; the rest left the transcript
  requestAnimationFrame(() => { box.scrollTop = box.scrollHeight; });
  syncStreamingState(msg.streamingState);
  refreshTurnChanges();
  settleSends(msg.messages);
}

function applyDelta(msg) {
  if (msg.sessionId !== currentSession || !transcriptMeta) return;
  // Epoch moved or a delta was missed → the server's view diverged; resync.
  if (msg.epoch !== transcriptMeta.epoch || msg.revision !== transcriptMeta.revision + 1) {
    resubscribe();
    return;
  }
  transcriptMeta.revision = msg.revision;
  hasCancellableBackgroundWork = msg.hasCancellableBackgroundWork === true;
  canDrive = msg.canDrive; canDriveKnown = true;
  const box = $("messages");
  const atBottom = box.scrollTop + box.clientHeight >= box.scrollHeight - 120;
  msg.upserts.forEach(m => upsertMessage(m));
  settleSends(msg.upserts);
  syncStreamingState(msg.streamingState);
  refreshTurnChanges();
  if (atBottom) requestAnimationFrame(() => { box.scrollTop = box.scrollHeight; });
}

// Every caption the host holds for the session, replacing those it sent before.
function applyTurnCaptions(msg) {
  if (msg.sessionId !== currentSession) return;
  turnCaptions = new Map((msg.captions || []).map((c) => [c.index, c.caption]));
  refreshTurnChanges();
}

function applyQueueState(msg) {
  if (msg.sessionId !== currentSession) return;
  queueItems = msg.items || [];
  settleSends([]);
  renderQueue();
  renderDriveBar(lastStreamingState);
}

// Append rather than replace, mirroring the native pane's
// composerDraft.appending(restored) — the user may have started typing
// something else before tapping Edit, and that must not be clobbered.
function applyQueueEditRestored(msg) {
  if (msg.sessionId !== currentSession || !msg.text) return;
  const ta = $("prompt");
  ta.value = ta.value ? ta.value + "\n" + msg.text : msg.text;
  autoGrowPrompt();
  renderDriveBar(lastStreamingState);
  ta.focus();
}

let openQueuedId = null;   // which bubble has its actions revealed (tap-to-reveal)

function setQueuedOpen(id) {
  openQueuedId = openQueuedId === id ? null : id;
  renderQueue();
}

function queueAction(type, itemId, extra) {
  if (!currentSession) return;
  ensureWriter();
  const msg = { type, sessionId: currentSession, ...extra };
  if (itemId) msg.itemId = itemId;
  send(msg);
  openQueuedId = null;
}

// The neighbour each queued row's Move up / Move down swaps with, keyed by
// item id, under the native row's rules (ACPTranscriptQueuePolicy): a move
// never passes the in-flight head, and scheduled items neither move nor get
// passed. The host re-checks against its full queue.
function queueMoveTargets(items) {
  const firstScheduled = items.findIndex(i => i.status === "pending" && i.scheduledAt);
  const canMove = (src, dst) => {
    if (src === dst || dst < 0 || dst > items.length) return false;
    if (items[src].status === "sending") return false;
    if (items.length > 0 && items[0].status === "sending" && dst === 0) return false;
    if (src === items.length - 1 && dst === items.length) return false;
    if (firstScheduled >= 0 && (items[src].scheduledAt || dst >= firstScheduled)) return false;
    return true;
  };
  const neighbour = (idx, step) => {
    for (let c = idx + step; c >= 0 && c < items.length; c += step) {
      if (items[c].status !== "sending") return c;
    }
    return -1;
  };
  const targets = {};
  items.forEach((item, idx) => {
    if (item.status === "sending") return;
    const up = neighbour(idx, -1);
    const down = neighbour(idx, 1);
    targets[item.id] = {
      up: up >= 0 && canMove(idx, up) ? items[up].id : null,
      down: down >= 0 && canMove(idx, down) ? items[down].id : null,
    };
  });
  return targets;
}

function renderQueue() {
  const box = $("queued");
  box.innerHTML = "";
  // A .sending item stays in session.queue for the whole RPC round-trip
  // (flushQueueIfIdle marks the head .sending before sendNow records the
  // prompt into the transcript), but never gets its own bubble here —
  // mirroring native's ACPMessageList.shouldRenderQueueBubble, which also
  // returns false for .sending. Rendering it would double-show the same
  // text: once as the transcript's user bubble, once as a ghosted queued
  // one, for the entire duration of the turn.
  const visible = queueItems.filter(i => i.status !== "sending");
  box.classList.toggle("hidden", visible.length === 0);
  if (visible.length === 0) return appendPendingQueueRows(box);

  const waiting = queueBadgeCount();
  if (waiting > 1) {
    const header = el("div", "queued-header");
    header.appendChild(el("span", null, waiting + " queued"));
    if (visible.some(item => item.canRemove !== false)) {
      const clear = el("button", "queued-clear", "Clear queue");
      clear.onclick = () => queueAction("queueClear", null);
      header.appendChild(clear);
    }
    box.appendChild(header);
  }

  visible.forEach(item => box.appendChild(queuedRow(item)));
  appendPendingQueueRows(box);
}

// Only ever called with a `.pending` item — renderQueue() filters `.sending`
// out before it reaches here — so every row always gets its actions and its
// "Queued" status.
function queuedRow(item) {
  const row = el("div", "queued-row");
  if (openQueuedId === item.id) row.classList.add("is-open");

  row.appendChild(queuedActions(item));

  const stack = el("div", "queued-stack");
  const status = el("div", "queued-status");
  status.appendChild(el("span", null, queuedStatus(item)));
  if (item.lastError) status.appendChild(el("span", "queued-error", " · " + item.lastError));
  stack.appendChild(status);

  const bubble = el("div", "queued-bubble");
  if (item.imageCount > 0) {
    bubble.appendChild(el("span", "queued-images", "🖼 ×" + item.imageCount));
  }
  if (item.resourceCount > 0) {
    bubble.appendChild(el("span", "queued-resources", "📎 ×" + item.resourceCount));
  }
  bubble.appendChild(document.createTextNode(item.text || ""));
  bubble.onclick = () => setQueuedOpen(item.id);
  stack.appendChild(bubble);

  row.appendChild(stack);
  return row;
}

function queuedStatus(item) {
  return item.scheduledAt ? "Scheduled for " + new Date(item.scheduledAt).toLocaleString() : "Queued";
}

function canEditQueuedPrompt(item) {
  return item.canRemove !== false && item.imageCount === 0 && item.resourceCount === 0;
}

function queuedActions(item) {
  const actions = el("div", "queued-actions");
  const button = (cls, glyph, label, onclick) => {
    const b = el("button", cls, glyph);
    b.setAttribute("aria-label", label);
    b.onclick = onclick;
    return b;
  };
  if (sessionConfig && sessionConfig.supportsQueueReorder) {
    const targets = queueMoveTargets(queueItems)[item.id] || {};
    actions.appendChild(button("qa-front", "⤒", "Move to front",
      () => queueAction("queuePromote", item.id)));
    const move = (cls, glyph, label, target) => {
      const b = button(cls, glyph, label, () => queueAction("queueMove", item.id, { targetItemId: target }));
      b.disabled = !target;
      actions.appendChild(b);
    };
    move("qa-up", "↑", "Move up", targets.up);
    move("qa-down", "↓", "Move down", targets.down);
  }
  actions.appendChild(button("qa-send", "▲", "Send now",
    () => queueAction("queueForceSend", item.id)));
  if (item.lastError) {
    actions.appendChild(button("qa-retry", "↻", "Retry",
      () => queueAction("queueRetry", item.id)));
  }
  // Editing an item whose images or file mentions the web client never
  // received would silently drop them, so the pencil is withheld rather
  // than made lossy.
  if (canEditQueuedPrompt(item)) {
    actions.appendChild(button("qa-edit", "✎", "Edit",
      () => queueAction("queueEdit", item.id)));
  }
  if (item.canRemove !== false) {
    actions.appendChild(button("qa-remove", "✕", "Remove from queue",
      () => queueAction("queueRemove", item.id)));
  }
  return actions;
}

function applyPage(msg) {
  // Check the session BEFORE touching shared in-flight state: these globals
  // track the CURRENT session only, so a stale page for a session the user
  // already left must not clear (or otherwise affect) whatever the current
  // session's own in-flight backfill is doing.
  if (msg.sessionId !== currentSession || !transcriptMeta) return;
  olderFetchInFlight = false;
  removeLoadingRow();
  if (msg.epoch !== transcriptMeta.epoch) return;   // stale page; a resync snapshot is coming
  const box = $("messages");
  const prevHeight = box.scrollHeight;
  // Pages arrive oldest-first; insert in reverse so each lands at the front.
  [...msg.messages].reverse().forEach(m => { if (!messages.has(m.stableId)) insertMessage(m, null); });
  transcriptMeta.firstIndex = Math.min(transcriptMeta.firstIndex, msg.firstIndex);
  refreshTurnChanges();
  box.scrollTop += box.scrollHeight - prevHeight;   // keep the viewport anchored
}

function resubscribe() {
  transcriptImageLoader.reset();
  if (currentSession) send({ type: "subscribe", sessionId: currentSession });
}

// Insert a message node at its index-ordered DOM position. Nodes carry
// dataset.index; the common case (append at the tail) is O(1).
function insertMessage(m, open) {
  if (m.isHidden === true) {
    const gone = messageNodes.get(m.stableId);
    if (gone?.dataset.visualId || gone?.querySelector?.("[data-visual-id]")) forgetVisualCardsIn(gone);
    gone?.remove();
    messageNodes.delete(m.stableId);
    messages.set(m.stableId, m);
    return;
  }
  const box = $("messages");
  const node = renderMessage(m, m.stableId, open);
  node.dataset.sid = m.stableId;
  node.dataset.index = m.index;
  messages.set(m.stableId, m);
  messageNodes.set(m.stableId, node);
  let anchor = box.lastElementChild;
  while (anchor && Number(anchor.dataset.index) > m.index) anchor = anchor.previousElementSibling;
  if (anchor) anchor.after(node); else box.prepend(node);
  markRepeatedNotice(node);
}

// A status line that repeats the one just above it ("Agent disconnected." after each reconnect)
// shows once.
function markRepeatedNotice(node) {
  for (const n of [node, node.nextElementSibling]) {
    if (!n || !n.classList.contains("m-systemNotice")) continue;
    const p = n.previousElementSibling;
    n.classList.toggle("is-repeat", !!p && p.classList.contains("m-systemNotice") && p.textContent === n.textContent);
  }
}

function upsertMessage(m) {
  if (m.isHidden === true) {
    const gone = messageNodes.get(m.stableId);
    if (gone?.dataset.visualId || gone?.querySelector?.("[data-visual-id]")) forgetVisualCardsIn(gone);
    gone?.remove();
    messageNodes.delete(m.stableId);
    messages.set(m.stableId, m);
    return;
  }
  const existing = messageNodes.get(m.stableId);
  if (existing) {
    if (existing.dataset.kind === "visualAid" && m.kind === "visualAid" && updateVisualAid(existing, m)) {
      existing.dataset.index = m.index;
      messages.set(m.stableId, m);
      return;
    }
    if (existing.dataset.segmented && m.kind === "agent" && patchAgentSegments(existing, m)) {
      existing.dataset.index = m.index;
      messages.set(m.stableId, m);
      return;
    }
    const wasOpen = existing.classList.contains("is-open") ? new Set([m.stableId]) : null;
    forgetVisualCardsIn(existing);   // before rendering, which may register a card under the same id
    const node = renderMessage(m, m.stableId, wasOpen);
    node.dataset.sid = m.stableId;
    node.dataset.index = m.index;
    existing.replaceWith(node);
    markRepeatedNotice(node);
    messages.set(m.stableId, m);
    messageNodes.set(m.stableId, node);
    return;
  }
  // A message older than the loaded window (rare late mutation): skip —
  // it will arrive if the user backfills that far.
  if (transcriptMeta && m.index < transcriptMeta.firstIndex) return;
  insertMessage(m, null);
}

// Each row's turn facts, kept per wire row object: a delta replaces the object, so a cached entry is never stale.
const turnChangeItems = new WeakMap();

// Puts a turn changes card under every finished turn's answer that made two or more edits, as on the
// Mac and the phone, and drops cards whose turn changed. Cards carry an index just past their answer's,
// so ordered inserts of later and older rows still land around them.
function refreshTurnChanges() {
  const box = $("messages");
  const worktreeRoot = listedSessions.get(currentSession)?.worktree?.path || null;
  const rows = [...messages.values()].filter((m) => m.isHidden !== true).sort((a, b) => a.index - b.index);
  const items = rows.map((m) => {
    let item = turnChangeItems.get(m);
    if (!item) { item = RemoteTurnChanges.itemOf(m, worktreeRoot); turnChangeItems.set(m, item); }
    return item;
  });
  const active = lastStreamingState !== "idle";
  const wanted = new Map();
  rows.forEach((m, index) => {
    if (m.kind !== "agent") return;
    const changes = RemoteTurnChanges.forAnswer(items, index, active);
    if (!changes) return;
    const caption = turnCaptions.get(m.index) || null;
    wanted.set(m.stableId, { changes, caption, signature: JSON.stringify([changes.files, caption]) });
  });
  box.querySelectorAll(":scope > .m-turn-changes").forEach((card) => {
    const entry = wanted.get(card.dataset.answer);
    const answer = messageNodes.get(card.dataset.answer);
    if (!entry || !answer || card.previousElementSibling !== answer || card.dataset.signature !== entry.signature) card.remove();
  });
  wanted.forEach((entry, sid) => {
    const answer = messageNodes.get(sid);
    if (!answer || answer.nextElementSibling?.dataset.answer === sid) return;
    answer.after(turnChangesCard(sid, Number(answer.dataset.index), entry));
  });
}

const TURN_CHANGES_COLLAPSED = 5;

function turnChangesCard(sid, answerIndex, { changes, caption, signature }) {
  const card = el("div", "msg m-turn-changes");
  card.dataset.answer = sid;
  card.dataset.index = String(answerIndex + 0.5);
  card.dataset.signature = signature;
  const counts = (added, removed) => {
    const node = el("span", "turn-changes-counts");
    node.append(el("span", "turn-changes-added", "+" + added), el("span", "turn-changes-removed", "\u2212" + removed));
    return node;
  };
  const header = el("div", "turn-changes-header");
  header.append(el("span", "turn-changes-title", changes.files.length === 1 ? "1 file changed" : changes.files.length + " files changed"),
                counts(changes.added, changes.removed));
  const list = el("div", "turn-changes-files");
  const row = (file) => {
    const button = el("button", "turn-changes-file");
    button.type = "button";
    button.title = "Open diff";
    button.append(el("span", "turn-changes-path", file.path), counts(file.added, file.removed));
    button.onclick = () => { showTab("changes"); openDiff(file.path); };
    return button;
  };
  changes.files.slice(0, TURN_CHANGES_COLLAPSED).forEach((file) => list.append(row(file)));
  if (caption) card.append(el("div", "turn-changes-caption", caption));
  card.append(header, list);
  const hidden = changes.files.length - TURN_CHANGES_COLLAPSED;
  if (hidden > 0) {
    const more = el("button", "turn-changes-more", "Show " + hidden + " more");
    more.type = "button";
    more.onclick = () => { changes.files.slice(TURN_CHANGES_COLLAPSED).forEach((file) => list.append(row(file))); more.remove(); };
    card.append(more);
  }
  return card;
}

function el(tag, cls, text) { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; }
function jparse(s) { try { return JSON.parse(s); } catch { return null; } }
function legacyFileEditPath(json) {
  const encoded = json?.match(/(?:^|[{,])\s*"path"\s*:\s*("(?:\\.|[^"\\])*")/)?.[1];
  return encoded ? jparse(encoded) : null;
}

// Small inline glyph set for the repo list and transcript cards — kept as
// literal, trusted SVG strings (never interpolated with server/user data) so
// icon() can set them via innerHTML without any injection risk.
const ICON_SVG = {
  chevD: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 6l4 4.5L12 6"/></svg>',
  chevR: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M6 4l4.5 4-4.5 4"/></svg>',
  home: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M2.5 7.2 8 2.8l5.5 4.4V12.5a1 1 0 0 1-1 1h-9a1 1 0 0 1-1-1z"/></svg>',
  branch: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="4" cy="3.5" r="1.5"/><circle cx="4" cy="12.5" r="1.5"/><circle cx="12" cy="6" r="1.5"/><path d="M4 5v6"/><path d="M12 7.5c0 2.5-2 3-4 3"/></svg>',
  sparkle: '<svg viewBox="0 0 16 16" fill="currentColor" aria-hidden="true"><path d="M7.8 1.5c.35 2.9 1.3 3.85 4.2 4.2-2.9.35-3.85 1.3-4.2 4.2-.35-2.9-1.3-3.85-4.2-4.2 2.9-.35 3.85-1.3 4.2-4.2Z"/><path d="M12.5 9.5c.18 1.5.67 2 2.17 2.17-1.5.18-2 .67-2.17 2.17-.18-1.5-.67-2-2.17-2.17 1.5-.18 2-.67 2.17-2.17Z"/></svg>',
  check: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3.5 8.5l3 3 6-7"/></svg>',
  cross: '<svg viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 4l8 8M12 4l-8 8"/></svg>',
  stop: '<svg viewBox="0 0 16 16" aria-hidden="true"><rect x="4" y="4" width="8" height="8" rx="1.5" fill="currentColor"/></svg>',
};

// Three-dot "thinking"/"running" indicator — a live element (built from DOM
// nodes, not an ICON_SVG string) so its dots can be targeted and animated by
// CSS independently of any static glyph.
function pipsEl() {
  const span = el("span", "pips");
  span.append(el("i"), el("i"), el("i"));
  return span;
}

function icon(name, cls) {
  const span = document.createElement("span");
  if (cls) span.className = cls;
  if (name === "pips") { span.append(pipsEl()); return span; }
  span.innerHTML = ICON_SVG[name] || "";
  return span;
}

// A Mac's chosen icon (RemotePeerIcons ids); unknown or missing draws the laptop.
// peerIconSVG returns trusted literal markup, never server text.
function peerIcon(id, cls) {
  const span = el("span", "peer-icon" + (cls ? " " + cls : ""));
  span.innerHTML = RemotePeerIcons.peerIconSVG(id);
  return span;
}

function agentLogo(agentId) {
  const logo = el("span", "agent-logo");
  const path = AGENT_LOGO_PATHS[agentId];
  if (!path) {
    logo.append(icon("sparkle"));
    return logo;
  }

  const image = document.createElement("img");
  image.src = path;
  image.alt = "";
  image.setAttribute("aria-hidden", "true");
  image.decoding = "async";
  image.draggable = false;
  image.onerror = () => {
    logo.replaceChildren(icon("sparkle"));
  };
  logo.append(image);
  return logo;
}

function linkifyBareUrls(text) {
  if (!text || (!text.includes("http://") && !text.includes("https://"))) return text || "";
  return rewriteMarkdownBareUrls(text, true);
}

function rewriteMarkdownBareUrls(text, preserveFencedCodeBlocks) {
  if (!preserveFencedCodeBlocks) return rewriteInlineBareUrls(text);

  let out = "";
  let lineStart = 0;
  let openingFence = null;
  let openingHtmlBlockTag = null;
  let allowsIndentedCodeBlock = true;
  let referenceDefinitionContinuation = null;
  const inlineState = {
    codeSpanDelimiterLength: null,
    referenceLabels: markdownReferenceLabels(text),
  };

  while (lineStart < text.length) {
    const newline = text.indexOf("\n", lineStart);
    const lineEnd = newline === -1 ? text.length : newline + 1;
    const line = text.slice(lineStart, lineEnd);

    if (openingFence) {
      out += line;
      const closingFence = closingCodeFenceDelimiter(line);
      const closedFence = closingFence && closesCodeFence(closingFence, openingFence);
      if (closedFence) openingFence = null;
      allowsIndentedCodeBlock = !!closedFence;
    } else if (openingHtmlBlockTag) {
      out += line;
      const closedHtmlBlock = closingRawHtmlBlockTag(line, openingHtmlBlockTag) ||
        rawHtmlBlockEndsAtBlankLine(line, openingHtmlBlockTag);
      if (closedHtmlBlock) openingHtmlBlockTag = null;
      allowsIndentedCodeBlock = closedHtmlBlock;
    } else if (inlineState.codeSpanDelimiterLength == null &&
               referenceDefinitionContinuation === "destination" &&
               markdownReferenceDefinitionDestinationContinuationLine(line)) {
      out += line;
      referenceDefinitionContinuation = "title";
      allowsIndentedCodeBlock = false;
    } else if (inlineState.codeSpanDelimiterLength == null &&
               referenceDefinitionContinuation === "title" &&
               markdownReferenceDefinitionTitleContinuationLine(line)) {
      out += line;
      referenceDefinitionContinuation = null;
      allowsIndentedCodeBlock = false;
    } else if (inlineState.codeSpanDelimiterLength == null) {
      const referenceDefinition = markdownReferenceDefinition(line);
      if (referenceDefinition) {
        out += line;
        referenceDefinitionContinuation = referenceDefinition.hasDestination ? "title" : "destination";
        allowsIndentedCodeBlock = false;
      } else {
        referenceDefinitionContinuation = null;
        const lineFence = openingCodeFenceDelimiter(line);
        if (lineFence) {
          out += line;
          openingFence = lineFence;
          allowsIndentedCodeBlock = false;
        } else {
          const htmlBlockTag = openingRawHtmlBlockTag(line);
          if (htmlBlockTag) {
            out += line;
            if (!closingRawHtmlBlockTag(line, htmlBlockTag)) openingHtmlBlockTag = htmlBlockTag;
            allowsIndentedCodeBlock = !openingHtmlBlockTag;
          } else if (allowsIndentedCodeBlock && markdownIndentedCodeBlockLine(line)) {
            out += line;
            allowsIndentedCodeBlock = true;
          } else {
            out += rewriteInlineBareUrls(line, inlineState, text, lineEnd);
            allowsIndentedCodeBlock = markdownAllowsIndentedCodeBlockAfterLine(line);
          }
        }
      }
    } else {
      out += rewriteInlineBareUrls(line, inlineState, text, lineEnd);
      allowsIndentedCodeBlock = markdownAllowsIndentedCodeBlockAfterLine(line);
    }

    lineStart = lineEnd;
  }

  return out;
}

function rewriteInlineBareUrls(text, state, remainingTextSource, remainingTextStart) {
  const inlineState = state || { codeSpanDelimiterLength: null };
  let out = "";
  let i = 0;

  while (i < text.length) {
    if (inlineState.codeSpanDelimiterLength != null) {
      if (text[i] === "`") {
        const closingLength = repeatedCharacterRunLength(text, i, "`");
        if (closingLength === inlineState.codeSpanDelimiterLength) {
          out += text.slice(i, i + closingLength);
          i += closingLength;
          inlineState.codeSpanDelimiterLength = null;
          continue;
        }
      }

      out += text[i];
      i += 1;
      continue;
    }

    if (text[i] === "`") {
      const delimiterLength = repeatedCharacterRunLength(text, i, "`");
      if (isFenceLikeBacktickDelimiterLine(text, i, delimiterLength)) {
        out += text.slice(i, i + delimiterLength);
        i += delimiterLength;
        continue;
      }

      const end = codeSpanEnd(text, i);
      if (end !== -1) {
        out += text.slice(i, end + 1);
        i = end + 1;
        continue;
      }

      out += text.slice(i, i + delimiterLength);
      i += delimiterLength;
      const remainingTextAfterSegment = remainingTextSource == null ? text.slice(i) : remainingTextSource.slice(remainingTextStart);
      if (hasCodeSpanEnd(remainingTextAfterSegment, delimiterLength)) {
        inlineState.codeSpanDelimiterLength = delimiterLength;
      }
      continue;
    }

    if (text[i] === "<" && startsWithWebScheme(text, i + 1)) {
      const end = text.indexOf(">", i + 1);
      if (end !== -1) {
        out += text.slice(i, end + 1);
        i = end + 1;
        continue;
      }
    }

    if (text[i] === "<") {
      const end = rawHtmlTagEnd(text, i);
      if (end !== -1) {
        out += text.slice(i, end + 1);
        i = end + 1;
        continue;
      }
    }

    if (text[i] === "[") {
      const end = markdownBracketedLinkEnd(text, i, inlineState.referenceLabels);
      if (end !== -1) {
        out += text.slice(i, end + 1);
        i = end + 1;
        continue;
      }
    }

    if (startsWithWebScheme(text, i) && hasValidBoundaryBefore(text, i)) {
      const rawEnd = rawUrlEnd(text, i);
      const trimmedEnd = trimmedUrlEnd(text, i, rawEnd);
      if (trimmedEnd > i) {
        const urlText = text.slice(i, trimmedEnd);
        if (isValidBareWebURL(urlText)) {
          out += "<" + urlText + ">";
          out += text.slice(trimmedEnd, rawEnd);
          i = rawEnd;
          continue;
        }
      }
    }

    out += text[i];
    i += 1;
  }

  return out;
}

function openingCodeFenceDelimiter(line) {
  return codeFenceDelimiter(line, true);
}

function closingCodeFenceDelimiter(line) {
  return codeFenceDelimiter(line, false);
}

function codeFenceDelimiter(line, allowsTrailingText) {
  let contentEnd = line.length;
  while (contentEnd > 0 && /\s/.test(line[contentEnd - 1])) contentEnd -= 1;

  let i = 0;
  let leadingSpaces = 0;
  while (i < contentEnd && line[i] === " ") {
    leadingSpaces += 1;
    i += 1;
  }
  if (leadingSpaces > 3 || i >= contentEnd) return null;

  const marker = line[i];
  if (marker !== "`" && marker !== "~") return null;

  const length = repeatedCharacterRunLength(line, i, marker);
  i += length;

  if (!allowsTrailingText && i !== contentEnd) return null;
  if (marker === "`" && line.slice(i, contentEnd).includes("`")) return null;
  return length >= 3 ? { marker, length } : null;
}

function closesCodeFence(candidate, openingFence) {
  return candidate.marker === openingFence.marker && candidate.length >= openingFence.length;
}

function markdownBlankLine(line) {
  return /^[\s]*$/.test(line);
}

function markdownAllowsIndentedCodeBlockAfterLine(line) {
  return markdownBlankLine(line) || markdownAtxHeadingLine(line) || markdownThematicBreakLine(line);
}

function markdownAtxHeadingLine(line) {
  let i = 0;
  let leadingSpaces = 0;
  while (i < line.length && line[i] === " ") {
    leadingSpaces += 1;
    if (leadingSpaces > 3) return false;
    i += 1;
  }

  let markerCount = 0;
  while (i < line.length && line[i] === "#" && markerCount < 6) {
    markerCount += 1;
    i += 1;
  }
  if (markerCount === 0) return false;
  if (i >= line.length) return true;
  return /\s/.test(line[i]);
}

function markdownThematicBreakLine(line) {
  let i = 0;
  let leadingSpaces = 0;
  while (i < line.length && line[i] === " ") {
    leadingSpaces += 1;
    if (leadingSpaces > 3) return false;
    i += 1;
  }

  let marker = null;
  let markerCount = 0;
  while (i < line.length) {
    const ch = line[i];
    if (ch === "\n" || ch === "\r") break;
    if (ch === " " || ch === "\t") {
      i += 1;
      continue;
    }
    if (marker === null) {
      if (ch !== "-" && ch !== "_" && ch !== "*") return false;
      marker = ch;
    }
    if (ch !== marker) return false;
    markerCount += 1;
    i += 1;
  }

  return markerCount >= 3;
}

function markdownIndentedCodeBlockLine(line) {
  let leadingSpaces = 0;
  for (let i = 0; i < line.length; i += 1) {
    if (line[i] === "\t") return true;
    if (line[i] !== " ") return false;
    leadingSpaces += 1;
    if (leadingSpaces >= 4) return true;
  }
  return false;
}

const rawHtmlBlockTags = new Set([
  "address", "article", "aside", "base", "basefont", "blockquote", "body",
  "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir",
  "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
  "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header",
  "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem",
  "nav", "noframes", "ol", "optgroup", "option", "p", "param", "section",
  "summary", "table", "tbody", "td", "tfoot", "th", "thead", "title", "tr",
  "track", "ul", "pre", "script", "style",
]);

const rawHtmlVoidBlockTags = new Set([
  "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta",
  "param", "source", "track", "wbr",
]);

const rawHtmlExplicitCloseBlockTags = new Set(["pre", "script", "style"]);

function openingRawHtmlBlockTag(line) {
  let i = 0;
  let leadingSpaces = 0;
  while (i < line.length && line[i] === " ") {
    leadingSpaces += 1;
    i += 1;
  }
  if (leadingSpaces > 3 || line[i] !== "<") return null;

  const rest = line.slice(i);
  if (rest.startsWith("<!--")) return "#comment";
  if (rest.startsWith("<?")) return "#processing-instruction";
  if (rest.startsWith("<![CDATA[")) return "#cdata";
  if (/^<![A-Z]/.test(rest)) return "#declaration";

  const match = rest.match(/^<([A-Za-z][A-Za-z0-9-]*)(?:\s|>|\/>)/);
  if (!match) return null;

  const tag = match[1].toLowerCase();
  if (!rawHtmlBlockTags.has(tag) || rawHtmlVoidBlockTags.has(tag)) return null;
  return tag;
}

function rawHtmlBlockEndsAtBlankLine(line, tag) {
  return !tag.startsWith("#") && !rawHtmlExplicitCloseBlockTags.has(tag) && markdownBlankLine(line);
}

function closingRawHtmlBlockTag(line, tag) {
  if (tag === "#comment") return line.includes("-->");
  if (tag === "#processing-instruction") return line.includes("?>");
  if (tag === "#cdata") return line.includes("]]>");
  if (tag === "#declaration") return line.includes(">");
  return new RegExp("</\\s*" + escapeRegExp(tag) + "\\s*>", "i").test(line);
}

function escapeRegExp(text) {
  return text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function repeatedCharacterRunLength(text, start, character) {
  let count = 0;
  let i = start;
  while (i < text.length && text[i] === character) {
    count += 1;
    i += 1;
  }
  return count;
}

function isFenceLikeBacktickDelimiterLine(text, start, delimiterLength) {
  if (delimiterLength < 3) return false;

  let lineStart = start;
  while (lineStart > 0 && text[lineStart - 1] !== "\n") lineStart -= 1;
  for (let i = lineStart; i < start; i += 1) {
    if (text[i] !== " ") return false;
  }

  let lineEnd = start;
  while (lineEnd < text.length && text[lineEnd] !== "\n") lineEnd += 1;
  return !text.slice(start + delimiterLength, lineEnd).includes("`");
}

function codeSpanEnd(text, start) {
  const delimiterLength = repeatedCharacterRunLength(text, start, "`");
  let i = start + delimiterLength;
  let currentLineIsBlank = false;

  while (i < text.length) {
    const ch = text[i];
    if (ch === "\n") {
      if (currentLineIsBlank) return -1;
      currentLineIsBlank = true;
      i += 1;
    } else if (/\s/.test(ch)) {
      i += 1;
    } else if (ch === "`") {
      currentLineIsBlank = false;
      const closingLength = repeatedCharacterRunLength(text, i, "`");
      if (closingLength === delimiterLength) return i + closingLength - 1;
      i += closingLength;
    } else {
      currentLineIsBlank = false;
      i += 1;
    }
  }

  return -1;
}

function hasCodeSpanEnd(text, delimiterLength) {
  let i = 0;
  let currentLineIsBlank = true;

  while (i < text.length) {
    const ch = text[i];
    if (ch === "\n") {
      if (currentLineIsBlank) return false;
      currentLineIsBlank = true;
      i += 1;
    } else if (/\s/.test(ch)) {
      i += 1;
    } else if (ch === "`") {
      currentLineIsBlank = false;
      const closingLength = repeatedCharacterRunLength(text, i, "`");
      if (closingLength === delimiterLength) return true;
      i += closingLength;
    } else {
      currentLineIsBlank = false;
      i += 1;
    }
  }

  return false;
}

function rawHtmlTagEnd(text, start) {
  if (!isRawHtmlTagStart(text, start)) return -1;

  let quote = null;
  for (let i = start + 1; i < text.length; i += 1) {
    const ch = text[i];
    if (quote) {
      if (ch === quote) quote = null;
    } else if (ch === "\"" || ch === "'") {
      quote = ch;
    } else if (ch === ">") {
      return i;
    }
  }

  return -1;
}

function isRawHtmlTagStart(text, start) {
  if (start >= text.length || text[start] !== "<" || start + 1 >= text.length) return false;
  const next = text[start + 1];
  return /[A-Za-z!/]/.test(next) || next === "?";
}

function startsWithWebScheme(text, i) {
  return text.startsWith("https://", i) || text.startsWith("http://", i);
}

function hasValidBoundaryBefore(text, i) {
  if (i === 0) return true;
  const previous = text[i - 1];
  if (/[*_~]/.test(previous)) {
    let delimiterRunStart = i - 1;
    while (delimiterRunStart > 0 && text[delimiterRunStart - 1] === previous) delimiterRunStart -= 1;
    if (delimiterRunStart === 0) return true;
    return /\s|[\(\[\{"']/.test(text[delimiterRunStart - 1]);
  }
  return /\s|[\(\[\{"']/.test(previous);
}

function rawUrlEnd(text, start) {
  let i = start;
  while (i < text.length && !/[\s<>\x00-\x1F\x7F]/.test(text[i])) {
    if (text[i] === "]" && text[i + 1] === "[") break;
    i += 1;
  }
  return i;
}

function trimmedUrlEnd(text, start, rawEnd) {
  let end = rawEnd;
  const surplusClosings = unbalancedClosingSurplus(text, start, rawEnd);
  const emphasisDelimiterRun = markdownEmphasisDelimiterRunBeforeUrlStart(text, start);
  let remainingEmphasisDelimitersToTrim = emphasisDelimiterRun ? emphasisDelimiterRun.length : 0;
  while (end > start) {
    const ch = text[end - 1];
    if (emphasisDelimiterRun &&
        remainingEmphasisDelimitersToTrim > 0 &&
        ch === emphasisDelimiterRun.delimiter) {
      remainingEmphasisDelimitersToTrim -= 1;
      end -= 1;
      continue;
    }
    if (".,;:!?\"'".includes(ch)) {
      end -= 1;
      continue;
    }
    if (surplusClosings[ch] > 0) {
      surplusClosings[ch] -= 1;
      end -= 1;
      continue;
    }
    break;
  }
  return end;
}

function markdownEmphasisDelimiterRunBeforeUrlStart(text, start) {
  if (start === 0) return null;
  const delimiter = text[start - 1];
  if (!/[*_~]/.test(delimiter)) return null;
  let length = 1;
  for (let i = start - 2; i >= 0 && text[i] === delimiter; i -= 1) length += 1;
  return { delimiter, length };
}

function unbalancedClosingSurplus(text, start, end) {
  const counts = {
    "(": 0, ")": 0,
    "[": 0, "]": 0,
    "{": 0, "}": 0,
    "<": 0, ">": 0,
  };
  for (let i = start; i < end; i += 1) {
    if (counts[text[i]] != null) counts[text[i]] += 1;
  }
  return {
    ")": Math.max(0, counts[")"] - counts["("]),
    "]": Math.max(0, counts["]"] - counts["["]),
    "}": Math.max(0, counts["}"] - counts["{"]),
    ">": Math.max(0, counts[">"] - counts["<"]),
  };
}

function isValidBareWebURL(text) {
  let hostStart;
  if (text.startsWith("https://")) {
    hostStart = "https://".length;
  } else if (text.startsWith("http://")) {
    hostStart = "http://".length;
  } else {
    return false;
  }

  if (hostStart >= text.length) return false;
  let hostEnd = text.length;
  for (const marker of ["/", "?", "#"]) {
    const markerIndex = text.indexOf(marker, hostStart);
    if (markerIndex !== -1) hostEnd = Math.min(hostEnd, markerIndex);
  }
  return /[A-Za-z0-9]/.test(text.slice(hostStart, hostEnd));
}

function markdownBracketedLinkEnd(text, start, referenceLabels) {
  const labelEnd = markdownLabelEnd(text, start);
  if (labelEnd === -1) return -1;

  const label = normalizeMarkdownReferenceLabel(text.slice(start + 1, labelEnd));
  if (referenceLabels && referenceLabels.has(label)) return labelEnd;

  const next = labelEnd + 1;
  if (next >= text.length || text.slice(next).trim() === "") {
    return referenceLabels && referenceLabels.has(label) ? labelEnd : -1;
  }

  if (text[next] === "(") {
    const destinationEnd = markdownDestinationEnd(text, next);
    if (destinationEnd !== -1) return destinationEnd;
  }

  if (text[next] === "[") {
    const referenceEnd = markdownLabelEnd(text, next);
    if (referenceEnd !== -1) {
      const referenceLabel = text.slice(next + 1, referenceEnd);
      const normalizedReference = normalizeMarkdownReferenceLabel(referenceLabel) || label;
      return referenceLabels && referenceLabels.has(normalizedReference) ? referenceEnd : -1;
    }
  }

  return -1;
}

function markdownReferenceLabels(text) {
  const labels = new Set();
  let lineStart = 0;
  let openingFence = null;
  let openingHtmlBlockTag = null;
  let pendingDefinitionLabel = null;

  while (lineStart < text.length) {
    const newline = text.indexOf("\n", lineStart);
    const lineEnd = newline === -1 ? text.length : newline + 1;
    const line = text.slice(lineStart, lineEnd);

    if (openingFence) {
      const closingFence = closingCodeFenceDelimiter(line);
      if (closingFence && closesCodeFence(closingFence, openingFence)) openingFence = null;
    } else if (openingHtmlBlockTag) {
      if (closingRawHtmlBlockTag(line, openingHtmlBlockTag) ||
          rawHtmlBlockEndsAtBlankLine(line, openingHtmlBlockTag)) {
        openingHtmlBlockTag = null;
      }
    } else if (pendingDefinitionLabel !== null) {
      if (markdownReferenceDefinitionDestinationContinuationLine(line)) {
        labels.add(normalizeMarkdownReferenceLabel(pendingDefinitionLabel));
      }
      pendingDefinitionLabel = null;
    } else {
      const lineFence = openingCodeFenceDelimiter(line);
      if (lineFence) {
        openingFence = lineFence;
      } else {
        const htmlBlockTag = openingRawHtmlBlockTag(line);
        if (htmlBlockTag) {
          if (!closingRawHtmlBlockTag(line, htmlBlockTag)) openingHtmlBlockTag = htmlBlockTag;
          lineStart = lineEnd;
          continue;
        }

        const definition = markdownReferenceDefinition(line);
        if (definition) {
          if (definition.hasDestination) {
            labels.add(normalizeMarkdownReferenceLabel(definition.label));
          } else {
            pendingDefinitionLabel = definition.label;
          }
        }
      }
    }

    lineStart = lineEnd;
  }

  return labels;
}

function markdownReferenceDefinitionLabel(line) {
  const definition = markdownReferenceDefinition(line);
  return definition ? definition.label : null;
}

function markdownReferenceDefinition(line) {
  let i = 0;
  let leadingSpaces = 0;
  while (i < line.length && line[i] === " ") {
    leadingSpaces += 1;
    i += 1;
  }
  if (leadingSpaces > 3 || line[i] !== "[") return null;

  const labelEnd = markdownLabelEnd(line, i);
  if (labelEnd === -1 || line[labelEnd + 1] !== ":") return null;

  const label = line.slice(i + 1, labelEnd);
  if (!normalizeMarkdownReferenceLabel(label)) return null;

  const afterColon = line.slice(labelEnd + 2).trim();
  if (afterColon.length === 0) return { label, hasDestination: false };
  if (!markdownReferenceDefinitionDestinationContent(afterColon)) return null;
  return { label, hasDestination: true };
}

function markdownReferenceDefinitionDestinationContinuationLine(line) {
  return markdownReferenceDefinitionDestinationContent(line.trim());
}

function markdownReferenceDefinitionTitleContinuationLine(line) {
  const content = indentedReferenceDefinitionContinuationContent(line);
  if (content === null) return false;

  return markdownReferenceDefinitionTitleContent(content.trim());
}

function markdownReferenceDefinitionDestinationContent(content) {
  if (!content) return false;

  let i = 0;
  if (content[i] === "<") {
    i += 1;
    let isEscaped = false;
    while (i < content.length) {
      const ch = content[i];
      if (isEscaped) {
        isEscaped = false;
      } else if (ch === "\\") {
        isEscaped = true;
      } else if (ch === ">") {
        const rest = content.slice(i + 1).trim();
        return rest.length === 0 || markdownReferenceDefinitionTitleContent(rest);
      } else if (ch === "\n" || ch === "\r") {
        return false;
      }
      i += 1;
    }
    return false;
  }

  while (i < content.length && !/\s/.test(content[i])) i += 1;
  if (i === 0) return false;

  const rest = content.slice(i).trim();
  return rest.length === 0 || markdownReferenceDefinitionTitleContent(rest);
}

function markdownReferenceDefinitionTitleContent(content) {
  if (!content) return false;

  const opener = content[0];
  const closer = opener === "(" ? ")" : opener;
  if (opener !== "\"" && opener !== "'" && opener !== "(") return false;

  let isEscaped = false;
  for (let j = 1; j < content.length; j += 1) {
    const ch = content[j];
    if (isEscaped) {
      isEscaped = false;
    } else if (ch === "\\") {
      isEscaped = true;
    } else if (ch === closer) {
      return j === content.length - 1;
    }
  }

  return false;
}

function indentedReferenceDefinitionContinuationContent(line) {
  let contentEnd = line.length;
  while (contentEnd > 0 && /\s/.test(line[contentEnd - 1])) contentEnd -= 1;

  let i = 0;
  let leadingWhitespace = 0;
  while (i < contentEnd && (line[i] === " " || line[i] === "\t")) {
    leadingWhitespace += 1;
    i += 1;
  }
  if (leadingWhitespace === 0 || i >= contentEnd) return null;
  return line.slice(i, contentEnd);
}

function normalizeMarkdownReferenceLabel(label) {
  return label.trim().replace(/\s+/g, " ").toLowerCase();
}

function markdownLabelEnd(text, start) {
  if (start >= text.length || text[start] !== "[") return -1;

  let depth = 0;
  let isEscaped = false;
  for (let i = start; i < text.length; i += 1) {
    const ch = text[i];
    if (isEscaped) {
      isEscaped = false;
    } else if (ch === "\\") {
      isEscaped = true;
    } else if (ch === "[") {
      depth += 1;
    } else if (ch === "]") {
      depth -= 1;
      if (depth === 0) return i;
    }
  }

  return -1;
}

function markdownDestinationEnd(text, start) {
  if (start >= text.length || text[start] !== "(") return -1;

  let depth = 1;
  let isEscaped = false;
  let quote = null;
  let isAngleBracketDestination = false;
  let hasDestinationContent = false;
  let canStartTitleQuote = false;

  for (let i = start + 1; i < text.length; i += 1) {
    const ch = text[i];
    if (isEscaped) {
      isEscaped = false;
    } else if (ch === "\\") {
      isEscaped = true;
    } else if (quote) {
      if (ch === quote) quote = null;
    } else if (isAngleBracketDestination) {
      if (ch === ">") isAngleBracketDestination = false;
      hasDestinationContent = true;
      canStartTitleQuote = false;
    } else if (canStartTitleQuote && (ch === "\"" || ch === "'")) {
      quote = ch;
      canStartTitleQuote = false;
    } else if (ch === "<" && !hasDestinationContent && depth === 1) {
      isAngleBracketDestination = true;
      hasDestinationContent = true;
      canStartTitleQuote = false;
    } else if (ch === "(") {
      depth += 1;
      hasDestinationContent = true;
      canStartTitleQuote = false;
    } else if (ch === ")") {
      depth -= 1;
      if (depth === 0) return i;
      hasDestinationContent = true;
      canStartTitleQuote = false;
    } else if (/\s/.test(ch)) {
      if (hasDestinationContent && depth === 1) canStartTitleQuote = true;
    } else {
      if (canStartTitleQuote) return -1;
      hasDestinationContent = true;
      canStartTitleQuote = false;
    }
  }

  return -1;
}

// Requests are scoped to the session whose filesystem owns the path. Clearing
// the loader on navigation also drops late replies from the previous server.
function createTranscriptImageLoader(send, apply) {
  const pending = new Map(), cache = new Map(), active = new Set();
  let cachedCharacters = 0;
  function pump() {
    for (const [key, entry] of pending) {
      if (active.size >= 4) break;
      if (active.has(key)) continue;
      active.add(key);
      send({type: "readTranscriptImage", sessionId: entry.sessionId, path: entry.path});
    }
  }
  return {
    track(node, sessionId, path) {
      const key = JSON.stringify([sessionId, path]);
      if (cache.has(key)) { apply(node, cache.get(key)); return; }
      if (pending.has(key)) { pending.get(key).nodes.add(node); return; }
      pending.set(key, {sessionId, path, nodes: new Set([node])});
      pump();
    },
    receive(message) {
      const key = JSON.stringify([message.sessionId, message.path]);
      const entry = pending.get(key);
      if (!entry) return false;
      pending.delete(key); active.delete(key);
      pump();
      if (message.type !== "transcriptImage" || typeof message.data !== "string") return true;
      const data = message.data;
      if (data.length > 14 * 1024 * 1024) return true;
      while ((cachedCharacters + data.length > 16 * 1024 * 1024 || cache.size >= 32) && cache.size) {
        const oldest = cache.keys().next().value;
        cachedCharacters -= cache.get(oldest).length;
        cache.delete(oldest);
      }
      cache.set(key, data); cachedCharacters += data.length;
      entry.nodes.forEach(node => apply(node, data));
      return true;
    },
    reset() { pending.clear(); active.clear(); cache.clear(); cachedCharacters = 0; }
  };
}

function isLocalTranscriptImage(source) {
  return typeof source === "string" && source.length > 0 &&
    (/^file:/i.test(source) || !/^(?:[a-z][a-z0-9+.-]*:|\/\/)/i.test(source));
}

function transcriptImageMarkup(source, title, text) {
  const escape = value => String(value || "").replace(/[&<>"']/g, c => ({"&":"&amp;", "<":"&lt;", ">":"&gt;", '"':"&quot;", "'":"&#39;"}[c]));
  return '<img data-transcript-image="' + escape(source) + '" alt="' + escape(text) + '" title="' + escape(title) + '">';
}

function applyTranscriptImage(node, data) {
  // Cached replies can arrive while renderMessage is still building the row.
  queueMicrotask(() => {
    if (!node.isConnected) return;
    const bytes = Uint8Array.from(atob(data), c => c.charCodeAt(0));
    const url = URL.createObjectURL(new Blob([bytes]));
    node.onload = node.onerror = () => URL.revokeObjectURL(url);
    node.src = url;
  });
}

function loadTranscriptImages(node, sessionId) {
  if (!sessionId) return;
  node.querySelectorAll("img[data-transcript-image]").forEach(image => {
    transcriptImageLoader.track(image, sessionId, image.dataset.transcriptImage);
  });
}

// Render markdown to sanitized HTML (agent/user prose is untrusted — DOMPurify
// strips any script/event-handler injection). Falls back to escaped plain text
// if the libraries didn't load.
function md(text) {
  if (typeof marked === "undefined" || typeof DOMPurify === "undefined") {
    const d = document.createElement("div"); d.textContent = text || ""; return d.innerHTML;
  }
  const renderer = new marked.Renderer();
  const defaultImage = renderer.image.bind(renderer);
  renderer.image = (source, title, text) => isLocalTranscriptImage(source)
    ? transcriptImageMarkup(source, title, text) : defaultImage(source, title, text);
  return DOMPurify.sanitize(marked.parse(linkifyBareUrls(text), { gfm: true, breaks: true, renderer }));
}
function cap(s) { return s ? s.charAt(0).toUpperCase() + s.slice(1) : s; }

// Markdown into `node`, with GitHub alerts drawn as alerts.
// Re-rendering a streaming message keeps each <details> section the reader opened or closed.
function setMarkdown(node, text) {
  const open = [...node.querySelectorAll("details")].map((section) => section.open);
  node.innerHTML = md(text);
  decorateAlerts(node);
  node.querySelectorAll("details").forEach((section, index) => { if (index < open.length) section.open = open[index]; });
}

// A blockquote whose first line is "[!NOTE]", "[!TIP]", "[!IMPORTANT]", "[!WARNING]" or "[!CAUTION]"
// becomes a titled alert, as on the Mac and the phone. Text after the marker on its line is kept.
function decorateAlerts(node) {
  node.querySelectorAll("blockquote").forEach((quote) => {
    const paragraph = quote.firstElementChild;
    const first = paragraph?.tagName === "P" ? paragraph.firstChild : null;
    if (!first || first.nodeType !== Node.TEXT_NODE) return;
    const alert = RemoteTranscriptMarkdown.alertMarker(first.data.split("\n")[0]);
    if (!alert) return;
    first.data = first.data.replace(/^\s*\[![A-Za-z]+\]\s*/, "");
    if (!first.data) {
      const next = first.nextSibling;
      first.remove();
      if (next?.nodeName === "BR") next.remove();
    }
    if (!paragraph.childNodes.length) paragraph.remove();
    quote.classList.add("md-alert", "md-alert-" + alert.kind);
    quote.prepend(el("div", "md-alert-title", alert.title));
  });
}

// An agent row's text. Closed ```visual and ```chart fences draw as embedded visuals between its
// prose; such a row is built from segments so a streaming update can patch it in place.
function renderAgentText(node, m, sid) {
  const segments = agentSegments(m.text, sid);
  if (!segments.some((segment) => segment.type !== "markdown")) { setMarkdown(node, m.text); return; }
  node.dataset.segmented = "1";
  node.replaceChildren(...segments.map(segmentNode));
}

function agentSegments(text, sid) {
  return RemoteTranscriptMarkdown.splitVisualFences(text || "").map((segment, index) => segment.type === "visual"
    ? { ...segment, id: RemoteTranscriptMarkdown.stableVisualId(sid + ":" + index + ":" + segment.html) }
    : segment);
}

function segmentKey(segment) {
  return segment.type === "visual" ? "visual:" + segment.id : segment.type;
}

function segmentNode(segment) {
  let node;
  if (segment.type === "visual") {
    node = visualCardNode({ id: segment.id, title: segment.title || "Visual", html: segment.html,
                            presentation: "embedded", question: null });
  } else if (segment.type === "drawing") {
    node = el("div", "md-drawing", segment.title ? "Drawing " + segment.title + "…" : "Drawing visual…");
  } else {
    node = el("div", "md-segment");
    setMarkdown(node, segment.text);
    node.markdownText = segment.text;
  }
  node.dataset.segment = segmentKey(segment);
  return node;
}

// Updates a segmented agent row in place: a visual whose segment is unchanged keeps its node, because
// moving or rebuilding an iframe reloads its page. False when the text no longer has a visual.
function patchAgentSegments(node, m) {
  const segments = agentSegments(m.text, m.stableId);
  if (!segments.some((segment) => segment.type !== "markdown")) return false;
  const children = [...node.children];
  segments.forEach((segment, index) => {
    const child = children[index];
    if (child && child.dataset.segment === segmentKey(segment)) {
      if (segment.type === "markdown" && child.markdownText !== segment.text) {
        setMarkdown(child, segment.text);
        child.markdownText = segment.text;
      }
      return;
    }
    const next = segmentNode(segment);
    if (child) { forgetVisualCardsIn(child); child.replaceWith(next); } else node.append(next);
  });
  children.slice(segments.length).forEach((child) => { forgetVisualCardsIn(child); child.remove(); });
  loadTranscriptImages(node, currentSession);   // as renderMessage does: rewritten prose brings new <img> placeholders
  return true;
}

const TOOL_VERB = { read: "Read", search: "Searched", execute: "Ran", run: "Ran", edit: "Edit" };
// status → [icon name, color class]; the icon comes from ICON_SVG.
const TOOL_STATUS = { completed: ["check", "ok"], failed: ["cross", "err"], in_progress: ["pips", "run"], pending: ["pips", "run"], canceled: ["stop", "run"], cancelled: ["stop", "run"] };

// Mirrors the native ACP pane: plain agent prose, accent user bubbles, a
// collapsed "Thinking…" row, and collapsed tool/structured cards.
function renderMessage(m, sid, open) {
  let node;
  if (m.kind === "agent") {
    node = el("div", "msg md m-agent");
    renderAgentText(node, m, sid);
  } else if (m.kind === "user") {
    node = el("div", "msg md m-" + m.kind);
    const images = m.kind === "user" ? (m.images || []).filter(image => isLocalTranscriptImage(image.uri)) : [];
    node.innerHTML = md(images.length ? userTextWithoutImageLabels(m.text, images) : m.text);
    appendUserImages(node, images);
  } else if (m.kind === "systemNotice" || m.kind === "failureIncident") {
    node = el("div", "msg m-systemNotice", m.text || "");
  } else if (m.kind === "thought") {
    node = thoughtCard(m.text || "");
  } else if (m.kind === "toolCall") {
    node = toolCard(jparse(m.json) || {});
  } else if (m.kind === "visualAid") {
    node = renderVisualAid(m);
  } else if (m.kind === "fileEdit") {
    node = structCard("Edit", m.text || legacyFileEditPath(m.json) || "file", "");
  } else if (m.kind === "artifact") {
    node = artifactCard(m);
  } else if (m.kind === "plan") {
    node = structCard("Plan", "", planText(jparse(m.json)) || m.json || "");
  } else {
    node = el("div", "msg m-agent", m.text || "");
  }
  if (node.classList?.contains("m-collapsible")) {            // restore prior expand state
    node.dataset.sid = sid;
    if (open && open.has(sid)) setCardOpen(node, true);
  }
  loadTranscriptImages(node, currentSession);
  return node;
}

// A user row's text ends with one "🖼 name" paragraph per attached image,
// before any "📎" mention lines. Drops those labels, last image first, so the
// bubble can show the images instead.
function userTextWithoutImageLabels(text, images) {
  const parts = String(text || "").split("\n\n");
  let next = parts.length - 1;
  for (let i = images.length - 1; i >= 0; i--) {
    const label = "🖼 " + (images[i].name || "Image");
    while (next >= 0 && parts[next] !== label) next--;
    if (next < 0) break;
    parts.splice(next, 1);
    next--;
  }
  return parts.join("\n\n");
}

// Each image keeps its label until its bytes load, so one the Mac can't
// serve (deleted, too large) still says what was attached.
function appendUserImages(node, images) {
  if (!images.length) return;
  const strip = el("div", "user-images");
  for (const image of images) {
    const name = image.name || "Image";
    const frame = el("span", "user-image-frame");
    const thumbnail = document.createElement("img");
    thumbnail.className = "user-image";
    thumbnail.alt = name;
    thumbnail.dataset.transcriptImage = image.uri;
    thumbnail.addEventListener("load", () => frame.classList.add("is-loaded"), { once: true });
    thumbnail.onclick = () => { if (thumbnail.complete && thumbnail.naturalWidth) showImageViewer(thumbnail); };
    frame.append(el("span", "user-image-label", "🖼 " + name), thumbnail);
    strip.append(frame);
  }
  node.append(strip);
}

// Full-size view of a loaded transcript image; a tap anywhere closes it. The
// loader revokes its blob URL once the image has loaded, so the image element
// itself moves into the viewer and back.
function showImageViewer(image) {
  if (image.closest(".image-viewer")) return;
  const placeholder = document.createComment("image-viewer");
  const overlay = el("div", "image-viewer");
  image.replaceWith(placeholder);
  overlay.append(image);
  overlay.onclick = () => {
    overlay.remove();
    if (placeholder.isConnected) placeholder.replaceWith(image);
  };
  document.body.append(overlay);
}

// ---- Artifacts -----------------------------------------------------------
let artifactViewer = null;   // { dialog, body, opener, url, frame, frameId } while an artifact is open
const ARTIFACT_BLOCKED_TEXT = "Artifact blocked: it tried to leave the page.";

// An artifact row's card: its title and "HTML · v3 · 12 KB". It opens only when the host serves artifacts.
function artifactCard(m) {
  const reference = RemoteArtifacts.parseReference(m.json);
  if (!reference) return el("div", "msg m-agent", m.text || "");   // a malformed row shows its fallback text
  const view = RemoteArtifacts.cardView(reference, activeCapabilities().includes(RemoteArtifacts.CAPABILITY));
  const node = el("div", "msg m-artifact");
  const card = el("div", "artifact-card");
  const text = el("span", "artifact-text");
  text.append(el("span", "artifact-title", view.title), el("span", "artifact-detail", view.detail));
  card.append(text);
  if (view.openable) {
    const sessionId = currentSession;
    card.classList.add("is-openable");
    card.setAttribute("role", "button");
    card.tabIndex = 0;
    card.append(el("span", "artifact-open", "Open"));
    card.onclick = () => artifactReader.open(reference, sessionId, card);
    card.onkeydown = (event) => {
      if (event.key !== "Enter" && event.key !== " ") return;
      event.preventDefault();
      card.click();
    };
  }
  node.append(card);
  return node;
}

// The full-screen viewer for one artifact Version, drawn from artifactReader's views. A modal <dialog> keeps
// focus and assistive tech inside it; Close and Escape close it and return focus to its card.
function showArtifactViewer(view) {
  if (view.state === "closed") {
    removeArtifactViewer(false);
    return;
  }
  if (view.state === "loading" || (view.state === "file" && view.opener)) {
    removeArtifactViewer(false);
    openArtifactViewer(view.reference, view.opener);
  }
  if (!artifactViewer) return;
  if (view.state === "loading") {
    setArtifactViewerBody(el("p", "artifact-viewer-note", "Loading…"));
  } else if (view.state === "file") {
    setArtifactViewerBody(artifactFileNode(view.reference));
  } else if (view.state === "unavailable") {
    setArtifactViewerBody(el("p", "artifact-viewer-note", view.text));
  } else if (view.state === "contents") {
    let content;
    try {
      content = artifactContentNode(view);
    } catch {
      content = el("p", "artifact-viewer-note", RemoteArtifacts.unavailableText("unreadable"));
    }
    setArtifactViewerBody(content);
  }
}

function openArtifactViewer(reference, opener) {
  const dialog = el("dialog", "artifact-viewer");
  dialog.setAttribute("aria-labelledby", "artifact-viewer-title");
  const bar = el("div", "artifact-viewer-bar");
  const heading = el("div", "artifact-viewer-heading");
  const title = el("div", "artifact-viewer-title", reference.title);
  title.id = "artifact-viewer-title";
  heading.append(title, el("div", "artifact-viewer-detail", RemoteArtifacts.detailText(reference)));
  const close = el("button", "artifact-viewer-close", "Close");
  close.type = "button";
  close.autofocus = true;
  close.onclick = closeArtifactViewer;
  bar.append(heading, close);
  const body = el("div", "artifact-viewer-body");
  dialog.append(bar, body);
  dialog.addEventListener("keydown", (event) => {
    if (event.key !== "Escape") return;
    event.preventDefault();
    event.stopPropagation();   // the document's Escape would also close what is underneath
    closeArtifactViewer();
  });
  // Escape with focus outside any control still reaches the dialog as a cancel.
  dialog.addEventListener("cancel", (event) => {
    event.preventDefault();
    closeArtifactViewer();
  });
  document.body.append(dialog);
  artifactViewer = { dialog, body, opener, url: null, frame: null, frameId: null };
  dialog.showModal();
  close.focus();
}

function setArtifactViewerBody(node) {
  artifactViewer.body.replaceChildren(node);
  if (artifactViewer.frame && !artifactViewer.frame.isConnected) { artifactViewer.frame = null; artifactViewer.frameId = null; }
}

function artifactFileNode(reference) {
  const file = el("div", "artifact-viewer-file");
  file.append(el("div", "artifact-viewer-file-title", reference.title),
    el("div", "artifact-viewer-file-size", RemoteArtifacts.formatSize(reference.byteSize)));
  return file;
}

// HTML in the visual-aid sandbox, Markdown as transcript prose, images from a blob URL. Only these kinds reach
// here (RemoteArtifacts.rendersBytes), so nothing else is decoded.
function artifactContentNode({ reference, sessionId, kind, data }) {
  const bytes = RemoteArtifacts.decodeBase64(data);
  if (kind === "html") {
    const frame = document.createElement("iframe");
    frame.setAttribute("sandbox", RemoteVisualAid.SANDBOX);
    frame.setAttribute("referrerpolicy", "no-referrer");
    frame.setAttribute("title", reference.title);
    frame.className = "artifact-viewer-frame";
    // Registered before attaching, so the first load is counted.
    RemoteVisualAid.guardFrameNavigation(frame, () => {
      if (frame.isConnected) setArtifactViewerBody(el("p", "artifact-viewer-note", ARTIFACT_BLOCKED_TEXT));
    });
    frame.srcdoc = RemoteVisualAid.buildDocument(RemoteArtifacts.decodeText(bytes), reference.id,
      (source) => new DOMParser().parseFromString(source, "text/html"), "card");
    artifactViewer.frame = frame;   // its bridge forwards Escape (see the message listener)
    artifactViewer.frameId = reference.id;
    return frame;
  }
  if (kind === "markdown") {
    const node = el("div", "msg md artifact-viewer-markdown");
    setMarkdown(node, RemoteArtifacts.decodeText(bytes));
    // Local images arrive as placeholders, fetched from the artifact's session like transcript prose. The loader
    // applies a reply only to a node still in the document, so a closed viewer or host switch drops it.
    loadTranscriptImages(node, sessionId);
    return node;
  }
  const url = URL.createObjectURL(new Blob([bytes], { type: RemoteArtifacts.imageType(reference.path) }));
  artifactViewer.url = url;
  const image = document.createElement("img");
  image.className = "artifact-viewer-image";
  image.alt = reference.title;
  image.onerror = () => {
    if (image.isConnected) setArtifactViewerBody(el("p", "artifact-viewer-note", "This image can't be shown here."));
  };
  image.src = url;
  return image;
}

function closeArtifactViewer() {
  artifactReader.close();
  removeArtifactViewer(true);
}

function removeArtifactViewer(restoreFocus) {
  if (!artifactViewer) return;
  const { dialog, opener, url } = artifactViewer;
  artifactViewer = null;
  if (dialog.open) dialog.close();
  dialog.remove();
  if (url) URL.revokeObjectURL(url);
  if (restoreFocus && opener && opener.isConnected) opener.focus();
}

// Messages from the artifact's sandboxed page, sent by its bridge. Only the open viewer's own frame counts.
// Escape closes the viewer. A navigation replaces the frame at once, as for visual aids: waiting for the next
// document's load would let a stalled page show and run without the artifact's CSP.
window.addEventListener("message", (event) => {
  const viewer = artifactViewer;
  if (!viewer || !viewer.frame) return;
  const frameWindow = viewer.frame.contentWindow;
  if (RemoteVisualAid.navigationFromMessage(event.data, viewer.frameId, event.source, frameWindow)) {
    if (viewer.frame.isConnected) setArtifactViewerBody(el("p", "artifact-viewer-note", ARTIFACT_BLOCKED_TEXT));
    return;
  }
  if (RemoteVisualAid.escapeFromMessage(event.data, viewer.frameId, event.source, frameWindow)) closeArtifactViewer();
});

// ---- Visual aids ---------------------------------------------------------
const visualCards = new Map();   // visualId -> card state
let visualFrameOrder = [];       // live frame ids, least recently shown first
let visualObserver = null;
let visualFarObserver = null;

function takeOver() {
  if (currentSession) send({ type: "takeOver", sessionId: currentSession });
}

const visualDrafts = new Map();  // sessionId:visualId -> draft kept across a transcript resync of the same session
const visualSubmitted = new Set();   // sessionId:visualId of cards THIS phone answered; same keying and lifetime as the drafts

// A snapshot settles an in-flight submit (pending, error reset with the card) but keeps what the user picked or
// typed, and which cards this phone answered: `keepDrafts` stashes both before the cards are dropped. The
// answered flag is stashed even without a draft, so a later rollback still reports the failed send.
function resetVisualCards(keepDrafts) {
  if (keepDrafts && currentSession) {
    visualCards.forEach((card, id) => {
      const key = currentSession + ":" + id;
      const draft = RemoteVisualAid.stashDraft(card);
      if (draft) visualDrafts.set(key, draft);
      if (card.submitted === true) visualSubmitted.add(key);
    });
  }
  if (visualObserver) visualObserver.disconnect();
  if (visualFarObserver) visualFarObserver.disconnect();
  visualObserver = null;
  visualFarObserver = null;
  visualCards.clear();
  visualFrameOrder = [];
}

// Forgets the card of `node` and of every visual inside it, as when a row leaves the transcript.
function forgetVisualCardsIn(node) {
  if (!node) return;
  if (node.dataset?.visualId) forgetVisualCard(node.dataset.visualId);
  node.querySelectorAll?.("[data-visual-id]").forEach((inner) => forgetVisualCard(inner.dataset.visualId));
}

function forgetVisualCard(visualId) {
  visualFrameOrder = RemoteVisualAid.releaseFrame(visualFrameOrder, visualId);
  const card = visualCards.get(visualId);
  if (card && visualObserver) visualObserver.unobserve(card.node);
  if (card && visualFarObserver) visualFarObserver.unobserve(card.node);
  visualCards.delete(visualId);
}

function renderVisualAid(m) {
  const visual = RemoteVisualAid.parseVisual(m.json);
  if (!visual) return el("div", "msg m-agent", m.text || "");   // an old or malformed row shows its title
  const node = visualCardNode(visual);
  node.dataset.kind = "visualAid";
  return node;
}

// A visual's card, registered so the frame budget and observers manage its page.
function visualCardNode(visual) {
  // An embedded visual is part of the reply: no card chrome or title, only the page.
  const presentation = RemoteVisualAid.presentationOf(visual);
  const node = el("div", presentation === "embedded" ? "msg m-visual m-visual-embedded" : "msg m-visual");
  node.dataset.visualId = visual.id;
  const host = el("div", "visual-host");
  const answer = el("div", "visual-answer");
  if (presentation === "embedded") node.append(host, answer);
  else node.append(el("div", "visual-title", visual.title), host, answer);
  const card = { id: visual.id, node, host, answer, visual, presentation, frame: null, height: RemoteVisualAid.HEIGHT_MIN,
                 selected: [], note: "", pending: false, submitted: false, requestId: null, paused: false, blocked: false, error: "", signature: "" };
  const draftKey = currentSession + ":" + visual.id;
  card.submitted = RemoteVisualAid.restoreSubmitted(visual, visualSubmitted.has(draftKey));
  visualSubmitted.delete(draftKey);   // a live card carries it; an unanswered row already shows the outcome
  const restored = RemoteVisualAid.restoreDraft(visual, visualDrafts.get(draftKey));
  visualDrafts.delete(draftKey);   // an answered row or a changed question drops it; a restored one lives on the card
  if (restored) { card.selected = restored.selected; card.note = restored.note; }
  visualCards.set(visual.id, card);
  showVisualPlaceholder(card, "Visual not loaded", true);
  observeVisualCard(card);
  renderVisualAnswer(card);
  return node;
}

// An upsert that only changes the answer must not rebuild the frame: that would reload the page.
function updateVisualAid(node, m) {
  const visual = RemoteVisualAid.parseVisual(m.json);
  const card = visual && visualCards.get(visual.id);
  if (!card || card.node !== node) return false;
  const next = RemoteVisualAid.nextCardState(card, visual);
  card.visual = visual;
  card.pending = next.pending;
  card.submitted = next.submitted;
  card.error = next.error;
  card.requestId = null;
  renderVisualAnswer(card);
  return true;
}

function showVisualPlaceholder(card, text, canShow) {
  card.frame = null;
  const label = el("div", "visual-placeholder-text", text);
  if (!canShow) { card.host.replaceChildren(label); return; }
  const button = el("button", "visual-show", "Show visual");
  button.type = "button";
  button.onclick = () => { card.paused = false; mountVisualFrame(card); };
  card.host.replaceChildren(label, button);
}

function mountVisualFrame(card) {
  if (card.frame || card.blocked) return;
  let srcdoc;
  try {
    srcdoc = RemoteVisualAid.buildDocument(card.visual.html, card.id,
      (source) => new DOMParser().parseFromString(source, "text/html"), card.presentation);
  } catch {
    showVisualPlaceholder(card, "Visual unavailable", false);
    return;
  }
  const admitted = RemoteVisualAid.admitFrame(visualFrameOrder, card.id, RemoteVisualAid.MAX_LIVE_FRAMES);
  visualFrameOrder = admitted.order;
  admitted.evicted.forEach((id) => {
    const other = visualCards.get(id);
    if (!other) return;
    other.paused = true;   // only an explicit tap remounts a card the budget evicted
    showVisualPlaceholder(other, "Visual paused to save memory", true);
  });
  const frame = document.createElement("iframe");
  frame.setAttribute("sandbox", RemoteVisualAid.SANDBOX);
  frame.setAttribute("referrerpolicy", "no-referrer");
  frame.setAttribute("title", card.visual.title);
  frame.className = "visual-frame";
  if (card.visual.question) {   // display-only: no click, key or assistive input reaches the page
    frame.setAttribute("inert", "");
    frame.tabIndex = -1;
    frame.classList.add("is-inert");
  }
  frame.style.height = card.height + "px";
  RemoteVisualAid.guardFrameNavigation(frame, () => blockVisualFrame(card, frame));   // registered before attaching, so the first load is counted
  frame.srcdoc = srcdoc;
  card.frame = frame;
  card.host.replaceChildren(frame);
}

// The frame navigated itself: drop it at once and never mount it again automatically (a looping script would hammer).
function blockVisualFrame(card, frame) {
  if (card.blocked || card.frame !== frame) return;
  frame.remove();
  visualFrameOrder = RemoteVisualAid.releaseFrame(visualFrameOrder, card.id);
  card.blocked = true;
  showVisualPlaceholder(card, RemoteVisualAid.BLOCKED_TEXT, false);
}

function observeVisualCard(card) {
  if (!("IntersectionObserver" in window)) { mountVisualFrame(card); return; }
  if (!visualObserver) {
    visualObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        const card = visualCards.get(entry.target.dataset.visualId);
        if (!card) return;
        if (card.frame) {
          if (entry.isIntersecting) visualFrameOrder = RemoteVisualAid.touchFrame(visualFrameOrder, card.id);
        } else if (RemoteVisualAid.shouldMount(card, entry.isIntersecting)) {
          mountVisualFrame(card);
        }
      });
    }, { root: $("messages"), rootMargin: "100% 0px" });
  }
  if (!visualFarObserver) {
    // A card scrolled far away drops its frame; it is not "paused", so the near observer remounts it on return.
    visualFarObserver = new IntersectionObserver((entries) => {
      entries.forEach((entry) => {
        if (entry.isIntersecting) return;
        const card = visualCards.get(entry.target.dataset.visualId);
        if (!card || !card.frame) return;
        visualFrameOrder = RemoteVisualAid.releaseFrame(visualFrameOrder, card.id);
        showVisualPlaceholder(card, "Visual not loaded", true);
      });
    }, { root: $("messages"), rootMargin: "300% 0px" });
  }
  visualObserver.observe(card.node);
  visualFarObserver.observe(card.node);
}

window.addEventListener("message", (event) => {
  const data = event.data;
  if (!data || typeof data.id !== "string") return;
  const card = visualCards.get(data.id);
  if (!card || !card.frame) return;
  if (RemoteVisualAid.navigationFromMessage(data, card.id, event.source, card.frame.contentWindow)) {
    blockVisualFrame(card, card.frame);
    return;
  }
  const height = RemoteVisualAid.heightFromMessage(data, card.id, event.source, card.frame.contentWindow, card.presentation);
  if (height === null) return;
  card.height = height;
  card.frame.style.height = height + "px";
});

function renderVisualAnswer(card) {
  const view = RemoteVisualAid.answerView(card.visual, {
    canDrive: canDriveKnown && canDrive, pending: card.pending, error: card.error, selected: card.selected, note: card.note });
  // Skip a redraw that would change nothing, so a typing user keeps focus when unrelated state ticks.
  // The view carries ownership (editable, hint), so a canDrive change alone still redraws the controls.
  const signature = JSON.stringify({ ...view, note: undefined });
  if (signature === card.signature) return;
  card.signature = signature;
  const box = card.answer;
  box.replaceChildren();
  if (view.kind === "none") return;
  if (view.kind === "dismissed") { box.append(el("div", "visual-summary", "Dismissed")); return; }
  if (view.kind === "answered") {
    box.append(el("div", "visual-summary", "Answered: " + view.labels.join(", ")));
    if (view.note) box.append(el("div", "visual-note-summary", view.note));
    return;
  }
  box.append(el("div", "visual-prompt", view.prompt));
  view.options.forEach((option) => {
    const row = el("label", "visual-option");
    const input = document.createElement("input");
    input.type = view.multiple ? "checkbox" : "radio";
    input.name = "visual-" + card.id;
    input.checked = option.checked;
    input.disabled = !view.editable;
    input.onchange = () => {
      card.selected = RemoteVisualAid.toggleSelection(card.visual.question, card.selected, option.id);
      renderVisualAnswer(card);
    };
    row.append(input, el("span", "visual-option-label", option.label));
    box.append(row);
  });
  const note = document.createElement("textarea");
  note.className = "visual-note";
  note.placeholder = "Add a note (optional)";
  note.value = card.note;   // no maxLength: it counts UTF-16 units, the limit counts graphemes (canSubmit enforces it)
  note.disabled = !view.editable;
  const submit = el("button", "visual-submit", view.pending ? "Sending…" : "Submit");
  submit.type = "button";
  submit.disabled = !view.canSubmit;
  note.oninput = () => {
    card.note = note.value;
    submit.disabled = !RemoteVisualAid.answerView(card.visual, {
      canDrive: canDriveKnown && canDrive, pending: card.pending, selected: card.selected, note: card.note }).canSubmit;
  };
  submit.onclick = () => submitVisual(card, "answer");
  const dismiss = el("button", "visual-dismiss", "Dismiss");
  dismiss.type = "button";
  dismiss.disabled = !view.editable;
  dismiss.onclick = () => submitVisual(card, "dismiss");
  const actions = el("div", "visual-actions");
  actions.append(submit, dismiss);
  box.append(note, actions);
  if (view.hint) {
    const hint = el("button", "visual-takeover", view.hint);
    hint.type = "button";
    hint.onclick = takeOver;
    box.append(hint);
  }
  if (view.error) box.append(el("div", "visual-error", view.error));
}

function submitVisual(card, action) {
  if (!currentSession || card.pending) return;
  const msg = RemoteVisualAid.buildResponse(currentSession, card.visual, action, card.selected, card.note);
  if (!msg) return;
  card.requestId = RemoteVisualAid.newRequestId();
  card.pending = true;
  card.submitted = true;
  card.error = "";
  renderVisualAnswer(card);
  send({ ...msg, requestId: card.requestId });
}

function rejectVisual(visualId, reason, requestId) {
  const card = visualCards.get(visualId);
  if (!card) return;
  const next = RemoteVisualAid.applyRejection(card, reason, requestId);
  if (!next) return;   // another phone's request: this card is not waiting on a reply
  card.pending = next.pending;
  card.submitted = next.submitted;
  card.error = next.error;
  card.requestId = null;
  renderVisualAnswer(card);
}

function refreshVisualCards() { visualCards.forEach(renderVisualAnswer); }

function thoughtCard(text) {
  const d = el("div", "msg m-thought m-collapsible");
  const button = el("button", "thought-toggle");
  button.type = "button";
  button.append(icon("pips"), document.createTextNode("Thinking…"));
  button.dataset.cardToggle = "true";
  button.setAttribute("aria-expanded", "false");
  const body = el("div", "thought-body", text);
  body.dataset.cardBody = "true";
  body.hidden = true;
  button.onclick = () => setCardOpen(d, !d.classList.contains("is-open"));
  d.append(button, body);
  return d;
}

function toolCard(tc) {
  const verb = TOOL_VERB[tc.kind] || (tc.kind ? cap(tc.kind) : "Tool");
  const name = toolDisplayName(tc, verb);
  const card = structCard(verb, name, toolBody(tc), tc.preview || toolCollapsedPreview(tc));
  const [iconName, scls] = TOOL_STATUS[tc.status] || [null, "run"];
  const status = iconName ? icon(iconName, "tool-status " + scls) : el("span", "tool-status " + scls, tc.status || "");
  card.querySelector(".tool-chev").insertAdjacentElement("beforebegin", status);
  appendToolImages(card, tc.assets);
  return card;
}

function appendToolImages(card, assets) {
  for (const asset of assets || []) {
    if (asset.kind !== "image" && !/^image\//i.test(asset.mimeType || "")) continue;
    const image = document.createElement("img");
    image.className = "tool-image";
    image.alt = asset.name || "Image";
    if (asset.data) {
      applyTranscriptImage(image, asset.data);
    } else if (isLocalTranscriptImage(asset.uri)) {
      image.dataset.transcriptImage = asset.uri;
    } else if (/^(https?:|data:image\/)/i.test(asset.uri || "")) {
      image.src = asset.uri;
    } else { continue; }
    card.querySelector(".tool-body").append(image);
  }
}

function toolBody(tc) {
  const rows = toolMetadataRows(tc);
  const content = RemoteChangesView.toolDiffText(tc.content, tc.diffs);
  if (typeof content === "string" && content) {
    return rows.length ? rows.map(([key, value]) => `${key}: ${value}`).join("\n") + "\n\n" + content : content;
  }
  if (!rows.length) {
    if (tc.status === "in_progress" || tc.status === "pending") return "Working…";
    if (tc.status === "canceled" || tc.status === "cancelled") return "Canceled.";
    return "Tool invoked.";
  }
  return rows.map(([key, value]) => `${key}: ${value}`).join("\n");
}

function toolDisplayName(tc, verb) {
  const candidates = [
    tc.title,
    Array.isArray(tc.locations) ? tc.locations[0] : "",
    tc.toolCallId
  ];
  const name = candidates.find(v => typeof v === "string" && v.trim().length > 0) || "";
  // The row already shows the verb: "Read foo.js" keeps only "foo.js".
  const lower = name.toLowerCase(), v = verb.toLowerCase();
  if (lower === v) return "";
  return lower.startsWith(v + " ") ? name.slice(v.length + 1).trimStart() : name;
}

function toolCollapsedPreview(tc) {
  const rows = toolMetadataRows(tc);
  const priority = ["rawInput", "params", "input", "arguments", "locations", "toolCallId"];
  for (const key of priority) {
    const row = rows.find(([k]) => k === key);
    if (row) return `${row[0]}: ${singleLine(row[1])}`;
  }
  if (tc.status === "in_progress" || tc.status === "pending") return "Working…";
  if (tc.status === "completed") return "Completed";
  if (tc.status === "failed") return "Failed";
  if (tc.status === "canceled" || tc.status === "cancelled") return "Canceled";
  return "Tool executed";
}

function toolMetadataRows(tc) {
  return [
    ["toolCallId", tc.toolCallId],
    ["title", tc.title],
    ["kind", tc.kind],
    ["status", tc.status],
    ["preview", tc.preview],
    ["rawInput", valuePreview(tc.rawInput)],
    ["params", valuePreview(tc.params)],
    ["input", valuePreview(tc.input)],
    ["arguments", valuePreview(tc.arguments)],
    ["rawOutput", valuePreview(tc.rawOutput)],
    ["locations", Array.isArray(tc.locations) ? tc.locations.join("\n") : ""],
    ["terminalIds", Array.isArray(tc.terminalIds) ? tc.terminalIds.join("\n") : ""]
  ].filter(([, value]) => typeof value === "string" && value.length > 0);
}

function valuePreview(value) {
  if (value === null || value === undefined) return "";
  if (typeof value === "string") return value;
  try { return JSON.stringify(value, null, 2); } catch { return String(value); }
}

function singleLine(value) {
  return (value || "").replace(/\s+/g, " ").trim();
}

function handleCardToggleKeydown(event) {
  if (event.key !== "Enter" && event.key !== " ") return;
  event.preventDefault();
  const card = event.currentTarget.closest(".m-collapsible");
  if (card) setCardOpen(card, !card.classList.contains("is-open"));
}

// One collapsed row: › VERB command ✓ ⌄ — the command slot shows the tool's
// name (path, command line) and falls back to the input preview when the
// tool has no name of its own.
function structCard(verb, name, body, preview) {
  const d = el("div", "msg m-tool m-collapsible");
  const toggle = el("div", "tool-toggle");
  toggle.dataset.cardToggle = "true";
  toggle.setAttribute("role", "button");
  toggle.setAttribute("aria-expanded", "false");
  toggle.tabIndex = 0;
  toggle.append(icon("chevR", "tool-exp"));
  // A card with nothing to name, such as a plan, shows its verb as the name.
  if (name || preview) toggle.append(el("span", "tool-verb", verb), el("span", "tool-cmd", name || preview));
  else toggle.append(el("span", "tool-cmd", verb));
  toggle.append(icon("chevD", "tool-chev"));
  const content = el("pre", "tool-body", body || "");
  content.dataset.cardBody = "true";
  content.hidden = true;
  toggle.onclick = () => setCardOpen(d, !d.classList.contains("is-open"));
  toggle.onkeydown = handleCardToggleKeydown;
  d.append(toggle, content);
  return d;
}

function setCardOpen(card, isOpen) {
  card.classList.toggle("is-open", isOpen);
  const body = card.querySelector("[data-card-body]");
  if (body) body.hidden = !isOpen;
  const toggle = card.querySelector("[data-card-toggle]");
  if (toggle) toggle.setAttribute("aria-expanded", isOpen ? "true" : "false");
}

function planText(o) {
  if (Array.isArray(o)) return o.map(it => "• " + (it.content || it.title || JSON.stringify(it)) + (it.status ? "  (" + it.status + ")" : "")).join("\n");
  return o ? JSON.stringify(o, null, 2) : "";
}

let permState = null;
function showPermission(sessionId, payload) {
  permState = { sessionId, requestId: payload.requestId };
  // #perm-scroll is reused across prompts and keeps its scrollTop —
  // without resetting it, a short prompt shown after a long, scrolled one
  // can open already scrolled past its own heading/tool name.
  const scrollEl = $("perm-scroll");
  if (scrollEl) scrollEl.scrollTop = 0;
  // `title`/`reason`/option `description`/`mcpServerName` come from the
  // adapter's `_meta.permission` extension (see ACPPermissionPresentation
  // on the native side) and are absent for adapters that don't send it —
  // fall back to the generic prompt so untagged adapters render as before.
  // When a metadata title is present it becomes a heading ABOVE the tool
  // name, never replacing it — approving without seeing what will actually
  // run (e.g. a generic "Run command?" hiding the real command) would be
  // a real safety regression, matching how the native prompt keeps both.
  const headingEl = $("perm-heading");
  if (headingEl) {
    headingEl.textContent = payload.title || "";
    headingEl.hidden = !payload.title;
  }
  $("perm-tool").textContent = payload.title ? payload.toolName : ("Allow “" + payload.toolName + "”?");
  const reasonEl = $("perm-reason");
  if (reasonEl) {
    reasonEl.textContent = payload.reason || "";
    reasonEl.hidden = !payload.reason;
  }
  const serverEl = $("perm-server");
  if (serverEl) {
    serverEl.textContent = payload.mcpServerName ? "via " + payload.mcpServerName : "";
    serverEl.hidden = !payload.mcpServerName;
  }
  const box = $("perm-options"); box.innerHTML = "";
  // Only bind Enter/default-button styling when the adapter explicitly set
  // `defaultToNo` — moving it to the once-only reject option. Untagged
  // adapters (defaultToNo absent/false) get no default button at all, same
  // as the native prompt: focusing Allow there would silently bind Enter
  // to approve every legacy prompt.
  let defaultButton = null;
  payload.options.forEach(o => {
    const wrap = document.createElement("div");
    wrap.className = "perm-option";
    const b = document.createElement("button");
    b.textContent = o.name;
    b.className = o.kind.startsWith("allow") ? "btn-allow" : "btn-deny";
    if (payload.defaultToNo && o.kind === "reject_once") { b.classList.add("is-default"); defaultButton = b; }
    b.onclick = () => {
      // "once" kinds send null so the server reproduces the local prompt's
      // mapping (once → don't persist / re-ask next time); only "*_always"
      // persists. Sending "session" here would silently auto-approve later calls.
      send({ type: "permissionDecision", sessionId, requestId: payload.requestId, optionId: o.optionId, persistScope: o.kind.endsWith("always") ? "project" : null });
      hidePermission();
    };
    wrap.appendChild(b);
    if (o.description) {
      const desc = document.createElement("p");
      desc.className = "perm-option-desc";
      desc.textContent = o.description;
      wrap.appendChild(desc);
    }
    box.appendChild(wrap);
  });
  $("permission").classList.remove("hidden");
  // preventScroll: #perm-scroll is a scrollable ancestor now (see the
  // scrollable-sheet fix) — a plain focus() would scroll a below-the-fold
  // reject button into view, hiding the heading/tool name it was made
  // scrollable to keep visible.
  if (defaultButton) defaultButton.focus({ preventScroll: true });
}
function hidePermission() { $("permission").classList.add("hidden"); permState = null; releaseHeldPrompt("permission"); }

// --- Question sheet ---
let questionState = null;
// Map<questionId, Set<optionId>> — tracks selected option ids per question.
let questionSelections = new Map();

function showQuestion(sessionId, payload) {
  const questions = payload.questions || [];
  if (questions.length === 0) { hideQuestion(); return; }   // nothing to answer — don't show a trapping empty sheet
  if (dismissedQuestion && dismissedQuestion.sessionId === sessionId && dismissedQuestion.requestId === payload.requestId) { hideQuestion(); return; }   // user already closed this exact prompt
  questionState = { sessionId, requestId: payload.requestId };
  questionSelections = new Map();

  const titleEl = $("question-title");
  if (payload.title) {
    titleEl.textContent = payload.title;
    titleEl.classList.remove("hidden");
  } else {
    titleEl.textContent = "";
    titleEl.classList.add("hidden");
  }

  const body = $("question-body");
  body.innerHTML = "";

  questions.forEach(q => {
    questionSelections.set(q.id, new Set());

    const block = document.createElement("div");
    block.className = "question-block";

    const prompt = document.createElement("p");
    prompt.className = "question-prompt";
    prompt.textContent = q.prompt;
    block.appendChild(prompt);

    q.options.forEach(o => {
      const btn = document.createElement("button");
      btn.className = "option-btn";
      btn.textContent = o.label;
      btn.onclick = () => {
        const sel = questionSelections.get(q.id);
        if (q.allowMultiple) {
          if (sel.has(o.id)) {
            sel.delete(o.id);
            btn.classList.remove("is-selected");
          } else {
            sel.add(o.id);
            btn.classList.add("is-selected");
          }
        } else {
          // Single-select: deselect all siblings, then select this one.
          const allBtns = block.querySelectorAll(".option-btn");
          sel.clear();
          allBtns.forEach(b => b.classList.remove("is-selected"));
          sel.add(o.id);
          btn.classList.add("is-selected");
        }
        updateSubmitState();
      };
      block.appendChild(btn);
    });

    body.appendChild(block);
  });

  updateSubmitState();
  $("question").classList.remove("hidden");
}

function updateSubmitState() {
  // Submit is enabled only when every question has at least one selected option.
  let complete = questionSelections.size > 0;
  questionSelections.forEach(sel => { if (sel.size === 0) complete = false; });
  $("question-submit").disabled = !complete;
}

function submitQuestion() {
  if (!questionState) return;
  const answers = [];
  questionSelections.forEach((sel, questionId) => {
    answers.push({ questionId, selectedOptionIds: Array.from(sel) });
  });
  send({ type: "questionAnswer", sessionId: questionState.sessionId, requestId: questionState.requestId, answers });
  hideQuestion();
}

function hideQuestion() {
  $("question").classList.add("hidden");
  questionState = null;
  questionSelections = new Map();
  releaseHeldPrompt("question");
}

function dismissQuestion() {
  if (questionState) dismissedQuestion = { sessionId: questionState.sessionId, requestId: questionState.requestId };   // keep this exact prompt dismissed across re-sends
  hideQuestion();
}

// --- Cursor plan approval sheet ---
let planState = null;

function showPlan(sessionId, payload) {
  planState = { sessionId, payload };
  $("plan-title").textContent = payload.name || "Review plan";
  $("plan-overview").textContent = payload.overview || "";
  $("plan-overview").classList.toggle("hidden", !(payload.overview || "").trim());
  $("plan-body").textContent = payload.plan || "";
  const todos = $("plan-todos");
  todos.innerHTML = "";
  (payload.todos || []).forEach(item => {
    const row = el("div", "plan-todo");
    row.append(el("span", "plan-todo-status", item.status || "pending"));
    row.append(el("span", "plan-todo-content", item.content || ""));
    todos.appendChild(row);
  });
  todos.classList.toggle("hidden", todos.children.length === 0);
  $("plan-reason").value = "";
  updatePlanRejectState();
  $("plan").classList.remove("hidden");
}

function updatePlanRejectState() {
  $("plan-reject").disabled = $("plan-reason").value.trim().length === 0;
}

function acceptPlan() {
  if (!planState) return;
  const { sessionId, payload } = planState;
  send({ type: "planResponse", sessionId, requestId: payload.requestId, action: "accept" });
  hidePlan();
}

function rejectPlan() {
  if (!planState) return;
  const reason = $("plan-reason").value.trim();
  if (!reason) return;
  const { sessionId, payload } = planState;
  send({ type: "planResponse", sessionId, requestId: payload.requestId, action: "reject", reason });
  hidePlan();
}

function hidePlan() {
  $("plan").classList.add("hidden");
  planState = null;
  releaseHeldPrompt("plan");
}

// --- Standard ACP elicitation sheet ---
let elicitationState = null;
let elicitationInputs = new Map();

function showElicitation(sessionId, payload) {
  elicitationState = { sessionId, payload };
  elicitationInputs = new Map();
  $("elicitation-title").textContent = payload.title || (payload.mode === "url" ? "Continue in browser" : "Input requested");
  $("elicitation-message").textContent = payload.message || "";
  $("elicitation-error").classList.add("hidden");
  const body = $("elicitation-body");
  body.innerHTML = "";

  if (payload.mode === "url") {
    const host = safeURLHost(payload.url);
    if (host) body.appendChild(el("p", "elicitation-label", host));
    body.appendChild(el("div", "elicitation-url", payload.url || ""));
    $("elicitation-submit").textContent = "Open Browser";
  } else {
    (payload.fields || []).forEach(field => body.appendChild(renderElicitationField(field)));
    $("elicitation-submit").textContent = "Submit";
  }
  $("elicitation").classList.remove("hidden");
}

function renderElicitationField(field) {
  const block = el("div", "elicitation-field");
  block.appendChild(el("label", "elicitation-label", field.title + (field.required ? " · Required" : "")));
  if (field.description) block.appendChild(el("p", "elicitation-description", field.description));

  if (!["string", "number", "integer", "boolean", "array"].includes(field.type)) {
    elicitationInputs.set(field.key, { field, unsupported: true });
    block.appendChild(el("p", "elicitation-description", "This field type is not supported."));
    return block;
  }

  if ((field.type === "string" && field.options.length > 0) || field.type === "array") {
    const hasDefault = field.defaultValue !== null && field.defaultValue !== undefined;
    const selected = new Set(Array.isArray(field.defaultValue) ? field.defaultValue : (typeof field.defaultValue === "string" ? [field.defaultValue] : []));
    elicitationInputs.set(field.key, { field, selected, touched: hasDefault });
    field.options.forEach(option => {
      const button = el("button", "option-btn", option.title || option.value);
      if (selected.has(option.value)) button.classList.add("is-selected");
      button.onclick = () => {
        const multiple = field.type === "array";
        if (!multiple) {
          selected.clear();
          block.querySelectorAll(".option-btn").forEach(item => item.classList.remove("is-selected"));
        }
        if (multiple && selected.has(option.value)) {
          selected.delete(option.value);
          button.classList.remove("is-selected");
        } else if (!field.maxItems || selected.size < field.maxItems) {
          selected.add(option.value);
          button.classList.add("is-selected");
        }
        elicitationInputs.get(field.key).touched = true;
      };
      block.appendChild(button);
    });
    return block;
  }

  if (field.type === "boolean") {
    const label = el("label", "elicitation-check");
    const input = document.createElement("input");
    input.type = "checkbox";
    input.checked = field.defaultValue === true;
    const state = { field, input, touched: field.defaultValue !== null && field.defaultValue !== undefined };
    input.onchange = () => { state.touched = true; };
    elicitationInputs.set(field.key, state);
    label.append(input, document.createTextNode(field.title));
    block.appendChild(label);
    return block;
  }

  const input = document.createElement("input");
  input.className = "elicitation-input";
  input.type = field.format === "date" ? "date"
    : (field.format === "date-time" ? "datetime-local"
      : (field.format === "email" ? "email"
        : (field.format === "uri" ? "url"
          : ((field.type === "number" || field.type === "integer") ? "number" : "text"))));
  if (field.type === "integer") input.step = "1";
  if (field.format === "date-time") input.step = "0.001";
  if (field.minimum !== null && field.minimum !== undefined) input.min = String(field.minimum);
  if (field.maximum !== null && field.maximum !== undefined) input.max = String(field.maximum);
  if (field.minLength !== null && field.minLength !== undefined) input.minLength = field.minLength;
  if (field.maxLength !== null && field.maxLength !== undefined) input.maxLength = field.maxLength;
  if (field.defaultValue !== null && field.defaultValue !== undefined) {
    input.value = field.format === "date-time"
      ? elicitationDateTimeLocalValue(field.defaultValue)
      : String(field.defaultValue);
  }
  const state = { field, input, touched: input.value.length > 0 };
  input.oninput = () => { state.touched = true; };
  elicitationInputs.set(field.key, state);
  block.appendChild(input);
  return block;
}

function submitElicitation() {
  if (!elicitationState) return;
  const { sessionId, payload } = elicitationState;
  if (payload.mode === "url") {
    const opened = window.open("about:blank", "_blank");
    if (!opened) {
      showElicitationError("The browser blocked this URL. Allow pop-ups and try again.");
      return;
    }
    opened.opener = null;
    send({ type: "elicitationResponse", sessionId, requestId: payload.requestId, action: "accept" });
    opened.location.replace(payload.url);
    hideElicitation();
    return;
  }

  const content = {};
  for (const [key, state] of elicitationInputs) {
    const field = state.field;
    if (state.unsupported) {
      if (field.required) return showElicitationError(`Cannot submit the unsupported field ${field.title}.`);
      continue;
    }
    if (state.selected) {
      if (!field.required && !state.touched) continue;
      if (field.required && state.selected.size === 0) return showElicitationError(`Choose a value for ${field.title}.`);
      if (field.minItems && state.selected.size < field.minItems) return showElicitationError(`Choose at least ${field.minItems} values for ${field.title}.`);
      if (field.type === "array") content[key] = Array.from(state.selected);
      else if (state.selected.size > 0) content[key] = Array.from(state.selected)[0];
      continue;
    }
    const input = state.input;
    if (!input.checkValidity()) return showElicitationError(`Check the value for ${field.title}.`);
    if (!field.required && !state.touched) continue;
    if (elicitationRequiredValueIsMissing(field, input.value)) {
      return showElicitationError(`Enter a value for ${field.title}.`);
    }
    if (!field.required && (field.type === "number" || field.type === "integer") && input.value.trim() === "") {
      continue;
    }
    if (!field.required && field.type === "string" && input.value === "") {
      continue;
    }
    if (!elicitationFormatIsValid(field, input.value)) {
      return showElicitationError(`Check the value for ${field.title}.`);
    }
    if (field.type === "boolean") content[key] = input.checked;
    else if (field.type === "number") content[key] = Number(input.value);
    else if (field.type === "integer") {
      const value = Number(input.value);
      if (!Number.isInteger(value)) return showElicitationError(`Enter a whole number for ${field.title}.`);
      content[key] = value;
    }
    else if (field.format === "date-time" && input.value) content[key] = new Date(input.value).toISOString();
    else content[key] = input.value;
  }
  send({ type: "elicitationResponse", sessionId, requestId: payload.requestId, action: "accept", content });
}

function elicitationRequiredValueIsMissing(field, value) {
  if (!field.required || value !== "") return false;
  if (field.type === "number" || field.type === "integer") return true;
  if (["date", "date-time", "email", "uri"].includes(field.format)) return true;
  if (field.minLength && field.minLength > 0) return true;
  if (field.pattern) {
    try { return !new RegExp(field.pattern).test(value); } catch { return false; }
  }
  return false;
}

function elicitationFormatIsValid(field, value) {
  if (field.pattern) {
    try {
      if (!new RegExp(field.pattern).test(value)) return false;
    } catch {}
  }
  if (field.format === "email") {
    const parts = value.split("@");
    return parts.length === 2 && parts[0].length > 0 && parts[1].includes(".");
  }
  if (field.format === "uri") {
    try { return new URL(value).protocol.length > 0; } catch { return false; }
  }
  return true;
}

function elicitationDateTimeLocalValue(raw) {
  const date = new Date(raw);
  if (Number.isNaN(date.getTime())) return "";
  const pad = value => String(value).padStart(2, "0");
  const base = `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}`
    + `T${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
  return date.getMilliseconds() === 0
    ? base
    : `${base}.${String(date.getMilliseconds()).padStart(3, "0")}`;
}

function resolveElicitation(action) {
  if (!elicitationState) return;
  const { sessionId, payload } = elicitationState;
  send({ type: "elicitationResponse", sessionId, requestId: payload.requestId, action });
  hideElicitation();
}

function showElicitationError(message) {
  const error = $("elicitation-error");
  error.textContent = message;
  error.classList.remove("hidden");
}

function safeURLHost(raw) {
  try { return new URL(raw).host; } catch { return ""; }
}

function hideElicitation() {
  $("elicitation").classList.add("hidden");
  elicitationState = null;
  elicitationInputs = new Map();
  releaseHeldPrompt("elicitation");
}

// Direct port of composerAction(...) in ComposerAction.swift. Kept as a pure
// function of turn state, composer content, and cancellable background work so
// the two implementations can be
// diffed against each other by eye.
function composerAction(streamingState, hasText, backgroundWork = false) {
  if (streamingState === "idle") {
    return hasText ? "send" : (backgroundWork ? "stop" : "hidden");
  }
  return hasText ? "queue" : "stop";
}

// Mirrors ACPSession.visibleQueueCount: the in-flight .sending head gets its
// own bubble but is not part of the "still waiting" count.
function queueBadgeCount() {
  return queueItems.filter(i => i.status !== "sending").length + shownSends(false).length;
}

function renderDriveBar(streamingState) {
  refreshVisualCards();   // runs on every snapshot and delta, so ownership changes reach the answer controls
  // Keep the whole bar hidden until the first snapshot tells us the real
  // canDrive — otherwise the take-over banner flashes while opening a session
  // we actually own, and an empty bar strip shows before any state arrives.
  const known = !!currentSession && canDriveKnown;
  $("drivebar").classList.toggle("hidden", !known);
  if (!known) return;
  // The composer is always available — typing/acting as a non-writer
  // auto-takes the wheel (ensureWriter). The take-over PILL only appears when
  // we don't hold the lease, as a no-typing way to grab it.
  $("composer").classList.remove("hidden");
  $("takeover").classList.toggle("hidden", canDrive);
  // A turn is interruptible in every non-idle state — including while it's
  // blocked on a permission/question prompt — mirroring the native composer
  // (composerAction returns .stop for sending/streaming/awaiting*). Without
  // the awaiting states, dismissing a prompt sheet would strand the user on
  // Send with no way to cancel the running turn.
  lastStreamingState = streamingState;
  if (currentSession) setDetailSubtitle(currentSession);
  // Lets the stylesheet animate only the live turn's newest "Thinking…" pips.
  $("messages").classList.toggle("is-streaming", streamingState !== "idle");
  const hasText = !!$("prompt").value.trim() || pendingAttachments.length > 0;
  const action = composerAction(streamingState, hasText, hasCancellableBackgroundWork);
  $("send").classList.toggle("hidden", action !== "send");
  $("queue-capsule").classList.toggle("hidden", action !== "queue");
  $("stop").classList.toggle("hidden", action !== "stop");
  renderQueueBadges();
}

function renderQueueBadges() {
  const count = queueBadgeCount();
  ["send-badge", "queue-badge"].forEach(badgeId => {
    const badge = $(badgeId);
    badge.textContent = String(count);
    badge.classList.toggle("hidden", count === 0);
  });
}

let stopFallbackTimer = null;
function markStopping(on) {
  stopPending = on;
  const btn = $("stop");
  btn.disabled = on;
  btn.classList.toggle("is-stopping", on);
  if (stopFallbackTimer) { clearTimeout(stopFallbackTimer); stopFallbackTimer = null; }
  // If the cancel RPC fails and the turn keeps streaming, re-enable Stop so
  // the user can retry instead of being stranded on a dead button.
  if (on) stopFallbackTimer = setTimeout(() => markStopping(false), 15000);
}

function syncStreamingState(streamingState) {
  if (streamingState === "idle" && stopPending) markStopping(false);
  renderDriveBar(streamingState);
  noteStreamingStateForChanges(streamingState);
  if (prState.shepherdLoaded && !prState.shepherd) renderPullRequestCard();   // Ship waits for the turn to end
}

// takeOver seizes the lease synchronously server-side and messages are ordered,
// so a follow-up action sent right after lands as the writer.
function ensureWriter() {
  if (!canDrive && currentSession) send({ type: "takeOver", sessionId: currentSession });
}

function autoGrowPrompt() {
  const ta = $("prompt");
  ta.style.height = "auto";                          // shrink back before measuring
  ta.style.height = Math.min(ta.scrollHeight, window.innerHeight * 0.4) + "px";
}
function submitPrompt(intent) {
  const ta = $("prompt");
  const text = ta.value.trim();
  if (!currentSession) return;
  if (!text && pendingAttachments.length === 0) return;   // nothing to send
  const question = supportsSideQuestions() ? btwQuestion(text) : null;
  if (question !== null) return askSideQuestion(question);
  ensureWriter();                                    // grab the wheel first; ordered before the prompt
  const mentions = liveMentions(text);
  const message = {
    type: "sendPrompt",
    sessionId: currentSession,
    text,
    attachments: pendingAttachments,
    intent: intent || "auto",
  };
  if (mentions.length) message.mentions = mentions;
  send(message);
  noteSent(text, pendingAttachments);
  lastSentText = text;                               // keep until the server accepts (or rejects) it
  lastSentAttachments = pendingAttachments;          // ditto for the staged images
  lastSentMentions = mentions;
  ta.value = "";
  clearAttachments();
  autoGrowPrompt();                                  // collapse back to one row
  renderDriveBar(lastStreamingState);
}

// Prompts sent to the open session that the host hasn't shown yet, drawn dimmed at once so a send
// doesn't seem to lag: a user row at the transcript's tail when the session was idle, a queue row when
// it was busy, since the host queues it. { id, sessionId, text, attachments, rowFloor, priorQueue,
// inTranscript, stale }
let unsettledSends = [];

function noteSent(text, attachments) {
  let rowFloor = transcriptMeta ? transcriptMeta.totalCount : 0;
  for (const m of messages.values()) if (m.index >= rowFloor) rowFloor = m.index + 1;
  unsettledSends.push({ id: newUUID(), sessionId: currentSession, text, attachments, rowFloor,
                        priorQueue: new Set(queueItems.map(i => i.id)), inTranscript: lastStreamingState === "idle", stale: false });
  renderPendingSends();
  renderQueue();
  const box = $("messages");
  requestAnimationFrame(() => { box.scrollTop = box.scrollHeight; });
}

// Drops each send the host now shows in a user row or queue item added since it was sent; a user row
// appends attachment labels after the text.
function settleSends(rows) {
  const before = unsettledSends.length;
  unsettledSends = unsettledSends.filter(s => s.sessionId === currentSession && !(
    rows.some(m => m.kind === "user" && m.index >= s.rowFloor && (m.text || "").startsWith(s.text))
    || queueItems.some(i => !s.priorQueue.has(i.id) && (i.text || "") === s.text && (i.imageCount || 0) === s.attachments.length)));
  renderPendingSends();
  // A settled busy send (a steer) drops its "Sending…" queue row too.
  if (unsettledSends.length !== before) renderQueue();
}

// A send from before a dropped link stops drawing: the fresh snapshot shows it if the host got it.
// It still settles, and a refusal still restores it.
function staleSends() { unsettledSends.forEach(s => { s.stale = true; }); }

function shownSends(inTranscript) {
  return unsettledSends.filter(s => s.sessionId === currentSession && !s.stale && s.inTranscript === inTranscript);
}

function renderPendingSends() {
  const box = $("messages");
  box.querySelectorAll(".is-pending-send").forEach(n => n.remove());
  for (const s of shownSends(true)) {
    const node = el("div", "msg md m-user is-pending-send");
    node.innerHTML = md(s.text);
    if (s.attachments.length) {
      const strip = el("div", "user-images");
      for (const a of s.attachments) {
        const frame = el("span", "user-image-frame is-loaded");
        const thumbnail = document.createElement("img");
        thumbnail.className = "user-image";
        thumbnail.alt = a.name || "Image";
        thumbnail.src = "data:" + a.mimeType + ";base64," + a.dataBase64;
        frame.append(thumbnail);
        strip.append(frame);
      }
      node.append(strip);
    }
    node.dataset.index = "Infinity";   // stays below every host row insertMessage places
    box.append(node);
  }
}

// Queue rows for sends the host hasn't listed yet: nothing to act on until it does.
function appendPendingQueueRows(box) {
  for (const s of shownSends(false)) {
    const row = el("div", "queued-row");
    const stack = el("div", "queued-stack");
    stack.appendChild(el("div", "queued-status", "Sending…"));
    const bubble = el("div", "queued-bubble is-pending-send");
    if (s.attachments.length) bubble.appendChild(el("span", "queued-images", "🖼 ×" + s.attachments.length));
    bubble.appendChild(document.createTextNode(s.text));
    stack.appendChild(bubble);
    row.appendChild(stack);
    box.appendChild(row);
    box.classList.remove("hidden");
  }
}

function sendPrompt() { submitPrompt("auto"); }

// The server dropped our prompt (lease went stale, materialize failed, etc.).
// Put the text AND staged images back so the message isn't silently lost — but
// only if the user hasn't started composing a new one.
function restoreRejectedPrompt() {
  const rejected = unsettledSends.findIndex(s => s.sessionId === currentSession);
  // A send to a busy session draws in the queue tray, which no queueState is coming to redraw.
  if (rejected >= 0) { unsettledSends.splice(rejected, 1); renderPendingSends(); renderQueue(); }
  const ta = $("prompt");
  // Only restore if the user hasn't started a new message — no new text AND no
  // newly-staged images — otherwise we'd splice the failed prompt's content
  // into their new draft.
  const composingNew = !!ta.value || pendingAttachments.length > 0;
  if (!composingNew) {
    if (lastSentText) { ta.value = lastSentText; autoGrowPrompt(); }
    if (lastSentAttachments.length) { pendingAttachments = lastSentAttachments.slice(); renderChips(); }
    pendingMentions = lastSentMentions.slice();
  }
  lastSentText = null;
  lastSentAttachments = [];
  lastSentMentions = [];
  // renderChips() above only runs when there were attachments — a text-only
  // restore would otherwise leave the composer action (Send/Queue/hidden)
  // stale at "hidden" from the submit that just got rejected, stranding the
  // restored text with no way to send it.
  renderDriveBar(lastStreamingState);
}

// --- Session config sheet (⚙) + attachments (📎) ---
// Show/hide the 📎 button and rebuild the config sheet from the latest
// sessionConfig. Called on every sessionConfig and when entering/leaving a
// session so affordances reflect the open session (or nothing).
function renderConfigAffordances() {
  const cfg = sessionConfig;
  $("attach").classList.toggle("hidden", !(cfg && cfg.acceptsImages));
  // Why the host's agent cannot run (setup, sign-in, spawn failure).
  const issue = cfg && cfg.agentIssue;
  $("agent-issue").textContent = issue ? issue.message : "";
  $("agent-issue").classList.toggle("hidden", !issue);
  if (issue && offersAdapterInstall(issue)) $("agent-issue").append(" ", adapterInstallButton(issue));
  renderConfigSheet();
  renderComposerChips();
  renderUsage();
  renderSlash();
  renderQueue();
}

// A missing adapter Alas manages, on a host that installs it, as the phone offers.
// ponytail: mirrors ACPManagedAdapterDescriptor's agents; a new managed agent shows no Install until added here.
let adapterInstallRequested = null;   // "<sessionId>\n<issue message>" while that install runs

function offersAdapterInstall(issue) {
  const session = listedSessions.get(currentSession);
  // Not for a session a gateway relays (`serverId`): the host relays the request only to a
  // peer that serves it, and hello doesn't say which peers do, so the click could be dropped.
  return issue.kind === "needsSetup" && !!session && !session.serverId
    && ["claude", "codex", "pi"].includes(session.agentId)
    && activeCapabilities().includes("peerAdapterInstall.v1");
}

function adapterInstallButton(issue) {
  const key = currentSession + "\n" + issue.message;
  const installing = adapterInstallRequested === key;
  const button = el("button", "change-action", installing ? "Installing…" : "Install");
  button.type = "button";
  // A send while reconnecting is dropped; marking it would leave "Installing…" for good.
  const online = () => (links.activeLink() || {}).state === "online";
  button.disabled = installing || !online();
  button.onclick = () => {
    if (!online()) return;
    adapterInstallRequested = key;
    send({ type: "installAdapter", sessionId: currentSession });
    renderConfigAffordances();
  };
  return button;
}

// --- Context usage ring (mirrors ACPContextUsageButton) ---
function formatTokens(n) {
  const v = Math.max(0, n);
  if (v >= 1000000) return (v / 1000000).toFixed(1) + "M";
  if (v >= 1000) return (v / 1000).toFixed(1) + "k";
  return String(v);
}

function usageRatio(context) {
  if (!context || context.size <= 0) return 0;
  return Math.min(Math.max(context.used / context.size, 0), 1);
}

function renderUsage() {
  const btn = $("usage");
  const usage = sessionConfig && sessionConfig.usage;
  btn.classList.toggle("hidden", !usage);
  btn.innerHTML = "";
  if (!usage) { hideUsageSheet(); return; }
  if (usage.context) {
    const ratio = usageRatio(usage.context);
    const ring = el("span", "usage-ring");
    ring.style.setProperty("--ratio", String(ratio));
    ring.style.setProperty("--ring-color", ratio >= 0.95 ? "var(--del)" : ratio >= 0.8 ? "var(--mod)" : "var(--accent)");
    btn.appendChild(ring);
    btn.setAttribute("aria-label", "Context window: " + Math.round(ratio * 100) + "% in use");
  } else {
    btn.appendChild(el("span", "usage-icon", "▤"));
    btn.setAttribute("aria-label", "Token usage");
  }
  renderUsageDetails(usage);
}

function renderUsageDetails(usage) {
  const box = $("usage-details");
  box.innerHTML = "";
  if (usage.modelName) box.appendChild(el("p", "sheet-label", usage.modelName));
  const row = (label, value) => {
    const r = el("div", "usage-row");
    r.append(el("span", "", label), el("span", "", value));
    box.appendChild(r);
  };
  if (usage.context) {
    const ratio = usageRatio(usage.context);
    row("Context", formatTokens(usage.context.used) + " / " + formatTokens(usage.context.size)
      + " (" + Math.round(ratio * 100) + "%)");
    if (typeof usage.context.costAmount === "number" && usage.context.costCurrency) {
      const symbol = usage.context.costCurrency === "USD" ? "$" : usage.context.costCurrency + " ";
      row("Cost", symbol + usage.context.costAmount.toFixed(3));
    }
  }
  const section = (title, rows) => {
    if (!rows || rows.length === 0) return;
    box.appendChild(el("p", "usage-section", title));
    rows.forEach(r => row(r.label, formatTokens(r.tokens)));
  };
  section("Last turn", usage.lastTurn);
  section("Cumulative", usage.cumulative);
}

// Summarize Session, which the Mac's on-device model writes: the goal, what's done, what blocks, what's next.
let recapRequest = 0;
async function showRecapSheet() {
  const sessionId = currentSession;
  if (!sessionId) return;
  const request = ++recapRequest;
  const body = $("recap-body");
  body.replaceChildren(el("p", "recap-note", "Summarizing…"));
  $("recap-sheet").classList.remove("hidden");
  const summary = listedSessions.get(sessionId);
  // A session a gateway relays runs on another machine, which this one can't summarize.
  const result = summary && summary.serverId
    ? { failure: { error: { failed: { message: "This session runs on another machine." } } } }
    : await hostRequest({ sessionRecap: { sessionID: sessionId } }, 120000);
  if (request !== recapRequest) return;
  const recap = result && result.sessionRecap && result.sessionRecap.recap;
  if (!recap) return body.replaceChildren(el("p", "sheet-error", hostFailure(result) || "Alas could not summarize this session."));
  body.innerHTML = "";
  const section = (title, items) => {
    if (!items.length) return;
    body.append(el("p", "sheet-label", title));
    const list = el("ul", "recap-list");
    for (const item of items) list.append(el("li", "", item));
    body.append(list);
  };
  section("Goal", recap.goal ? [recap.goal] : []);
  section("Done", recap.completed || []);
  section("Blockers", recap.blockers || []);
  section("Next", recap.nextAction ? [recap.nextAction] : []);
  if (recap.isPartial) body.append(el("p", "recap-note", "Written from the latest turns only."));
}
function hideRecapSheet() { recapRequest += 1; $("recap-sheet").classList.add("hidden"); }

// --- /btw side questions, as the phone asks them ---
// The host forks the session into a hidden, read-only side session; its answer streams into a sheet.
// Close deletes the side session; Keep makes it a regular session and opens it.
const BTW_COMMAND = { command: "/btw", hint: "question", description: "Ask a side question without interrupting" };
let sideQuestion = null;   // { parent, question, requestId, sideSessionId, answerStart, rows, meta, error, keeping }

function supportsSideQuestions() { return activeCapabilities().includes("peerSideQuestion.v1"); }

// The question of a `/btw` draft, as the Mac reads it; null for any other text. "" is still a /btw.
function btwQuestion(text) {
  const trimmed = text.trim();
  if (!trimmed.startsWith("/btw") || (trimmed.length > 4 && !/\s/.test(trimmed[4]))) return null;
  return trimmed.slice(4).trim();
}

// The host names the question by this id, which must parse as a UUID; randomUUID needs a secure context.
function newUUID() {
  if (crypto.randomUUID) return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16));
  b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80;
  const h = [...b].map(x => x.toString(16).padStart(2, "0")).join("");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

function askSideQuestion(question) {
  const fail = (error) => { sideQuestion = { parent: currentSession, question: "Side question", error }; renderSideSheet(); };
  if (!question) return fail("Type a question after /btw.");
  if (pendingAttachments.length) return fail("/btw doesn't support attachments yet. Remove them to ask a side question.");
  if ((links.activeLink() || {}).state !== "online") return fail("Your question wasn't sent: the host is offline.");
  ensureWriter();
  sideQuestion = { parent: currentSession, question, requestId: newUUID(), sideSessionId: null, rows: new Map(), meta: null, error: "", keeping: false };
  send({ type: "askSideQuestion", sessionId: currentSession, text: question, requestId: sideQuestion.requestId });
  const ta = $("prompt");
  ta.value = "";
  autoGrowPrompt();
  renderSlash();
  renderDriveBar(lastStreamingState);
  ta.blur();   // the answer opens in a sheet the keyboard would cover
  renderSideSheet();
}

// Each reply echoes the question's id, so one meant for an earlier question never lands on this one.
function applySideQuestionReply(msg) {
  const q = sideQuestion;
  if (!q || msg.sessionId !== q.parent || msg.requestId !== q.requestId) return;
  if (msg.type === "sideQuestionStarted") {
    if (q.error) return;
    q.sideSessionId = msg.sideSessionId;
    q.answerStart = typeof msg.answerStart === "number" ? msg.answerStart : null;
    send({ type: "subscribe", sessionId: q.sideSessionId });
  } else if (msg.type === "sideQuestionKept") {
    if (msg.sideSessionId !== q.sideSessionId) return;
    send({ type: "unsubscribe", sessionId: q.sideSessionId });
    sideQuestion = null;
    $("side-sheet").classList.add("hidden");
    openSession(msg.sideSessionId);   // the host listed it first
    return;
  } else {
    q.keeping = false;
    q.error = msg.message || "Couldn't ask the side question.";
  }
  renderSideSheet();
}

// The side session's transcript; true when `msg` was for it.
function applySideTranscript(msg) {
  const q = sideQuestion;
  if (!q || !q.sideSessionId || msg.sessionId !== q.sideSessionId) return false;
  if (msg.type === "transcriptSnapshot") {
    q.rows = new Map(msg.messages.map(m => [m.stableId, m]));
  } else {
    // A missed delta means the view diverged: start over from a snapshot.
    if (!q.meta || msg.epoch !== q.meta.epoch || msg.revision !== q.meta.revision + 1) {
      send({ type: "subscribe", sessionId: q.sideSessionId });
      return true;
    }
    msg.upserts.forEach(m => q.rows.set(m.stableId, m));
  }
  q.meta = { epoch: msg.epoch, revision: msg.revision, streaming: msg.streamingState };
  renderSideSheet();
  return true;
}

// The Mac replaced or closed the question, deleting its side session.
function sideSessionClosed(id) {
  if (!sideQuestion || id !== sideQuestion.sideSessionId) return;
  sideQuestion.error = "The side question was replaced or closed.";
  renderSideSheet();
}

function sideQuestionDisconnected() {
  const q = sideQuestion;
  if (!q) return;
  q.keeping = false;
  // A lost start never arrives: say so rather than staying on "Asking…".
  if (!q.sideSessionId && !q.error) q.error = "The host disconnected before answering. Close and ask again.";
  if (q.sideSessionId) q.meta = null;   // the resubscribe on reconnect sends a fresh snapshot
  renderSideSheet();
}

function renderSideSheet() {
  const q = sideQuestion;
  if (!q) return;
  $("side-title").textContent = q.question;
  const body = $("side-body");
  const atBottom = body.scrollTop + body.clientHeight >= body.scrollHeight - 40, scrolled = body.scrollTop;
  // Rebuilt on every update: cards the user opened stay open, by their row's id.
  const open = new Set([...body.querySelectorAll(".m-collapsible.is-open")].map(card => card.dataset.sid));
  body.innerHTML = "";
  if (q.error) body.append(el("p", "sheet-error", q.error));
  else {
    // The fork copies the session's history ahead of the question, and its agent may say
    // something as it attaches: the rows below the host's answerStart. The question is the title.
    const sorted = [...q.rows.values()].sort((a, b) => a.index - b.index);
    let start = q.answerStart;
    if (start == null) {
      // Older hosts send no count. They submit the question before answering sideQuestionStarted, so
      // the answer follows the last user row asking it, kept once seen: a later snapshot holds only
      // the newest rows, which a long answer can push it out of.
      const asked = sorted.findLast(m => m.kind === "user" && (m.text || "").trim() === q.question);
      if (asked) q.askedIndex = asked.index;
      start = q.askedIndex == null ? null : q.askedIndex + 1;
    }
    const rows = start == null ? [] : sorted.filter(m => m.index >= start && !m.isHidden && m.kind !== "user");
    for (const m of rows) {
      if (m.kind === "agent") { const node = el("div", "msg md m-agent"); setMarkdown(node, m.text); body.append(node); }
      else if (m.kind === "thought" || m.kind === "toolCall") {
        const card = m.kind === "thought" ? thoughtCard(m.text || "") : toolCard(jparse(m.json) || {});
        card.dataset.sid = m.stableId;
        if (open.has(m.stableId)) setCardOpen(card, true);
        body.append(card);
      }
      else if (m.text) body.append(el("div", "msg m-systemNotice", m.text));
    }
    if (!rows.length || (q.meta && q.meta.streaming && q.meta.streaming !== "idle" && !rows.some(m => m.kind === "agent"))) {
      body.append(el("p", "recap-note", q.sideSessionId ? "Answering…" : "Asking…"));
    }
    loadTranscriptImages(body, q.sideSessionId);
  }
  const keep = $("side-keep");
  keep.classList.toggle("hidden", !q.requestId);
  keep.disabled = !q.sideSessionId || !!q.error || q.keeping;
  keep.textContent = q.keeping ? "Keeping…" : "Keep";
  $("side-sheet").classList.remove("hidden");
  body.scrollTop = atBottom ? body.scrollHeight : scrolled;
}

function keepSideQuestion() {
  const q = sideQuestion;
  if (!q || !q.sideSessionId || q.error || q.keeping) return;
  ensureWriter();
  q.keeping = true;
  send({ type: "keepSideQuestion", sessionId: q.parent, requestId: q.requestId, sideSessionId: q.sideSessionId });
  renderSideSheet();
}

// Closing deletes the side session, as on the Mac; naming the question leaves a newer one alone.
function closeSideQuestion() {
  const q = sideQuestion;
  sideQuestion = null;
  $("side-sheet").classList.add("hidden");
  if (!q || !q.requestId) return;
  if (q.sideSessionId) for (const kind of ["permission", "question", "plan", "elicitation"]) promptResolved(kind, q.sideSessionId);
  if (q.sideSessionId) send({ type: "unsubscribe", sessionId: q.sideSessionId });
  send({ type: "dismissSideQuestion", sessionId: q.parent, requestId: q.requestId });
}

function showUsageSheet() { $("usage-sheet").classList.remove("hidden"); }
function hideUsageSheet() { $("usage-sheet").classList.add("hidden"); }

// --- Slash command picker (mirrors ACPSlashPickerModel) ---
// The `/word` the caret is typing: the slash starts the text or follows
// whitespace, and only command characters sit between it and the caret.
function slashToken(text, caret) {
  for (let i = caret; i > 0; i--) {
    const ch = text[i - 1];
    if (ch === "/") {
      const prev = i - 1 === 0 ? " " : text[i - 2];
      if (prev !== " " && prev !== "\n" && prev !== "\t") return null;
      return { start: i - 1, query: text.slice(i, caret) };
    }
    if (!/[A-Za-z0-9_:$-]/.test(ch)) return null;
  }
  return null;
}

// Exact > prefix > contains > subsequence, shorter names first; an empty
// query keeps the host's order. Duplicates keep their first occurrence.
function filterSlashCommands(commands, query) {
  const seen = new Set();
  const unique = commands.filter(c => !seen.has(c.command) && seen.add(c.command));
  const q = query.toLowerCase();
  if (!q) return unique;
  const isSubsequence = (name) => {
    let qi = 0;
    for (const ch of name) { if (qi < q.length && ch === q[qi]) qi++; }
    return qi === q.length;
  };
  const scored = [];
  unique.forEach(c => {
    const name = (c.command.startsWith("/") ? c.command.slice(1) : c.command).toLowerCase();
    let score = null;
    if (name === q) score = 1000;
    else if (name.startsWith(q)) score = 900 - name.length;
    else if (name.includes(q)) score = 600 - name.length;
    else if (isSubsequence(name)) score = 300 - name.length;
    if (score !== null) scored.push([c, score]);
  });
  scored.sort((a, b) => b[1] - a[1]);
  return scored.map(pair => pair[0]);
}

let slashState = null;   // { start, items, selected } while the picker is open

function renderSlash() {
  const box = $("slash");
  const ta = $("prompt");
  // Alas answers /btw before the agent could see it, so the agent's own is hidden.
  const agent = (sessionConfig && sessionConfig.availableCommands) || [];
  const commands = supportsSideQuestions()
    ? [BTW_COMMAND, ...agent.filter(c => c.command !== "/btw" && c.command !== "btw")] : agent;
  const token = commands.length > 0 && ta.selectionStart === ta.selectionEnd
    ? slashToken(ta.value, ta.selectionStart) : null;
  const items = token ? filterSlashCommands(commands, token.query) : [];
  if (items.length === 0) {
    slashState = null;
    box.classList.add("hidden");
    box.innerHTML = "";
    return;
  }
  const keep = slashState && slashState.start === token.start
    && slashState.query === token.query ? slashState.selected : 0;
  slashState = { start: token.start, query: token.query, items, selected: Math.min(keep, items.length - 1) };
  box.innerHTML = "";
  items.forEach((c, idx) => {
    const row = el("button", "slash-row");
    row.type = "button";
    row.setAttribute("role", "option");
    if (idx === slashState.selected) { row.classList.add("is-selected"); row.setAttribute("aria-selected", "true"); }
    row.appendChild(el("span", "slash-command", c.command));
    if (c.hint) row.appendChild(el("span", "slash-hint", "‹" + c.hint + "›"));
    if (c.description) row.appendChild(el("span", "slash-description", c.description));
    // mousedown, not click: keep the textarea focused so the keyboard stays up.
    row.onmousedown = (e) => { e.preventDefault(); pickSlash(c); };
    box.appendChild(row);
  });
  box.classList.remove("hidden");
  const selected = box.children[slashState.selected];
  if (selected && selected.scrollIntoView) selected.scrollIntoView({ block: "nearest" });
}

function pickSlash(command) {
  if (!slashState) return;
  const ta = $("prompt");
  const caret = ta.selectionStart;
  const replacement = command.command + " ";
  ta.value = ta.value.slice(0, slashState.start) + replacement + ta.value.slice(caret);
  const next = slashState.start + replacement.length;
  ta.setSelectionRange(next, next);
  ta.focus();
  autoGrowPrompt();
  renderSlash();
  renderDriveBar(lastStreamingState);
}

// Arrow keys move, Enter/Tab accept, Escape closes. True when consumed.
function handleSlashKey(e) {
  if (!slashState) return false;
  const n = slashState.items.length;
  if (e.key === "ArrowUp") slashState.selected = (slashState.selected - 1 + n) % n;
  else if (e.key === "ArrowDown") slashState.selected = (slashState.selected + 1) % n;
  else if ((e.key === "Enter" || e.key === "Tab") && !e.shiftKey && !e.metaKey && !e.ctrlKey) {
    e.preventDefault();
    pickSlash(slashState.items[slashState.selected]);
    return true;
  } else if (e.key === "Escape") {
    e.preventDefault();
    slashState = null;
    $("slash").classList.add("hidden");
    return true;
  } else return false;
  e.preventDefault();
  renderSlash();   // the token is unchanged, so the new selection is kept
  return true;
}

// --- @ mention picker (host-ranked, see RemoteMentions.swift) ---
// The `@word` the caret is typing: the @ starts the text or follows
// whitespace, and no whitespace sits between it and the caret.
function mentionToken(text, caret) {
  for (let i = caret; i > 0; i--) {
    const ch = text[i - 1];
    if (ch === "@") {
      const prev = i - 1 === 0 ? " " : text[i - 2];
      if (!/\s/.test(prev)) return null;
      return { start: i - 1, query: text.slice(i, caret) };
    }
    if (/\s/.test(ch)) return null;
  }
  return null;
}

// Mirrors NativePeerComposerState.liveMentions: a mention stays while its
// `@name` is a whole token. Each marker counts once; longer names claim
// first, and mentions sharing a name take markers in pick order.
function liveMentions(text) {
  const markerRanges = (name) => {
    const marker = "@" + name;
    const ranges = [];
    for (let i = text.indexOf(marker); i !== -1; i = text.indexOf(marker, i + marker.length)) {
      const end = i + marker.length;
      const starts = i === 0 || /\s/.test(text[i - 1]);
      // Trailing punctuation may sit between the marker and the token's end.
      const ends = /^[.,;:!?)\]}"']*(\s|$)/.test(text.slice(end));
      if (starts && ends) ranges.push([i, end]);
    }
    return ranges;
  };
  const order = pendingMentions.map((_, i) => i)
    .sort((a, b) => (pendingMentions[b].name.length - pendingMentions[a].name.length) || a - b);
  const claimed = [];
  const live = new Set();
  order.forEach(i => {
    const free = markerRanges(pendingMentions[i].name)
      .find(([s, e]) => !claimed.some(([cs, ce]) => s < ce && cs < e));
    if (free) { claimed.push(free); live.add(i); }
  });
  return pendingMentions.filter((_, i) => live.has(i))
    .map(m => ({ kind: m.kind, value: m.value, name: m.name }));
}

let mentionState = null;   // { start, query, items, selected } while an @ token is typed
let mentionTimer = null;
// The phone's scopes, by mention kind; Symbols only where the host lists symbols. Agents show under All.
const MENTION_SCOPES = [["all", "All"], ["file", "Files"], ["symbol", "Symbols"], ["session", "Sessions"]];
let mentionScope = "all";

function mentionScopes() {
  const symbols = activeCapabilities().includes("host.mentions.symbols.v1");
  return MENTION_SCOPES.filter(([kind]) => symbols || kind !== "symbol");
}

function shownMentions() {
  if (!mentionScopes().some(([kind]) => kind === mentionScope)) mentionScope = "all";
  return mentionState.items.filter(m => mentionScope === "all" || m.kind === mentionScope);
}

// Asks the host about the token at the caret, debounced so typing a path
// doesn't send a search per keystroke.
function updateMention() {
  const ta = $("prompt");
  const token = sessionConfig && sessionConfig.supportsMentions && ta.selectionStart === ta.selectionEnd
    ? mentionToken(ta.value, ta.selectionStart) : null;
  if (!token) { closeMention(); return; }
  if (mentionState && mentionState.start === token.start && mentionState.query === token.query) return;
  // Older rows stay up to avoid flicker; `itemsQuery` says which query they answer.
  const keep = mentionState && mentionState.start === token.start;
  // Opening asks at once with the bare query, which refreshes the host's
  // file listing; the typed query follows after the debounce.
  if (!mentionState && currentSession) send({ type: "searchMentions", sessionId: currentSession, query: "" });
  mentionState = { start: token.start, query: token.query, items: keep ? mentionState.items : [],
                   itemsQuery: keep ? mentionState.itemsQuery : null, selected: 0 };
  clearTimeout(mentionTimer);
  mentionTimer = setTimeout(() => {
    if (mentionState && currentSession) send({ type: "searchMentions", sessionId: currentSession, query: mentionState.query });
  }, 120);
  renderMention();
}

function applyMentionCandidates(msg) {
  if (msg.sessionId !== currentSession || !mentionState || msg.query !== mentionState.query) return;
  mentionState.items = msg.candidates || [];
  mentionState.itemsQuery = msg.query;
  mentionState.selected = 0;
  renderMention();
}

function mentionIcon(m) {
  if (m.kind === "session") return "💬";
  if (m.kind === "symbol") return "{ }";
  if (m.kind === "agent") return "👥";
  return m.value.endsWith("/") ? "📁" : "📄";
}

function renderMention() {
  const box = $("mention");
  if (!mentionState || mentionState.items.length === 0) {
    box.classList.add("hidden");
    box.innerHTML = "";
    return;
  }
  box.innerHTML = "";
  const scopes = el("div", "tabs mention-scopes");
  mentionScopes().forEach(([kind, label]) => {
    const tab = el("button", "tab" + (kind === mentionScope ? " is-active" : ""), label);
    tab.type = "button";
    tab.onmousedown = (e) => { e.preventDefault(); mentionScope = kind; mentionState.selected = 0; renderMention(); };
    scopes.appendChild(tab);
  });
  box.appendChild(scopes);
  const shown = shownMentions();
  if (!shown.length) box.appendChild(el("div", "slash-row mention-empty", mentionState.itemsQuery !== mentionState.query ? "Searching…" : "No matches"));
  shown.forEach((m, idx) => {
    const row = el("button", "slash-row");
    row.type = "button";
    row.setAttribute("role", "option");
    if (idx === mentionState.selected) { row.classList.add("is-selected"); row.setAttribute("aria-selected", "true"); }
    row.appendChild(el("span", "mention-icon", mentionIcon(m)));
    row.appendChild(el("span", "slash-command", m.name));
    if (m.detail) row.appendChild(el("span", "slash-description", m.detail));
    // mousedown, not click: keep the textarea focused so the keyboard stays up.
    row.onmousedown = (e) => { e.preventDefault(); pickMention(m); };
    box.appendChild(row);
  });
  box.classList.remove("hidden");
  box.classList.toggle("is-stale", mentionState.itemsQuery !== mentionState.query);
  const selected = box.querySelector(".slash-row.is-selected");
  if (selected && selected.scrollIntoView) selected.scrollIntoView({ block: "nearest" });
}

// Rows answering an older query stay up, dimmed, until the host answers
// this one, and can't be picked meanwhile.
function pickMention(m) {
  if (!mentionState || mentionState.itemsQuery !== mentionState.query) return;
  const ta = $("prompt");
  const caret = ta.selectionStart;
  // Drop picks whose markers are gone (the token being completed aside), so
  // a deleted pick can't claim the new marker.
  pendingMentions = liveMentions(ta.value.slice(0, mentionState.start) + ta.value.slice(caret));
  const isNew = !pendingMentions.some(p => p.kind === m.kind && p.value === m.value);
  // The host refuses a prompt over its cap; say so before the send.
  if (isNew && pendingMentions.length >= MENTION_CAP) {
    closeMention();
    alert("A message can mention at most " + MENTION_CAP + " items.");
    return;
  }
  const replacement = "@" + m.name + " ";
  ta.value = ta.value.slice(0, mentionState.start) + replacement + ta.value.slice(caret);
  const next = mentionState.start + replacement.length;
  ta.setSelectionRange(next, next);
  if (isNew) pendingMentions.push(m);
  closeMention();
  ta.focus();
  autoGrowPrompt();
  renderDriveBar(lastStreamingState);
}

function closeMention() {
  clearTimeout(mentionTimer);
  mentionState = null;
  mentionScope = "all";
  $("mention").classList.add("hidden");
}

// Arrow keys move, Enter/Tab accept, Escape closes. True when consumed.
function handleMentionKey(e) {
  if (!mentionState || mentionState.items.length === 0) return false;
  const shown = shownMentions();
  const n = shown.length;
  // An empty scope still holds Enter/Tab, so the draft isn't sent while the picker is up.
  if (!n && e.key !== "Escape") {
    if ((e.key === "Enter" || e.key === "Tab") && !e.shiftKey && !e.metaKey && !e.ctrlKey) { e.preventDefault(); return true; }
    return false;
  }
  if (e.key === "ArrowUp") mentionState.selected = (mentionState.selected - 1 + n) % n;
  else if (e.key === "ArrowDown") mentionState.selected = (mentionState.selected + 1) % n;
  else if ((e.key === "Enter" || e.key === "Tab") && !e.shiftKey && !e.metaKey && !e.ctrlKey) {
    e.preventDefault();
    pickMention(shown[mentionState.selected]);
    return true;
  } else if (e.key === "Escape") {
    e.preventDefault();
    closeMention();
    return true;
  } else return false;
  e.preventDefault();
  renderMention();
  return true;
}

// Host-normalized chips (newer hosts). Each chip dispatches by its source,
// so a config-backed model goes through setConfigOption, not setModel.
function sendChip(chip, id) {
  ensureWriter();
  if (chip.source === "model") send({ type: "setModel", sessionId: currentSession, modelId: id });
  else if (chip.source === "mode") send({ type: "setMode", sessionId: currentSession, modeId: id });
  else if (chip.source === "config" && chip.configId)
    send({ type: "setConfigOption", sessionId: currentSession, configId: chip.configId, value: id });
}

function renderChipSections(chips) {
  const box = $("cfg-chips");
  box.innerHTML = "";
  const section = (title, chip) => {
    if (!chip || !["model", "mode", "config"].includes(chip.source) || chip.options.length === 0) return;
    box.appendChild(el("p", "sheet-title", title));
    const list = el("div", "");
    chip.options.forEach(opt => {
      const label = opt.id === chip.recommendedId ? `${opt.name} · Recommended` : opt.name;
      const btn = el("button", "option-btn", label);
      if (opt.id === chip.currentId) btn.classList.add("is-selected");
      btn.onclick = () => sendChip(chip, opt.id);
      list.appendChild(btn);
    });
    box.appendChild(list);
  };
  section("Model", chips.model);
  section("Thinking", chips.thinking);
  section("Mode", chips.mode);
  (chips.parameters || []).forEach(p => section(p.label, p.chip));
  (chips.booleans || []).forEach(b => {
    const row = el("label", "cfg-toggle-row");
    row.appendChild(el("span", "", b.name));
    const input = document.createElement("input");
    input.type = "checkbox";
    input.checked = !!b.value;
    input.onchange = () => {
      ensureWriter();
      send({ type: "setConfigOption", sessionId: currentSession, configId: b.id, value: input.checked });
    };
    row.appendChild(input);
    box.appendChild(row);
  });
}

// The Mac composer's model, thinking and mode chips: on the wide layout each is a select under the
// prompt. The ⚙ sheet keeps every option, these the three most changed.
function renderComposerChips() {
  const box = $("composer-chips");
  box.innerHTML = "";
  const cfg = sessionConfig;
  const chip = (label, options, current, choose) => {
    if (!options || options.length < 2) return;
    const select = document.createElement("select");
    select.className = "composer-chip";
    select.setAttribute("aria-label", label);
    select.title = label;
    for (const option of options) select.append(new Option(option.name, option.id, false, option.id === current));
    if (!options.some(option => option.id === current)) select.selectedIndex = -1;
    select.onchange = () => { ensureWriter(); choose(select.value); };
    box.append(select);
  };
  const chips = cfg && cfg.chips;
  if (chips) {
    for (const [label, c] of [["Model", chips.model], ["Thinking", chips.thinking], ["Mode", chips.mode]]) {
      if (c && ["model", "mode", "config"].includes(c.source)) chip(label, c.options, c.currentId, id => sendChip(c, id));
    }
  } else if (cfg) {
    chip("Model", cfg.models, cfg.currentModel, id => send({ type: "setModel", sessionId: currentSession, modelId: id }));
    chip("Mode", cfg.modes, cfg.currentMode, id => send({ type: "setMode", sessionId: currentSession, modeId: id }));
  }
}

function renderConfigSheet() {
  const cfg = sessionConfig;
  const chips = cfg && cfg.chips;
  $("cfg-chips").classList.toggle("hidden", !chips);
  if (chips) {
    $("cfg-model-section").classList.add("hidden");
    $("cfg-mode-section").classList.add("hidden");
    renderChipSections(chips);
  } else {
    const models = (cfg && cfg.models) || [];
    const modes = (cfg && cfg.modes) || [];
    $("cfg-model-section").classList.toggle("hidden", models.length === 0);
    $("cfg-mode-section").classList.toggle("hidden", modes.length === 0);

    const fill = (box, items, current, act) => {
      box.innerHTML = "";
      items.forEach(it => {
        const btn = el("button", "option-btn", it.name);
        if (it.id === current) btn.classList.add("is-selected");
        btn.onclick = () => { ensureWriter(); act(it.id); };
        box.appendChild(btn);
      });
    };
    fill($("cfg-models"), models, cfg && cfg.currentModel, id => send({ type: "setModel", sessionId: currentSession, modelId: id }));
    fill($("cfg-modes"), modes, cfg && cfg.currentMode, id => send({ type: "setMode", sessionId: currentSession, modeId: id }));
  }
  $("cfg-autorun").checked = !!(cfg && cfg.autoRunEnabled);
}

function showConfig() { renderConfigSheet(); $("cfg").classList.remove("hidden"); }
function hideConfig() { $("cfg").classList.add("hidden"); }

function showSteerSheet() { $("steer-sheet").classList.remove("hidden"); }
function hideSteerSheet() { $("steer-sheet").classList.add("hidden"); }

// --- Attachments ---
function b64Bytes(b64) { return Math.floor(b64.length * 3 / 4); }   // decoded size estimate, good enough for the cap
function attachedBytes() { return pendingAttachments.reduce((n, a) => n + b64Bytes(a.dataBase64), 0); }

// Mentions go with the attachments: both are staged for the next prompt.
function clearAttachments() { pendingAttachments = []; pendingMentions = []; closeMention(); renderChips(); }

function renderChips() {
  const box = $("chips");
  box.innerHTML = "";
  pendingAttachments.forEach((a, i) => {
    const chip = el("div", "chip");
    const img = el("img");
    img.src = "data:" + a.mimeType + ";base64," + a.dataBase64;
    img.alt = a.name;
    const x = el("button", "chip-x", "✕");
    x.setAttribute("aria-label", "Remove attachment");
    x.onclick = () => { pendingAttachments.splice(i, 1); renderChips(); };
    chip.append(img, x);
    box.appendChild(chip);
  });
  box.classList.toggle("hidden", pendingAttachments.length === 0);
  // pendingAttachments feeds hasText in composerAction — an image-only message
  // must be able to flip Send/Queue visible without any unrelated event (a
  // keystroke, an incoming delta) happening to call renderDriveBar first.
  renderDriveBar(lastStreamingState);
}

function readAttachment(file) {
  return new Promise((resolve, reject) => {
    const r = new FileReader();
    r.onload = () => {
      const s = String(r.result);
      const comma = s.indexOf(",");                  // strip the "data:<mime>;base64," prefix
      resolve(comma >= 0 ? s.slice(comma + 1) : s);
    };
    r.onerror = () => reject(r.error);
    r.readAsDataURL(file);
  });
}

async function onFilesPicked(files) {
  const generation = composerGeneration;
  for (const file of files) {
    const b64 = await readAttachment(file);
    // The active server changed while this read was in flight — the old
    // session's image must not land in whichever server's composer is
    // open now.
    if (generation !== composerGeneration) return;
    if (attachedBytes() + b64Bytes(b64) > ATTACH_CAP) {
      alert("Attachments can total at most 10 MB.");
      break;
    }
    pendingAttachments.push({ name: file.name, mimeType: file.type, dataBase64: b64 });
    renderChips();
  }
}

$("create-cancel").onclick = hideCreateSheet;
$("create-next").onclick = advanceCreateSheet;
$("create-back").onclick = backCreateSheet;
$("create-new-worktree").onclick = startNewWorktree;
$("retry-branches").onclick = () => worktreeCreation.retryBranches();
$("new-session-sheet").onclick = (e) => { if (e.target.id === "new-session-sheet" && !createState.busy) hideCreateSheet(); };
listen("worktree-search", "input", (e) => {
  createState.filter = e.target.value || "";
  renderCreateSheet();
});
listen("project-select", "change", (e) => worktreeCreation.selectProject(e.target.value));
listen("base-select", "change", (e) => worktreeCreation.setBase(e.target.value));
listen("new-branch", "input", (e) => worktreeCreation.setBranch(e.target.value));
$("config").onclick = showConfig;
$("cfg-close").onclick = hideConfig;
$("cfg").onclick = (e) => { if (e.target.id === "cfg") hideConfig(); };
$("queue-primary").onclick = () => submitPrompt("auto");
$("queue-menu").onclick = showSteerSheet;
$("steer-now").onclick = () => { hideSteerSheet(); submitPrompt("steer"); };
$("steer-stop").onclick = () => { hideSteerSheet(); $("stop").click(); };
$("steer-close").onclick = hideSteerSheet;
$("usage").onclick = showUsageSheet;
$("detail-recap").onclick = showRecapSheet;
$("recap-close").onclick = hideRecapSheet;
$("side-keep").onclick = keepSideQuestion;
$("side-close").onclick = closeSideQuestion;
$("recap-sheet").onclick = (e) => { if (e.target.id === "recap-sheet") hideRecapSheet(); };
$("usage-close").onclick = hideUsageSheet;
$("usage-sheet").onclick = (e) => { if (e.target.id === "usage-sheet") hideUsageSheet(); };
$("steer-sheet").onclick = (e) => { if (e.target.id === "steer-sheet") hideSteerSheet(); };
$("cfg-autorun").onchange = (e) => { ensureWriter(); send({ type: "setAutoRun", sessionId: currentSession, enabled: e.target.checked }); };
$("detail-rename").onclick = () => { if (currentSession) showRenameSheet(currentSession); };
$("rename-submit").onclick = submitRename;
$("detail-more").onclick = showSessionActions;
$("session-actions-close").onclick = () => hideSessionActions();
$("session-actions-sheet").onclick = (e) => { if (e.target.id === "session-actions-sheet") hideSessionActions(); };
listen("session-actions-sheet", "keydown", (e) => { if (e.key === "Escape") { e.preventDefault(); hideSessionActions(); } });
$("rename-cancel").onclick = hideRenameSheet;
$("rename-sheet").onclick = (e) => { if (e.target.id === "rename-sheet") hideRenameSheet(); };
listen("rename-input", "keydown", (e) => {
  if (e.key === "Enter") { e.preventDefault(); submitRename(); }
  if (e.key === "Escape") { e.preventDefault(); hideRenameSheet(); }
});
$("attach").onclick = () => $("file").click();
$("file").onchange = async (e) => {
  const files = Array.from(e.target.files || []);
  $("file").value = "";                              // reset so the same file can be re-picked
  await onFilesPicked(files);
};

const LOAD_OLDER_THRESHOLD_PX = 600;
const OLDER_PAGE_SIZE = 90;

listen("messages", "scroll", () => {
  if (!currentSession || !transcriptMeta || olderFetchInFlight) return;
  if (transcriptMeta.firstIndex <= 0) return;
  if ($("messages").scrollTop > LOAD_OLDER_THRESHOLD_PX) return;
  olderFetchInFlight = true;
  showLoadingRow();
  send({ type: "fetchOlder", sessionId: currentSession, beforeIndex: transcriptMeta.firstIndex, limit: OLDER_PAGE_SIZE });
});

function showLoadingRow() {
  if ($("messages").querySelector(".load-older")) return;
  const row = el("div", "load-older", "Loading earlier messages…");
  row.dataset.index = "-1";
  $("messages").prepend(row);
}
function removeLoadingRow() {
  const row = $("messages").querySelector(".load-older");
  if (row) row.remove();
}

$("takeover").onclick = takeOver;
$("send").onclick = sendPrompt;
$("stop").onclick = () => {
  if (!currentSession) return;
  send({ type: "stop", sessionId: currentSession });   // stop is leaseless — no lease takeover first
  markStopping(true);
};
listen("prompt", "input", () => { autoGrowPrompt(); renderSlash(); updateMention(); renderDriveBar(lastStreamingState); });
listen("prompt", "keydown", (e) => {
  if (handleMentionKey(e) || handleSlashKey(e)) return;
  if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); sendPrompt(); }
});
listen("prompt", "click", () => { renderSlash(); updateMention(); });
listen("prompt", "keyup", (e) => {
  if (e.key === "ArrowLeft" || e.key === "ArrowRight" || e.key === "Home" || e.key === "End") { renderSlash(); updateMention(); }
});
listen("prompt", "blur", () => { slashState = null; $("slash").classList.add("hidden"); closeMention(); });

$("question-submit").onclick = submitQuestion;
// Explicit Close + backdrop tap — a sheet can always be dismissed, and a closed
// question stays closed even if the server keeps re-sending it.
$("question-close").onclick = dismissQuestion;
$("plan-reason").oninput = updatePlanRejectState;
$("plan-accept").onclick = acceptPlan;
$("plan-reject").onclick = rejectPlan;
$("plan-close").onclick = hidePlan;
$("perm-close").onclick = hidePermission;
$("elicitation-submit").onclick = submitElicitation;
$("elicitation-decline").onclick = () => resolveElicitation("decline");
$("elicitation-cancel").onclick = () => resolveElicitation("cancel");
$("question").onclick = (e) => { if (e.target.id === "question") dismissQuestion(); };
$("permission").onclick = (e) => { if (e.target.id === "permission") hidePermission(); };
$("plan").onclick = (e) => { if (e.target.id === "plan") hidePlan(); };
$("elicitation").onclick = (e) => { if (e.target.id === "elicitation") resolveElicitation("cancel"); };

$("back").onclick = () => {
  if (detailStack.length > 0) { closeDetailLevel(); return; }
  showSessions();
};
$("gate-retry").onclick = retryConnection;

// iOS overlays the keyboard without shrinking the layout viewport, so a
// 100dvh shell ends up taller than the visible area when the field is focused.
// Drive the shell height from the *visual* viewport (which does shrink for the
// keyboard) and keep the transcript pinned to the bottom as it resizes.
const vp = window.visualViewport;
if (vp) {
  let isTrackingViewport = false;
  const syncViewport = () => {
    // Pin the fixed shell to the visual viewport's box: height shrinks for the
    // keyboard, and top follows offsetTop so the shell doesn't slide off-screen
    // when iOS scrolls the page to reveal the focused field.
    document.body.style.height = vp.height + "px";
    document.body.style.top = vp.offsetTop + "px";
    const box = $("messages");
    if (box) box.scrollTop = box.scrollHeight;
  };
  const beginViewportTracking = () => {
    if (isTrackingViewport) return;
    isTrackingViewport = true;
    vp.addEventListener("resize", syncViewport);
    vp.addEventListener("scroll", syncViewport);
  };
  // Safari can report a transiently short visual viewport while its browser
  // chrome settles on initial load. Only take over the CSS viewport when an
  // input can open the keyboard.
  document.addEventListener("focusin", (event) => {
    if (event.target.matches("input, textarea, select")) beginViewportTracking();
  });
}

document.addEventListener("visibilitychange", () => links.setVisible(document.visibilityState === "visible"));

// Retained across a transient pairing failure so retryConnection() can
// repeat the exact same first-time pairing attempt — the URL's own copy of
// this is already stripped by the time the failure shows a retry button.
let pendingFirstPairing = null;

function attemptFirstPairing(input) {
  pendingFirstPairing = input;
  setStatus("Pairing…", "connecting");
  showConnectingGate();
  pairAndAdd(input, { activate: true }).then(() => {
    pendingFirstPairing = null;
  }).catch((err) => {
    clearEscalation();
    // An already-paired device (adding a second Mac, or re-scanning a
    // code) must never get stranded on this scan's failure gate — the
    // existing, working session is right there. A genuinely first-time
    // scan has nothing to fall back to, so it keeps the retry/expired
    // gates instead. pendingFirstPairing stays set here rather than being
    // cleared immediately: if the fallback Mac is *also* unreachable,
    // onActiveClose()'s own "Try again" must retry the originally scanned
    // Mac, not silently keep hammering the fallback instead. It's cleared
    // once onActiveOpen() fires — any successful active connection makes a
    // stale scan-retry intent moot.
    if (hub.activeId) {
      // Preserve the scan for a transient ("net") failure, so a later
      // outage on the fallback Mac retries the originally scanned Mac
      // rather than hammering the fallback (see the comment above) — and
      // ALSO for an "expired"/"origin" failure pair() never actually
      // CONFIRMED with an authoritative lan/tailnet origin (err.confirmed
      // unset): e.g. a stale custom host's 401 becoming the reported
      // reason only because every authoritative address then failed for
      // some other cause (network, timeout) is no more trustworthy than a
      // plain net failure. Only a CONFIRMED terminal failure can never
      // succeed by retrying, so only that one is cleared immediately,
      // exactly as the non-fallback path below already does for a
      // (necessarily confirmed, since nothing else fell back) terminal
      // failure.
      if (err && err.reason !== "net" && err.confirmed) pendingFirstPairing = null;
      switchServer(hub.activeId);
      return;
    }
    if (err && err.reason === "net") { showUnreachableGate(); return; }
    pendingFirstPairing = null;
    showGate("Pairing link expired", pairingErrorMessage(err), false);
  });
}

function boot() {
  for (const server of hub.servers) links.add(server);
  const fromLink = RemoteHubRegistry.parsePairingLink(location.href);
  if (fromLink) {
    // A freshly-scanned QR always (re)pairs, REPLACING any stored token for
    // that Mac — a phone holding a stale/rejected token recovers by scanning
    // a new code. Strip the code from the URL (history + referrer) first.
    history.replaceState({}, "", "/");
    attemptFirstPairing(fromLink);
    return;
  }
  if (!hub.activeId) { showPairGate(); return; }
  switchServer(hub.activeId);
}
boot();
