// Manual end-to-end check (not part of `node --test`): real Chromium (Chrome for Testing) + the
// real extension + the real bundled lvtool native host, against a SYNTHETIC Meet-like page.
// All meet.google.com / example.com requests are fulfilled locally by Playwright routing, so
// nothing reaches Google; this verifies the browser/extension/native-messaging path, NOT that
// real Google Meet's page matches the Leave-control heuristics.
//
// Run (after Scripts/make-app.sh): install the host into a throwaway profile with
//   build/BellaVox.app/Contents/MacOS/lvtool call-bridge install --dir "$PROFILE/NativeMessagingHosts"
// start a listener for the "app.bellavox.callbridge.event" distributed notification, then
//   PW=<path to playwright-core> REPO=$PWD PROFILE=<dir> CHROMIUM=<Chrome for Testing binary> node <this file>
// The capture from one run is Fixtures/callbridge/chromium-synthetic-meet.jsonl.
const path = require("path");
const fs = require("fs");
const { chromium } = require(process.env.PW);
const repo = process.env.REPO;
const ext = path.join(repo, "build/BellaVox.app/Contents/Resources/ChromeExtension/meet-call-bridge");
const profile = process.env.PROFILE;
const exe = process.env.CHROMIUM;

const meetHTML = `<!doctype html><html><body>
<div id="bar"></div>
<script>
  const bar = document.getElementById('bar');
  window.join = () => { bar.innerHTML = '<button id="mic"><i>mic</i></button><button id="leave"><i>call_end</i></button>'; 
    document.getElementById('leave').addEventListener('click', () => setTimeout(() => { bar.innerHTML = '<p>You left the meeting</p><button id="rejoin">Rejoin</button>'; }, 300)); };
  window.dropUI = () => { bar.innerHTML = '<p>Reconnecting…</p>'; };
</script></body></html>`;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
(async () => {
  const ctx = await chromium.launchPersistentContext(profile, {
    executablePath: exe,
    headless: false,
    args: [`--disable-extensions-except=${ext}`, `--load-extension=${ext}`, "--no-first-run", "--no-default-browser-check"],
  });
  await ctx.route("https://meet.google.com/**", (route) => route.fulfill({ status: 200, contentType: "text/html", body: meetHTML }));
  await ctx.route("https://example.com/**", (route) => route.fulfill({ status: 200, contentType: "text/html", body: "<p>other site</p>" }));
  let [sw] = ctx.serviceWorkers();
  if (!sw) sw = await ctx.waitForEvent("serviceworker", { timeout: 15000 });
  const extId = new URL(sw.url()).host;
  console.log("EXTENSION_ID", extId);
  const step = async (label, fn, wait = 3500) => { console.log("STEP", label, Date.now()); await fn(); await sleep(wait); };

  // 1. explicit leave with the tab still open
  const p1 = await ctx.newPage();
  await step("1 open lobby", () => p1.goto("https://meet.google.com/abc-defg-hij"));
  await step("1 join", () => p1.evaluate(() => window.join()));
  await step("1 click Leave", () => p1.click("#leave"), 4500);
  console.log("STEP 1 tab still open:", !p1.isClosed(), "url:", p1.url());

  // 2. close the tab
  const p2 = await ctx.newPage();
  await step("2 open+join", async () => { await p2.goto("https://meet.google.com/bcd-efgh-ijk"); await sleep(1500); await p2.evaluate(() => window.join()); });
  await step("2 close tab", () => p2.close());

  // 3. navigate away to another site
  const p3 = await ctx.newPage();
  await step("3 open+join", async () => { await p3.goto("https://meet.google.com/cde-fghi-jkl"); await sleep(1500); await p3.evaluate(() => window.join()); });
  await step("3 navigate to example.com", () => p3.goto("https://example.com/"));

  // 4. UI disappears without Leave (reconnect), then returns; then reload -> lobby; then close
  const p4 = await ctx.newPage();
  await step("4 open+join", async () => { await p4.goto("https://meet.google.com/def-ghij-klm"); await sleep(1500); await p4.evaluate(() => window.join()); });
  await step("4 drop UI (no Leave)", () => p4.evaluate(() => window.dropUI()));
  await step("4 UI returns", () => p4.evaluate(() => window.join()));
  await step("4 reload same meeting", () => p4.reload());
  await step("4 close", () => p4.close(), 7000);

  await p1.close();
  await sleep(1000);
  await ctx.close();
})().catch((e) => { console.error("FAILED", e); process.exit(1); });
