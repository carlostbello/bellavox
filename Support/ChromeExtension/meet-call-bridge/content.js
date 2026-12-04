// Runs only on https://meet.google.com/*. Watches for Meet's in-call Leave control and the
// user's own Leave action; reports a coarse phase to the extension's service worker. Reads no
// page text, captions, names or media.
(function () {
  "use strict";
  const { meetingCode, findLeaveControl, leaveControlFor, isInsideMenuOrDialog, isChooserOpen, MeetPageTracker, randomId } = globalThis.BellaVoxMeet;
  // Random per page load: lets the worker drop late messages from a superseded document.
  const doc = randomId();

  const tracker = new MeetPageTracker();
  let lastSentPhase = null;
  let lastSentCode = null;
  let lastSentAt = 0;
  const RESEND_MS = 10000; // keepalive: wakes a restarted service worker

  function report(force) {
    const code = meetingCode(location.href);
    const phase = tracker.phase;
    const now = Date.now();
    if (!force && phase === lastSentPhase && code === lastSentCode && now - lastSentAt < RESEND_MS) return;
    lastSentPhase = phase;
    lastSentCode = code;
    lastSentAt = now;
    try {
      chrome.runtime.sendMessage({ type: "phase", code, phase, doc }).catch(() => {});
    } catch (_) {
      // Extension reloaded/disabled: this page's script is orphaned; nothing to do.
    }
  }

  function evaluate() {
    const changed = tracker.observe(findLeaveControl(document) !== null, Date.now(), isChooserOpen(document));
    report(changed !== null);
  }

  // Leave intent: the user's own activation of the Leave control (mouse or keyboard both
  // produce a click). A click elsewhere outside a menu/dialog cancels a pending intent.
  document.addEventListener(
    "click",
    (event) => {
      if (!event.isTrusted) return;
      if (leaveControlFor(event.target)) {
        tracker.leaveIntent(Date.now());
      } else if (!isInsideMenuOrDialog(event.target)) {
        tracker.cancelLeaveIntent();
      }
      setTimeout(evaluate, 0);
    },
    true
  );
  document.addEventListener(
    "keydown",
    (event) => {
      if (event.isTrusted && event.key === "Escape") tracker.cancelLeaveIntent();
    },
    true
  );

  let scheduled = false;
  const observer = new MutationObserver(() => {
    if (scheduled) return;
    scheduled = true;
    setTimeout(() => {
      scheduled = false;
      evaluate();
    }, 250);
  });
  observer.observe(document.documentElement, { childList: true, subtree: true });
  setInterval(evaluate, 1000);
  evaluate();
})();
