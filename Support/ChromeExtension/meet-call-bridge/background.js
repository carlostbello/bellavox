// Service worker: turns Meet tab lifecycle into BellaVox call-bridge messages and sends them
// over Chrome native messaging to the locally installed `lvtool` host. No network access
// (connect-src 'none'), no tabs/history permission: tab URLs are visible only for
// meet.google.com, so leaving Meet is seen as "URL no longer readable" and never as a URL.
importScripts("meet-state.js");

const HOST = "app.bellavox.call_bridge";
const HEARTBEAT_MS = 5000;
const { CallSessions, meetingCode } = globalThis.BellaVoxMeet;

let port = null;
let heartbeatTimer = null;
let queue = Promise.resolve();

function withSessions(mutate) {
  // Serialize: storage reads/writes are async and events can interleave.
  queue = queue.then(async () => {
    const stored = await chrome.storage.session.get("bridge");
    const sessions = new CallSessions(stored.bridge);
    const messages = mutate(sessions) || [];
    await chrome.storage.session.set({ bridge: sessions.state });
    for (const message of messages) send(message);
    if (sessions.isEmpty) {
      scheduleClose();
    } else {
      cancelClose();
      ensurePort();
      send(sessions.heartbeat());
    }
  }).catch(() => {});
  return queue;
}

function ensurePort() {
  if (port) return port;
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch (_) {
    port = null;
    return null;
  }
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError; // host not installed, blocked by policy, or exited
    port = null;
    stopHeartbeat();
  });
  startHeartbeat();
  return port;
}

// Close the port a little after the last session ends, so the final exit message is read
// and forwarded by the host before Chrome tears it down.
let closeTimer = null;
function scheduleClose() {
  if (!port || closeTimer) return;
  closeTimer = setTimeout(() => {
    closeTimer = null;
    closePort();
  }, 5000);
}

function cancelClose() {
  if (closeTimer) clearTimeout(closeTimer);
  closeTimer = null;
}

function closePort() {
  stopHeartbeat();
  if (port) {
    try {
      port.disconnect();
    } catch (_) {}
  }
  port = null;
}

function send(message) {
  const p = ensurePort();
  if (!p) return;
  try {
    p.postMessage(message);
  } catch (_) {
    port = null;
  }
}

function startHeartbeat() {
  if (heartbeatTimer) return;
  heartbeatTimer = setInterval(() => withSessions(() => []), HEARTBEAT_MS);
}

function stopHeartbeat() {
  if (heartbeatTimer) clearInterval(heartbeatTimer);
  heartbeatTimer = null;
}

chrome.runtime.onMessage.addListener((message, sender) => {
  const tabId = sender.tab && sender.tab.id;
  if (sender.id !== chrome.runtime.id || tabId === undefined || !message || message.type !== "phase") return;
  const phase = ["lobby", "inCall", "left", "uiGone"].includes(message.phase) ? message.phase : null;
  if (!phase) return;
  const code = typeof message.code === "string" ? message.code : null;
  const doc = typeof message.doc === "string" ? message.doc.slice(0, 64) : null;
  // The tab's URL right now (readable only on meet.google.com) decides whether this report is
  // from the tab's current document; a late report from a previous meeting is dropped.
  chrome.tabs.get(tabId).then(
    (tab) => withSessions((sessions) => sessions.pagePhase(tabId, code, phase, meetingCode(tab && tab.url), doc)),
    () => {}
  );
});

chrome.tabs.onRemoved.addListener((tabId) => {
  withSessions((sessions) => sessions.tabRemoved(tabId));
});

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  if (!("url" in changeInfo) && changeInfo.status !== "complete") return;
  withSessions((sessions) => sessions.tabUpdated(tabId, tab && tab.url));
});

chrome.tabs.onReplaced.addListener((addedTabId, removedTabId) => {
  withSessions((sessions) => {
    sessions.tabReplaced(addedTabId, removedTabId);
    return [];
  });
});

// Worker restart: resume an open session (its call ids survive in storage.session).
withSessions(() => []);
