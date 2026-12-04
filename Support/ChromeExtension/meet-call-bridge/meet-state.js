// Pure Google Meet page-state logic, shared by content.js and background.js and unit-tested
// with Node (Support/ChromeExtension/tests). No DOM access except through the element
// arguments passed in; no network; no page text is ever stored or sent.
(function (root) {
  "use strict";

  const MEETING_PATH = /^\/([a-z]{3}-[a-z]{4}-[a-z]{3})(?:[/?#]|$)/;

  /** Meeting code ("abc-defg-hij") of a Meet call URL, or null. Used only locally to tell
   *  "same meeting reloaded" from "navigated to another meeting"; never sent to BellaVox. */
  function meetingCode(url) {
    if (typeof url !== "string") return null;
    let parsed;
    try {
      parsed = new URL(url);
    } catch (_) {
      return null;
    }
    if (parsed.protocol !== "https:" || parsed.hostname !== "meet.google.com") return null;
    const match = MEETING_PATH.exec(parsed.pathname);
    return match ? match[1] : null;
  }

  const LEAVE_LABEL = /\b(leave call|leave meeting|leave the call)\b/i;

  /** Meet's in-call "Leave call" control: aria-label in English UIs, or the language-
   *  independent Material icon ligature "call_end" inside the button. */
  function isLeaveControl(element) {
    if (!element || typeof element.getAttribute !== "function") return false;
    const label = element.getAttribute("aria-label") || "";
    if (LEAVE_LABEL.test(label)) return true;
    const icons = element.querySelectorAll ? element.querySelectorAll("i, span") : [];
    for (const icon of icons) {
      if (icon.children && icon.children.length > 0) continue;
      if ((icon.textContent || "").trim() === "call_end") return true;
    }
    return false;
  }

  function findLeaveControl(doc) {
    const candidates = doc.querySelectorAll('button, [role="button"]');
    for (const element of candidates) {
      if (isLeaveControl(element)) return element;
    }
    return null;
  }

  /** Nearest leave control containing `target` (for click capture), or null. */
  function leaveControlFor(target) {
    let node = target;
    for (let depth = 0; node && depth < 8; depth += 1) {
      if (node.matches && node.matches('button, [role="button"]')) return isLeaveControl(node) ? node : null;
      node = node.parentElement;
    }
    return null;
  }

  /** True when `target` is inside a menu or dialog (e.g. Meet's host "End call for everyone /
   *  Just leave" chooser), where a click continues a Leave action instead of cancelling it. */
  function isInsideMenuOrDialog(target) {
    let node = target;
    for (let depth = 0; node && depth < 16; depth += 1) {
      const role = node.getAttribute ? node.getAttribute("role") : null;
      if (role === "menu" || role === "menuitem" || role === "dialog" || role === "alertdialog") return true;
      node = node.parentElement;
    }
    return false;
  }

  /**
   * Page phase from periodic observations of "is the Leave control present?".
   *
   * - lobby: never seen in a call on this page load.
   * - inCall: the Leave control is present.
   * - left: the user activated Leave (click or keyboard) and within `leaveWindowMs` the control
   *   was then absent for `goneDebounceMs`. This is the only confirmed exit this page reports.
   * - uiGone: the control disappeared for `goneDebounceMs` without a Leave action (reconnect,
   *   removed, host ended, Meet UI change). Ambiguous: BellaVox only shows a reminder.
   */
  class MeetPageTracker {
    constructor(options = {}) {
      this.leaveWindowMs = options.leaveWindowMs ?? 30000;
      this.goneDebounceMs = options.goneDebounceMs ?? 1500;
      this.phase = "lobby";
      this.everInCall = false;
      this.leaveIntentAt = null;
      this.goneSince = null;
    }

    leaveIntent(now) {
      if (this.phase === "inCall") this.leaveIntentAt = now;
    }

    cancelLeaveIntent() {
      this.leaveIntentAt = null;
    }

    /** Returns the new phase when it changed, else null. */
    observe(controlPresent, now) {
      if (this.leaveIntentAt !== null && now - this.leaveIntentAt > this.leaveWindowMs) {
        this.leaveIntentAt = null;
      }
      if (controlPresent) {
        this.goneSince = null;
        if (this.phase === "inCall") return null;
        this.phase = "inCall";
        this.everInCall = true;
        this.leaveIntentAt = null;
        return this.phase;
      }
      if (this.phase !== "inCall") return null;
      if (this.goneSince === null) this.goneSince = now;
      if (now - this.goneSince < this.goneDebounceMs) return null;
      const explicit = this.leaveIntentAt !== null && this.goneSince - this.leaveIntentAt <= this.leaveWindowMs && this.goneSince >= this.leaveIntentAt;
      this.phase = explicit ? "left" : "uiGone";
      this.leaveIntentAt = null;
      this.goneSince = null;
      return this.phase;
    }
  }

  function randomId() {
    const bytes = new Uint8Array(16);
    root.crypto.getRandomValues(bytes);
    return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
  }

  /**
   * Background bookkeeping, pure (state in, messages out) so it is testable and persistable in
   * chrome.storage.session. A "call session" starts when a tab first reports inCall for a
   * meeting code and ends on left / tabClosed / navigatedAway.
   */
  class CallSessions {
    constructor(state, makeId = randomId) {
      this.state = state && typeof state === "object" ? state : {};
      if (!this.state.tabs) this.state.tabs = {};
      if (!this.state.ext) this.state.ext = makeId();
      this.makeId = makeId;
    }

    _emit(entry, phase) {
      entry.seq += 1;
      entry.phase = phase;
      return { v: 1, type: "call", call: entry.call, seq: entry.seq, phase, provider: "googleMeet" };
    }

    /** A content script reported `phase` for `code` (null: a Meet page that is not a call). */
    pagePhase(tabId, code, phase) {
      const out = [];
      const key = String(tabId);
      let entry = this.state.tabs[key];
      if (entry && entry.code !== code) {
        out.push(this._emit(entry, "navigatedAway"));
        delete this.state.tabs[key];
        entry = undefined;
      }
      if (!code) return out;
      if (!entry) {
        if (phase !== "inCall") return out; // lobbies and post-call pages aren't sessions
        entry = { call: this.makeId(), code, seq: 0, phase: null };
        this.state.tabs[key] = entry;
      }
      if (entry.phase === phase) return out;
      out.push(this._emit(entry, phase));
      if (phase === "left") delete this.state.tabs[key];
      return out;
    }

    /** The tab's URL changed or started loading. `url` is undefined when the new page is
     *  outside meet.google.com (the extension has no access to it, and doesn't want any). */
    tabUpdated(tabId, url) {
      const key = String(tabId);
      const entry = this.state.tabs[key];
      if (!entry) return [];
      const code = meetingCode(url);
      if (code === entry.code) return []; // same meeting (e.g. reload): content reports lobby
      const out = [this._emit(entry, "navigatedAway")];
      delete this.state.tabs[key];
      return out;
    }

    tabRemoved(tabId) {
      const key = String(tabId);
      const entry = this.state.tabs[key];
      if (!entry) return [];
      const out = [this._emit(entry, "tabClosed")];
      delete this.state.tabs[key];
      return out;
    }

    tabReplaced(addedTabId, removedTabId) {
      const from = String(removedTabId);
      if (this.state.tabs[from]) {
        this.state.tabs[String(addedTabId)] = this.state.tabs[from];
        delete this.state.tabs[from];
      }
    }

    heartbeat() {
      const calls = Object.values(this.state.tabs).map((entry) => ({ call: entry.call, seq: entry.seq, phase: entry.phase }));
      return { v: 1, type: "heartbeat", ext: this.state.ext, calls };
    }

    get isEmpty() {
      return Object.keys(this.state.tabs).length === 0;
    }
  }

  const api = { meetingCode, isLeaveControl, findLeaveControl, leaveControlFor, isInsideMenuOrDialog, MeetPageTracker, CallSessions, randomId };
  if (typeof module !== "undefined" && module.exports) module.exports = api;
  root.BellaVoxMeet = api;
})(typeof globalThis !== "undefined" ? globalThis : this);
