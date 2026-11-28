import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";

// This fixture uses the visible semantic elements of the official personal dashboard.
// Its isolated browser never contacts CodeRabbit or requests the avatar URLs.
const dashboard = "https://app.coderabbit.ai/dashboard/review-capacity";
const reader = readFileSync(new URL("../../Sources/RabbitBar/Resources/readUsage.js", import.meta.url), "utf8");
const markup = `
<nav aria-label="Global navigation">
  <button aria-haspopup="menu"><img alt="laststance avatar" src="https://avatars.githubusercontent.com/u/111"><span>laststance</span><br>Advanced</button>
  <button aria-haspopup="menu"><img alt="EX" src="https://avatars.githubusercontent.com/u/222"><span>Example Person</span><br>Admin</button>
</nav>
<nav aria-label="Review usage views"><a href="${dashboard}?view=my" aria-current="page">Personal Usage</a></nav>
<main>
  <figure id="rate"><figcaption><h3>Refill rate</h3><p>58% used</p></figcaption>
    <p>Current rate: 10 reviews/hour</p><p>29 out of 50 reviews used</p></figure>
  <figure id="chart" aria-describedby="period"><figcaption><h3>Daily activity</h3>
    <p id="period">Nov 22, 2026, 10:00:00 PM GMT+9 – Nov 24, 2026, 10:00:00 PM GMT+9 (Asia/Tokyo). Boundary days show only events within this interval.</p></figcaption>
    <div role="group" aria-label="Daily activity plot">
      <button aria-label="Nov 22, 2026: 14 review events; 7 within limit; 7 rate limited; 0 continued with credits."></button>
      <button aria-label="Nov 23, 2026: 6 review events; 3 continued with credits; 2 within limit; 1 rate limited."></button>
      <button aria-label="Nov 24, 2026: 0 review events; 0 within limit; 0 rate limited; 0 continued with credits."></button>
    </div></figure>
</main>`;

const ownHref = `href="${dashboard}?view=my"`;
const fixtures = {
  own: {},
  scopeOnly: { scopeOnly: true },
  matchingOwner: { expectedAccount: "github:222" },
  differentOwner: { expectedAccount: "github:333" },
  inlineSignIn: { scopeOnly: true, expectedAccount: "github:222", html: "<main><button>Sign in</button></main>" },
  zeroDocumentOrigin: { timeOrigin: 0 },
  missingDocumentOrigin: { timeOrigin: null },
  wrongOrg: { html: markup.replace("laststance avatar", "another-team avatar") },
  displayNameOnly: { html: markup.replace("avatars.githubusercontent.com/u/222", "example.org/face.png") },
  hiddenOwner: { expectedAccount: "github:222", html: markup.replace('<img alt="EX"', '<img hidden alt="EX"') },
  hiddenOrg: { expectedAccount: "github:222", html: markup.replace('<img alt="laststance avatar"', '<img hidden alt="laststance avatar"') },
  transparentOwner: { expectedAccount: "github:222", transparent: 'img[alt="EX"]' },
  transparentOrg: { expectedAccount: "github:222", transparent: 'img[alt="laststance avatar"]' },
  transparentOwnerMenu: { expectedAccount: "github:222", transparent: 'button:has(img[alt="EX"])' },
  oldWebKitTransparentOwner: { expectedAccount: "github:222", transparent: 'button:has(img[alt="EX"])', legacyVisibility: true },
  zeroAreaOwner: { expectedAccount: "github:222", zeroArea: 'img[alt="EX"]' },
  previousAvatar: { expectedAccount: "github:222", html: markup.replace('<img alt="EX"', '<img hidden src="https://avatars.githubusercontent.com/u/333"><img alt="EX"') },
  decorativeImage: { html: markup.replace('<img alt="EX"', '<img alt="" src="http://["><img alt="EX"') },
  malformedAvatar: { html: markup.replace("https://avatars.githubusercontent.com/u/222", "http://[") },
  ambiguousAvatar: { html: markup.replace('<img alt="EX"', '<img src="https://avatars.githubusercontent.com/u/333"><img alt="EX"') },
  teamSelected: { html: markup.replace('aria-current="page">Personal Usage', 'aria-current="page">Team Usage') },
  missingPersonalHref: { html: markup.replace(ownHref, "") },
  malformedPersonalHref: { html: markup.replace(ownHref, 'href="https://["') },
  // On the ?view=my route an empty href resolves to the exact Personal Usage URL, so only its raw value can reject it.
  emptyPersonalHref: { url: dashboard + "?view=my", html: markup.replace(ownHref, 'href=""') },
  relativePersonalHref: { html: markup.replace(ownHref, 'href="?view=my"') },
  slashedRelativePersonalHref: { url: dashboard + "/?view=my", html: markup.replace(ownHref, 'href="?view=my"') },
  slashedAbsolutePersonalHref: { url: dashboard + "/?view=my", html: markup.replace(ownHref, 'href="' + dashboard + '/?view=my"') },
  slashedForeignPersonalHref: { html: markup.replace(ownHref, 'href="https://example.org/dashboard/review-capacity/?view=my"') },
  slashedTeammateHref: { html: markup.replace(ownHref, 'href="' + dashboard + '/?view=my&amp;user=123"') },
  teammate: { url: dashboard + "?view=my&user=teammate" },
  foreignPage: { url: "https://example.org/dashboard/review-capacity" },
  signin: { url: "https://app.coderabbit.ai/login", html: "<h1>Sign in</h1>" },
  verifiedZero: { html: markup.replace("Current rate: 10", "Current rate: 0").replace("58% used", "0% used").replace("29 out of", "0 out of") },
  changedBand: { html: markup
    .replace("Current rate: 10 reviews/hour", "Current rate: 7.5 reviews/hour")
    .replace("29 out of 50 reviews used", "411 out of 1,250 reviews used")
    .replace("58% used", "32.9% used") },
  noRate: { html: markup.replace("Current rate: 10 reviews/hour", "Current rate unavailable") },
  negativePercent: { html: markup.replace("58% used", "-5% used") },
  badComma: { html: markup.replace("29 out of", "2,,9 out of") },
  missingOutcome: { html: markup.replace("; 0 continued with credits.", ".") },
  badTotal: { html: markup.replace("14 review events", "12 review events") },
  duplicateDate: { html: markup.replace("Nov 23, 2026: 6", "Nov 22, 2026: 6") },
  gap: { html: markup.replace(/<button aria-label="Nov 23[^<]+<\/button>/, "") },
  wrongInterval: { html: markup.replace("Nov 24, 2026, 10:00", "Nov 25, 2026, 10:00") },
  hiddenSecondPlot: { html: markup.replace("</div></figure>", '</div><div hidden role="group" aria-label="Daily activity plot">' +
    '<button aria-label="Nov 22, 2026: 1 review events; 1 within limit; 0 rate limited; 0 continued with credits."></button></div></figure>') },
  twoVisiblePlots: { html: markup.replace("</div></figure>", '</div><div role="group" aria-label="Daily activity plot">' +
    '<button aria-label="Nov 22, 2026: 1 review events; 1 within limit; 0 rate limited; 0 continued with credits."></button></div></figure>') },
  unknownObservation: {},
};

// Arrange one offline headless run so every test exercises real DOM and CSS visibility.
const dir = mkdtempSync(join(tmpdir(), "rabbitbar-reader-tests-"));
let results;
try {
  const script = `
    const fixtures = ${JSON.stringify(fixtures)};
    const original = ${JSON.stringify(markup)};
    const dashboard = ${JSON.stringify(dashboard)};
    const read = new Function("location", "scopeOnly", "performance", "expectedAccount", "return " + ${JSON.stringify(reader)});
    const results = { documentTimeOrigin: performance.timeOrigin };
    for (const [id, fixture] of Object.entries(fixtures)) {
      document.querySelector("base").href = fixture.url || dashboard;
      document.body.innerHTML = fixture.html || original;
      // Offline fixture avatars occupy their dashboard layout size without fetching any images.
      for (const avatar of document.querySelectorAll('button[aria-haspopup="menu"] img')) {
        avatar.width = 24;
        avatar.height = 24;
      }
      if (fixture.transparent) document.querySelector(fixture.transparent).style.opacity = "0";
      if (fixture.zeroArea) document.querySelector(fixture.zeroArea).width = 0;
      if (fixture.legacyVisibility) {
        for (const element of document.body.querySelectorAll("*")) element.checkVisibility = undefined;
      }
      const timing = "timeOrigin" in fixture ? { timeOrigin: fixture.timeOrigin } : performance;
      let panelQueries = 0;
      const main = document.querySelector("main");
      if (main && fixture.expectedAccount) {
        const query = main.querySelectorAll.bind(main);
        main.querySelectorAll = selector => { panelQueries++; return query(selector); };
      }
      results[id] = read(new URL(fixture.url || dashboard), fixture.scopeOnly || false, timing, fixture.expectedAccount);
      if (fixture.expectedAccount) results[id].panelQueries = panelQueries;
    }
    document.body.textContent = "RESULT=" + btoa(String.fromCharCode(...new TextEncoder().encode(JSON.stringify(results))));
  `;
  const page = join(dir, "fixture.html");
  writeFileSync(page, '<!doctype html><meta charset=utf-8><meta http-equiv="Content-Security-Policy" content="default-src \'none\'; script-src \'unsafe-inline\' \'unsafe-eval\'"><base href="' + dashboard + '?view=my"><body><script>' + script.replaceAll("</script", "<\\/script") + "</script>");
  // Act using a fresh Chrome profile, independent from the signed-in browser.
  const chrome = process.env.CHROME_BINARY || "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
  const run = spawnSync(chrome, ["--headless", "--disable-gpu", "--disable-background-networking", "--disable-component-update",
    "--no-first-run", "--user-data-dir=" + join(dir, "profile"), "--dump-dom", pathToFileURL(page).href],
  { encoding: "utf8", timeout: 30_000, maxBuffer: 2_000_000 });
  assert.equal(run.status, 0, run.error?.message || run.stderr);
  // Match the text-only result emitted after replacing the script-bearing body.
  const encoded = run.stdout.match(/<body>RESULT=([A-Za-z0-9+/=]+)<\/body>/)?.[1];
  assert.ok(encoded, "Browser fixture produced no reader results");
  results = JSON.parse(Buffer.from(encoded, "base64").toString("utf8"));
} finally {
  rmSync(dir, { recursive: true, force: true, maxRetries: 3 });
}

test("verified personal figures expose the reported rate, daily bounds and three labeled counts", () => {
  // Assert
  assert.equal(results.own.state, "ready");
  assert.equal(results.own.account, "github:222");
  assert.equal(results.own.organization, "laststance");
  assert.deepEqual(results.own.rate, { hourly: 10, used: 29, threshold: 50, percent: 58 });
  assert.equal(results.own.activity.timezone, "Asia/Tokyo");
  assert.equal(results.own.activity.period, "Nov 22, 2026, 10:00:00 PM GMT+9 – Nov 24, 2026, 10:00:00 PM GMT+9 (Asia/Tokyo)");
  assert.deepEqual(results.own.activity.days, [
    { date: "2026-11-22", within: 7, limited: 7, credits: 0 },
    { date: "2026-11-23", within: 2, limited: 1, credits: 3 },
    { date: "2026-11-24", within: 0, limited: 0, credits: 0 },
  ]);
});

test("a bound dashboard reads panels only after its current document identifies the expected owner", () => {
  // Assert the headless Chrome fixture actually reads both panels for the selected owner.
  assert.ok(results.matchingOwner.panelQueries > 0);
  assert.equal(results.matchingOwner.rate.hourly, 10);
  assert.equal(results.matchingOwner.activity.days.length, 3);
  // The different owner is detected before either figure is queried or returned.
  assert.equal(results.differentOwner.panelQueries, 0);
  assert.equal(results.differentOwner.state, "chooseTab");
  assert.equal(results.differentOwner.rate, null);
  assert.equal(results.differentOwner.activity, null);
  assert.equal(results.inlineSignIn.state, "signin");
  assert.equal(results.inlineSignIn.panelQueries, 0);
  assert.equal(results.inlineSignIn.rate, null);
});

test("a legitimate zero rate or empty final day remains visible", () => {
  assert.deepEqual(results.verifiedZero.rate, { hourly: 0, used: 0, threshold: 50, percent: 0 });
  assert.equal(results.verifiedZero.activity.days.at(-1).within, 0);
});

test("a new refill band uses the hourly rate, denominator and rounded percentage displayed by CodeRabbit", () => {
  // Assert the two real DOM reads from the headless fixture above.
  assert.deepEqual(results.own.rate, { hourly: 10, used: 29, threshold: 50, percent: 58 });
  assert.equal(results.changedBand.state, "ready");
  assert.deepEqual(results.changedBand.rate, { hourly: 7.5, used: 411, threshold: 1250, percent: 32.9 });
});

test("every verified full, partial and identity-only reading carries the actual document origin time", () => {
  assert.ok(Number.isFinite(results.documentTimeOrigin) && results.documentTimeOrigin > 0);
  for (const name of ["own", "noRate", "missingOutcome", "scopeOnly"]) {
    assert.equal(results[name].state, "ready");
    assert.equal(results[name].documentTimeOrigin, results.documentTimeOrigin);
  }
});

test("a hidden account or organization avatar withholds both panels before any usage lookup", () => {
  for (const sample of [results.hiddenOwner, results.hiddenOrg, results.transparentOwner, results.transparentOrg,
    results.transparentOwnerMenu, results.oldWebKitTransparentOwner, results.zeroAreaOwner]) {
    assert.equal(sample.state, "scope");
    assert.equal(sample.panelQueries, 0);
    assert.equal(sample.rate, null);
    assert.equal(sample.activity, null);
  }
});

test("a hidden former avatar leaves the current visible account and its own usage readable", () => {
  assert.equal(results.previousAvatar.state, "ready");
  assert.equal(results.previousAvatar.account, "github:222");
  assert.equal(results.previousAvatar.rate.hourly, 10);
});

test("a malformed decorative image leaves a single verified GitHub account and its usage readable", () => {
  assert.equal(results.decorativeImage.state, "ready");
  assert.equal(results.decorativeImage.account, "github:222");
  assert.equal(results.decorativeImage.rate.hourly, 10);
  assert.equal(results.decorativeImage.activity.days.length, 3);
});

for (const name of ["zeroDocumentOrigin", "missingDocumentOrigin"]) {
  test(`${name} keeps an unidentified document from publishing usage`, () => {
    assert.equal(results[name].state, "unavailable");
    assert.equal(results[name].documentTimeOrigin, undefined);
    assert.equal(results[name].rate, null);
    assert.equal(results[name].activity, null);
  });
}

test("missing provider observation time leaves the verified rate readable", () => {
  assert.equal(results.unknownObservation.rate.hourly, 10);
  assert.equal(results.unknownObservation.rate.observed, undefined);
});

test("visible-dashboard identity checks do not report a rate or chart retrieval", () => {
  assert.equal(results.scopeOnly.state, "ready");
  assert.equal(results.scopeOnly.account, "github:222");
  assert.equal(results.scopeOnly.rate, null);
  assert.equal(results.scopeOnly.activity, null);
});

test("a relative Personal Usage link that resolves to the canonical address verifies the reading", () => {
  assert.equal(results.relativePersonalHref.state, "ready");
  assert.equal(results.relativePersonalHref.account, "github:222");
  assert.equal(results.relativePersonalHref.rate.hourly, 10);
});

for (const name of ["slashedRelativePersonalHref", "slashedAbsolutePersonalHref"]) {
  test(name + " on the official Personal Usage route keeps the signed-in owner's figures visible", () => {
    assert.equal(results[name].state, "ready");
    assert.equal(results[name].account, "github:222");
    assert.equal(results[name].rate.hourly, 10);
  });
}

for (const name of ["slashedForeignPersonalHref", "slashedTeammateHref", "wrongOrg", "displayNameOnly", "malformedAvatar", "ambiguousAvatar", "teamSelected",
  "missingPersonalHref", "malformedPersonalHref", "emptyPersonalHref", "teammate", "foreignPage", "signin"]) {
  test(`${name} cannot reveal or replace an authenticated personal reading`, () => {
    assert.equal(results[name].state, name === "signin" ? "signin" : "scope");
    assert.equal(results[name].rate, null);
    assert.equal(results[name].activity, null);
  });
}

for (const name of ["noRate", "negativePercent", "badComma"]) {
  test(`${name} leaves a verified daily chart available`, () => {
    assert.equal(results[name].state, "ready");
    assert.equal(results[name].rate, null);
    assert.equal(results[name].activity.days.length, 3);
  });
}

test("a hidden second daily plot leaves the displayed chart readable", () => {
  // Assert
  assert.equal(results.hiddenSecondPlot.state, "ready");
  assert.deepEqual(results.hiddenSecondPlot.activity.days, results.own.activity.days);
});

for (const name of ["missingOutcome", "badTotal", "duplicateDate", "gap", "wrongInterval", "twoVisiblePlots"]) {
  test(`${name} leaves the verified refill rate available without inventing chart values`, () => {
    assert.equal(results[name].state, "ready");
    assert.equal(results[name].rate.hourly, 10);
    assert.equal(results[name].activity, null);
  });
}
