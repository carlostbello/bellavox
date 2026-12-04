// Unit tests for the extension's pure logic: `node --test Support/ChromeExtension/tests`.
// These are SIMULATED page states (fake elements), not a live Google Meet page.
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const path = require("node:path");
const meet = require(path.join(__dirname, "..", "meet-call-bridge", "meet-state.js"));

// Minimal element fakes: enough of the DOM API that meet-state.js touches.
function el(tag, { attrs = {}, text = "", children = [] } = {}) {
  const node = {
    tagName: tag.toUpperCase(),
    attrs,
    children,
    parentElement: null,
    get textContent() {
      return text + children.map((c) => c.textContent).join("");
    },
    getAttribute(name) {
      return Object.prototype.hasOwnProperty.call(attrs, name) ? attrs[name] : null;
    },
    matches(selector) {
      return selector.split(",").some((part) => {
        part = part.trim();
        if (part === "button") return node.tagName === "BUTTON";
        if (part === '[role="button"]') return attrs.role === "button";
        return false;
      });
    },
    querySelectorAll(selector) {
      const out = [];
      const walk = (n) => {
        for (const c of n.children) {
          const hit = selector.split(",").some((s) => {
            s = s.trim();
            if (s === "i" || s === "span" || s === "button") return c.tagName === s.toUpperCase();
            if (s === '[role="button"]') return c.attrs.role === "button";
            return false;
          });
          if (hit) out.push(c);
          walk(c);
        }
      };
      walk(node);
      return out;
    },
  };
  for (const c of children) c.parentElement = node;
  return node;
}

const leaveByIcon = () => el("button", { children: [el("i", { text: "call_end" })] });
const leaveByLabel = () => el("button", { attrs: { "aria-label": "Leave call" } });
const micButton = () => el("button", { attrs: { "aria-label": "Turn off microphone" }, children: [el("i", { text: "mic" })] });

test("meetingCode accepts only meet.google.com call paths", () => {
  assert.equal(meet.meetingCode("https://meet.google.com/abc-defg-hij"), "abc-defg-hij");
  assert.equal(meet.meetingCode("https://meet.google.com/abc-defg-hij?authuser=1"), "abc-defg-hij");
  assert.equal(meet.meetingCode("https://meet.google.com/"), null);
  assert.equal(meet.meetingCode("https://meet.google.com/landing"), null);
  assert.equal(meet.meetingCode("https://evil.example/abc-defg-hij"), null);
  assert.equal(meet.meetingCode("http://meet.google.com/abc-defg-hij"), null);
  assert.equal(meet.meetingCode(undefined), null);
});

test("leave control is found by icon ligature or English label, not other buttons", () => {
  assert.equal(meet.isLeaveControl(leaveByIcon()), true);
  assert.equal(meet.isLeaveControl(leaveByLabel()), true);
  assert.equal(meet.isLeaveControl(micButton()), false);
  const doc = el("div", { children: [micButton(), leaveByIcon()] });
  assert.ok(meet.findLeaveControl(doc));
  assert.equal(meet.findLeaveControl(el("div", { children: [micButton()] })), null);
  const icon = el("i", { text: "call_end" });
  const button = el("button", { children: [icon] });
  assert.equal(meet.leaveControlFor(icon), button);
});

test("tracker: explicit leave with the tab still open is confirmed", () => {
  const t = new meet.MeetPageTracker({ goneDebounceMs: 1500, leaveWindowMs: 30000 });
  assert.equal(t.observe(false, 0), null); // lobby
  assert.equal(t.observe(true, 1000), "inCall");
  t.leaveIntent(5000);
  assert.equal(t.observe(false, 5200), null); // debouncing
  assert.equal(t.observe(false, 6800), "left");
});

test("tracker: in-call UI vanishing without a Leave action is only uiGone (ambiguous)", () => {
  const t = new meet.MeetPageTracker();
  t.observe(true, 0);
  assert.equal(t.observe(false, 1000), null);
  assert.equal(t.observe(false, 3000), "uiGone");
  // Reconnect: controls come back.
  assert.equal(t.observe(true, 9000), "inCall");
});

test("tracker: brief DOM flicker after Leave click is not an exit when controls return", () => {
  const t = new meet.MeetPageTracker();
  t.observe(true, 0);
  t.leaveIntent(100); // e.g. host chooser opened
  assert.equal(t.observe(false, 200), null);
  assert.equal(t.observe(true, 600), null); // still in call
  t.cancelLeaveIntent(); // Escape / click elsewhere
  assert.equal(t.observe(false, 10000), null);
  assert.equal(t.observe(false, 12000), "uiGone");
});

test("tracker: stale leave intent outside the window is not an exit", () => {
  const t = new meet.MeetPageTracker({ leaveWindowMs: 30000 });
  t.observe(true, 0);
  t.leaveIntent(1000);
  t.observe(true, 40000); // intent expires
  t.observe(false, 41000);
  assert.equal(t.observe(false, 43000), "uiGone");
});

test("tracker: silence or mute never changes phase (no audio inputs at all)", () => {
  const t = new meet.MeetPageTracker();
  t.observe(true, 0);
  for (let now = 1000; now < 600000; now += 1000) assert.equal(t.observe(true, now), null);
  assert.equal(t.phase, "inCall");
});

function sessions() {
  let n = 0;
  return new meet.CallSessions({}, () => `id${String(++n).padStart(8, "0")}`);
}

test("sessions: tab close after in-call emits tabClosed for that call only", () => {
  const s = sessions();
  const joined = s.pagePhase(7, "abc-defg-hij", "inCall");
  assert.deepEqual(joined.map((m) => m.phase), ["inCall"]);
  const call = joined[0].call;
  assert.deepEqual(s.tabRemoved(99), []); // unrelated tab
  const closed = s.tabRemoved(7);
  assert.equal(closed[0].phase, "tabClosed");
  assert.equal(closed[0].call, call);
  assert.equal(closed[0].seq, 2);
  assert.ok(s.isEmpty);
});

test("sessions: lobby-only tabs are not sessions; closing them sends nothing", () => {
  const s = sessions();
  assert.deepEqual(s.pagePhase(3, "abc-defg-hij", "lobby"), []);
  assert.deepEqual(s.tabRemoved(3), []);
});

test("sessions: reload of the same meeting is not an exit; navigation elsewhere is", () => {
  const s = sessions();
  s.pagePhase(1, "abc-defg-hij", "inCall");
  assert.deepEqual(s.tabUpdated(1, "https://meet.google.com/abc-defg-hij"), []);
  assert.deepEqual(s.pagePhase(1, "abc-defg-hij", "lobby").map((m) => m.phase), ["lobby"]);
  assert.deepEqual(s.pagePhase(1, "abc-defg-hij", "inCall").map((m) => m.phase), ["inCall"]);
  // Off-site: the URL is not readable without broader permissions -> undefined.
  assert.deepEqual(s.tabUpdated(1, undefined).map((m) => m.phase), ["navigatedAway"]);
});

test("sessions: moving to another meeting ends the old session and starts a new one", () => {
  const s = sessions();
  const first = s.pagePhase(1, "abc-defg-hij", "inCall")[0].call;
  const out = s.pagePhase(1, "xyz-wxyz-xyz", "inCall");
  assert.deepEqual(out.map((m) => m.phase), ["navigatedAway", "inCall"]);
  assert.equal(out[0].call, first);
  assert.notEqual(out[1].call, first);
});

test("sessions: explicit left ends the session; rejoin gets a fresh call id", () => {
  const s = sessions();
  const first = s.pagePhase(1, "abc-defg-hij", "inCall")[0].call;
  assert.equal(s.pagePhase(1, "abc-defg-hij", "left")[0].phase, "left");
  assert.ok(s.isEmpty);
  const again = s.pagePhase(1, "abc-defg-hij", "inCall")[0].call;
  assert.notEqual(again, first);
});

test("sessions: heartbeat lists only ids, seqs and phases (no codes or URLs)", () => {
  const s = sessions();
  s.pagePhase(1, "abc-defg-hij", "inCall");
  const hb = s.heartbeat();
  assert.equal(hb.type, "heartbeat");
  assert.deepEqual(Object.keys(hb.calls[0]).sort(), ["call", "phase", "seq"]);
  assert.ok(!JSON.stringify(hb).includes("abc-defg-hij"));
  const msg = s.pagePhase(1, "abc-defg-hij", "uiGone")[0];
  assert.deepEqual(Object.keys(msg).sort(), ["at", "call", "phase", "provider", "seq", "type", "v"]);
});

test("sessions: state survives a worker restart via storage", () => {
  const s = sessions();
  const call = s.pagePhase(5, "abc-defg-hij", "inCall")[0].call;
  const restored = new meet.CallSessions(JSON.parse(JSON.stringify(s.state)), () => "never-used");
  const out = restored.tabRemoved(5);
  assert.equal(out[0].call, call);
  assert.equal(out[0].seq, 2);
});

test("sessions: tab replacement (prerender) keeps the session", () => {
  const s = sessions();
  const call = s.pagePhase(5, "abc-defg-hij", "inCall")[0].call;
  s.tabReplaced(6, 5);
  assert.deepEqual(s.tabRemoved(5), []);
  assert.equal(s.tabRemoved(6)[0].call, call);
});

// Review regressions (simulated).

test("tracker: Leave then Cancel in the chooser, then a reconnect, is not an exit", () => {
  const t = new meet.MeetPageTracker({ intentSettleMs: 3000, goneDebounceMs: 1500 });
  t.observe(true, 0);
  t.leaveIntent(1000); // click Leave: host chooser opens
  t.observe(true, 1200, true);
  t.observe(true, 2500, true); // chooser still open: intent kept
  t.observe(true, 3000, false); // Cancel: chooser closed, controls still there
  t.observe(true, 6100, false); // settled: intent cleared
  // Unrelated reconnect within the 30 s leave window.
  t.observe(false, 9000);
  assert.equal(t.observe(false, 11000), "uiGone");
});

test("tracker: host chooses Leave in the chooser -> confirmed left", () => {
  const t = new meet.MeetPageTracker({ intentSettleMs: 3000, goneDebounceMs: 1500 });
  t.observe(true, 0);
  t.leaveIntent(1000);
  t.observe(true, 1500, true);
  t.observe(true, 6000, true); // deciding for a while
  t.observe(false, 6200, false); // picked "Leave call": chooser and controls gone
  assert.equal(t.observe(false, 7800, false), "left");
});

test("sessions: a late report from the previous meeting's document can't end the current one", () => {
  const s = sessions();
  s.pagePhase(1, "abc-defg-hij", "inCall", "abc-defg-hij", "docA00000001");
  const out = s.pagePhase(1, "xyz-wxyz-xyz", "inCall", "xyz-wxyz-xyz", "docB00000001");
  const callB = out[1].call;
  // Delayed message from document A (tab URL is meeting B now).
  assert.deepEqual(s.pagePhase(1, "abc-defg-hij", "inCall", "xyz-wxyz-xyz", "docA00000001"), []);
  // Even if the URL check raced, a retired document is ignored.
  assert.deepEqual(s.pagePhase(1, "abc-defg-hij", "inCall", "abc-defg-hij", "docA00000001"), []);
  assert.equal(s.tabRemoved(1)[0].call, callB);
});

test("sessions: every message carries the observation time", () => {
  const s = new meet.CallSessions({}, () => "id0000000001", () => 1234567);
  const msg = s.pagePhase(1, "abc-defg-hij", "inCall")[0];
  assert.equal(msg.at, 1234567);
  assert.equal(s.heartbeat().at, 1234567);
});
