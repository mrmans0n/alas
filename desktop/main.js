// Alas Lite, for Linux desktops: a window on the web client an alas-host serves.
// The page is the same one a browser gets; this shell adds what a browser tab
// can't: its own window and launcher entry, native menus, a context menu with
// spelling suggestions, links in the default browser, notifications from a
// plain-http LAN host, and a remembered window size.
const { app, BrowserWindow, Menu, clipboard, ipcMain, screen, session, shell } = require("electron");
const { spawn } = require("child_process");
const fs = require("fs");
const path = require("path");
const { isLoopback, parseTarget } = require("./target");

const DEFAULT_ORIGIN = "http://127.0.0.1:8765";
const DOCS_URL = "https://github.com/mrmans0n/alas/blob/main/docs/headless-host.md#on-a-linux-desktop";
const ISSUES_URL = "https://github.com/mrmans0n/alas/issues";
const ALLOWED_PERMISSIONS = new Set(["notifications", "clipboard-sanitized-write", "fullscreen"]);

// Its own folder: on a Mac "Alas" belongs to the app, and on Linux the host
// keeps its data under a folder of that name too.
app.setPath("userData", path.join(app.getPath("appData"), "alas-lite"));
const configPath = path.join(app.getPath("userData"), "config.json");
let config = {};
try { config = JSON.parse(fs.readFileSync(configPath, "utf8")); } catch (_) { /* first launch */ }
const saveConfig = () => fs.writeFileSync(configPath, JSON.stringify(config, null, 2));

const targetFromArgs = argv => argv.filter(arg => /^https?:\/\//i.test(arg)).map(parseTarget).find(Boolean) || null;

// Notifications and the offline cache need a secure context, which a
// plain-http LAN or tailnet address isn't. Chromium can treat one named origin
// as secure, but only from the command line, so a new such origin relaunches.
const needsSecureSwitch = origin => origin.startsWith("http:") && !isLoopback(origin);

const launchTarget = targetFromArgs(process.argv);
const startOrigin = launchTarget?.origin || config.origin || DEFAULT_ORIGIN;
if (needsSecureSwitch(startOrigin)) {
  app.commandLine.appendSwitch("unsafely-treat-insecure-origin-as-secure", startOrigin);
}

let win = null;
let hostOrigin = null;

function showSetup(error) {
  hostOrigin = null;
  win.loadFile(path.join(__dirname, "setup.html"), {
    query: { address: config.origin || DEFAULT_ORIGIN, error: error || "" },
  });
}

function saveWindow() {
  config.bounds = win.getNormalBounds();
  config.maximized = win.isMaximized();
  saveConfig();
}

function connect(target) {
  config.origin = target.origin;
  saveConfig();
  if (needsSecureSwitch(target.origin) && target.origin !== startOrigin) {
    // Same flags, new address.
    const args = [...process.argv.slice(1).filter(arg => !/^https?:\/\//i.test(arg)), target.url];
    saveWindow();
    if (process.env.APPIMAGE) {
      // app.relaunch's helper runs from the AppImage's temporary mount, which
      // goes away with this process. Start the image again once this exits,
      // without the descriptors it inherits from here (the mount's among them,
      // which would keep the old mount alive).
      const relaunch = 'while kill -0 "$0" 2>/dev/null; do sleep 0.2; done; '
        + 'for fd in /proc/$$/fd/*; do fd=${fd##*/}; [ "$fd" -gt 2 ] && eval "exec $fd>&-"; done 2>/dev/null; exec "$@"';
      spawn("/bin/bash", ["-c", relaunch, String(process.pid), process.env.APPIMAGE, ...args],
        { detached: true, stdio: "ignore" }).unref();
    } else {
      app.relaunch({ args });
    }
    app.exit(0);
    return;
  }
  hostOrigin = target.origin;
  win.loadURL(target.url);
}

function visibleBounds(bounds) {
  if (!bounds) return null;
  const onScreen = screen.getAllDisplays().some(({ workArea: a }) =>
    bounds.x < a.x + a.width && bounds.x + bounds.width > a.x &&
    bounds.y < a.y + a.height && bounds.y + bounds.height > a.y);
  return onScreen ? bounds : null;
}

function createWindow() {
  win = new BrowserWindow({
    width: 1280,
    height: 820,
    ...visibleBounds(config.bounds),
    minWidth: 360,
    minHeight: 480,
    title: "Alas Lite",
    icon: path.join(__dirname, "icon.png"),
    autoHideMenuBar: true,
    backgroundColor: "#1e1e1e",
    // No system title bar: the window controls sit, see-through, in the page's
    // top bar, which reserves their room with env(titlebar-area-*) and drags the window.
    titleBarStyle: "hidden",
    titleBarOverlay: { color: "#00000000", symbolColor: "#c9d1d9", height: 44 },
    webPreferences: { preload: path.join(__dirname, "preload.js") },
  });
  if (config.maximized) win.maximize();
  win.on("close", saveWindow);

  const contents = win.webContents;
  // Links leave for the default browser. A blank pop-up is a page about to
  // send itself somewhere (an agent's sign-in link), so it gets a hidden
  // window whose first navigation goes to the browser instead.
  contents.setWindowOpenHandler(({ url }) => {
    if (url === "about:blank") return { action: "allow", overrideBrowserWindowOptions: { show: false } };
    if (/^https?:/i.test(url)) shell.openExternal(url);
    return { action: "deny" };
  });
  contents.on("did-create-window", child => {
    child.webContents.on("will-navigate", (event, url) => {
      event.preventDefault();
      if (/^https?:/i.test(url)) shell.openExternal(url);
      child.close();
    });
  });
  contents.on("will-navigate", (event, url) => {
    if (hostOrigin && new URL(url).origin === hostOrigin) return;
    event.preventDefault();
    if (/^https?:/i.test(url)) shell.openExternal(url);
  });
  contents.on("did-fail-load", (_event, code, description, url, isMainFrame) => {
    if (!isMainFrame || code === -3 || !hostOrigin) return;   // -3: superseded by another load
    showSetup(`Couldn't reach ${new URL(url).host} (${description}). Check that alas-host is running there.`);
  });
  contents.on("context-menu", (_event, params) => showContextMenu(contents, params));
  // Without a title bar there is no menu bar to reveal, so Alt pressed and
  // released on its own opens the menu under the top bar instead.
  let altAlone = false;
  contents.on("before-input-event", (_event, input) => {
    if (input.key !== "Alt") altAlone = false;
    else if (input.type === "keyDown") altAlone = !input.control && !input.shift && !input.meta;
    else if (altAlone && process.platform !== "darwin") Menu.getApplicationMenu().popup({ window: win, x: 8, y: 44 });
  });

  connect(launchTarget || parseTarget(config.origin || DEFAULT_ORIGIN));
}

function showContextMenu(contents, params) {
  const items = params.dictionarySuggestions.map(word => ({ label: word, click: () => contents.replaceMisspelling(word) }));
  if (params.misspelledWord) {
    items.push({ label: "Add to Dictionary", click: () => contents.session.addWordToSpellCheckerDictionary(params.misspelledWord) });
  }
  if (items.length) items.push({ type: "separator" });
  if (params.linkURL && /^https?:/i.test(params.linkURL)) {
    items.push(
      { label: "Open Link in Browser", click: () => shell.openExternal(params.linkURL) },
      { label: "Copy Link", click: () => clipboard.writeText(params.linkURL) },
      { type: "separator" },
    );
  }
  if (params.isEditable) {
    items.push(
      { role: "cut", enabled: params.editFlags.canCut },
      { role: "copy", enabled: params.editFlags.canCopy },
      { role: "paste", enabled: params.editFlags.canPaste },
      { type: "separator" },
      { role: "selectAll" },
    );
  } else if (params.selectionText) {
    items.push({ role: "copy" });
  }
  while (items.at(-1)?.type === "separator") items.pop();
  if (items.length) Menu.buildFromTemplate(items).popup();
}

function buildMenu() {
  Menu.setApplicationMenu(Menu.buildFromTemplate([
    {
      label: "&File",
      submenu: [
        { label: "Connect to Host…", accelerator: "CmdOrCtrl+Shift+O", click: () => showSetup() },
        { type: "separator" },
        { role: "quit" },
      ],
    },
    { role: "editMenu" },
    {
      label: "&View",
      submenu: [
        { role: "reload" },
        { role: "forceReload" },
        { role: "toggleDevTools" },
        { type: "separator" },
        { role: "resetZoom" },
        { role: "zoomIn" },
        { role: "zoomOut" },
        { type: "separator" },
        { role: "togglefullscreen" },
      ],
    },
    { role: "windowMenu" },
    {
      label: "&Help",
      submenu: [
        { label: "Documentation", click: () => shell.openExternal(DOCS_URL) },
        { label: "Report an Issue", click: () => shell.openExternal(ISSUES_URL) },
      ],
    },
  ]));
}

// One window: launching again (say, with a pairing link) reuses it.
if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on("second-instance", (_event, argv) => {
    if (!win) return;
    if (win.isMinimized()) win.restore();
    win.focus();
    const target = targetFromArgs(argv);
    if (target) connect(target);
  });

  ipcMain.handle("connect", (event, text) => {
    if (!event.senderFrame?.url.startsWith("file:")) return "Not allowed.";
    const target = parseTarget(text);
    if (!target) return "Enter a pairing link or a host address, such as 127.0.0.1:8765.";
    connect(target);
    return null;
  });

  app.whenReady().then(() => {
    session.defaultSession.setPermissionRequestHandler((_contents, permission, callback) =>
      callback(ALLOWED_PERMISSIONS.has(permission)));
    buildMenu();
    createWindow();
  });
  app.on("window-all-closed", () => app.quit());
}
