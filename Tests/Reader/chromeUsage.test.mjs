import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import vm from "node:vm";

const bridge = readFileSync(new URL("../../Sources/RabbitBar/Resources/chromeUsage.js", import.meta.url), "utf8");
const personal = "https://app.coderabbit.ai/dashboard/review-capacity?view=my";
const other = "https://example.org/another-page";
const start = 1_000_000;

/** Run the actual JXA entry point with synthetic Chrome windows; page-side JavaScript executes in a second VM. */
function browser(profiles, modes = []) {
    let now = start;
    let nextCreatedTabID = 100_000;
    const events = [];
    const urlReads = [];
    const scriptExecutions = [];
    const panelReads = [];
    // Each full sample's delivered page state, so a test can tell which readings the bridge consumed.
    const deliveries = [];
    const scopeChecks = [];
    const windows = profiles.map((entries, windowIndex) => {
        let selected = 0;
        const mode = modes[windowIndex] || "normal";
        function makeTab({ id, url = personal, age = 1000, afterPreflight, restoredAge, afterSample, replaceAfterSample,
            sameDocument = false, reorderAfterSample = false, scopeChangeAt, error,
            readings = [{ state: "ready", rate: { hourly: 10 }, activity: { days: [] } }] }) {
            let address = url;
            let timeOrigin = now - age;
            let newDocumentPending = false;
            let account = "fixture-" + id;
            let organization = "laststance";
            let executions = 0;
            let sampled = false;
            let readingIndex = 0;
            function reload() {
                events.push("reload " + id);
                newDocumentPending = true;
            }
            const tab = {
                id: () => id,
                matchesURL: expected => address === expected,
                navigate(url) { address = url; timeOrigin = ++now; },
                url() { urlReads.push(id); return address; },
                loading: () => false,
                reload,
                execute({ javascript }) {
                    scriptExecutions.push(id);
                    if (error) throw error;
                    const pendingBeforeScript = newDocumentPending;
                    const value = vm.runInNewContext(javascript, {
                        location: { href: address, reload },
                        performance: { timeOrigin },
                        Date: { now: () => now },
                        fixtureReading(expectedAccount, scopeOnly) {
                            const sampleAccount = account;
                            const sampleOrganization = organization;
                            if (scopeOnly) scopeChecks.push(id);
                            if (expectedAccount && expectedAccount !== sampleAccount) return { state: "chooseTab" };
                            if (!scopeOnly) { panelReads.push(id); events.push("sample " + id); }
                            // A SPA can update its identity after collecting figures without replacing the document.
                            if (!scopeOnly && scopeChangeAt && now - start >= scopeChangeAt.elapsed) {
                                account = scopeChangeAt.account || account;
                                organization = scopeChangeAt.organization || organization;
                            }
                            if (afterSample) address = afterSample;
                            if (reorderAfterSample && !sampled) {
                                const active = tabs[selected];
                                tabs.reverse();
                                selected = tabs.indexOf(active);
                            }
                            if (replaceAfterSample && !sampled) {
                                account = replaceAfterSample;
                                if (!sameDocument) timeOrigin = ++now;
                            }
                            sampled = true;
                            // Keep returning the last rendered state when hydration stops advancing.
                            const { dropIdentity, ...reading } = readings[Math.min(readingIndex++, readings.length - 1)];
                            if (!scopeOnly) deliveries.push(dropIdentity ? "ownerless" : reading.state);
                            // A reading can model a page whose owner disappeared while a figure stayed rendered.
                            if (dropIdentity) return { ...reading, account: "", organization: "" };
                            return { ...reading, account: sampleAccount, organization: sampleOrganization };
                        },
                    });
                    // Another navigation can commit between the first document check and the refresh request.
                    if (++executions === 1 && afterPreflight) {
                        address = afterPreflight;
                        timeOrigin = restoredAge === undefined ? ++now : now - restoredAge;
                    }
                    // Chrome may still expose the old document on the first evaluation following reload.
                    if (pendingBeforeScript) { timeOrigin = ++now; newDocumentPending = false; }
                    return value;
                },
            };
            return tab;
        }
        const tabs = entries.map(makeTab);
        return {
            mode: () => mode,
            tabs: {
                whose({ url, id }) {
                    assert.equal(mode, "normal", "never query an incognito window's tabs");
                    if (id !== undefined) {
                        assert.equal(typeof id, "string", "Chrome's Apple Events dictionary defines the ID filter as text");
                        return () => tabs.filter(tab => String(tab.id()) === id);
                    }
                    assert.equal(typeof url, "string", "filter Chrome tabs by an exact official URL");
                    return () => tabs.filter(tab => tab.matchesURL(url));
                },
                id: () => tabs.map(tab => tab.id()),
                push(properties) {
                    tabs.push(makeTab({ ...properties, id: nextCreatedTabID++ }));
                    selected = tabs.length - 1;
                    events.push("new tab " + properties.url);
                },
            },
            get activeTab() {
                assert.equal(mode, "normal", "never inspect an incognito window's active tab");
                return tabs[selected];
            },
            get activeTabIndex() { return () => selected + 1; },
            set activeTabIndex(next) { selected = next - 1; events.push("select " + tabs[selected].id()); },
            set index(index) { events.push("front " + windowIndex + " " + index); },
        };
    });
    const chrome = {
        running: () => true,
        Tab: properties => properties,
        windows: {
            whose(filter) {
                if (filter.index === 1) return () => windows.slice(0, 1);
                assert.equal(filter.mode, "normal");
                return () => windows.filter(window => window.mode() === "normal");
            },
        },
        activate() { events.push("activate"); },
    };
    const context = vm.createContext({
        Application: () => chrome,
        ObjC: { import() {}, unwrap: value => value },
        $: { NSString: { stringWithContentsOfFileEncodingError: () =>
            "fixtureReading(typeof expectedAccount === 'string' ? expectedAccount : '', typeof scopeOnly !== 'undefined' && scopeOnly)" } },
        Date: { now: () => now },
        delay: seconds => { now += seconds * 1000; },
    });
    vm.runInContext(bridge, context);
    return {
        events,
        urlReads,
        scriptExecutions,
        panelReads,
        deliveries,
        scopeChecks,
        windows,
        run(action, pin = 0, owner = "") {
            const result = context.run([action, "fixture-reader.js", String(pin), owner]);
            return result === "opened" ? result : JSON.parse(result);
        },
    };
}

test("two eligible profiles require a choice before any background document is read", () => {
    // Arrange
    const chrome = browser([[{ id: 11 }], [{ id: 22 }]]);
    // Act
    const result = chrome.run("read");
    // Assert
    assert.equal(result.state, "chooseTab");
    assert.equal(result.account, undefined);
    assert.deepEqual(chrome.events, []);
    assert.deepEqual(chrome.scriptExecutions, []);
});

test("explicit selection binds the active tab, and window reordering cannot switch its account", () => {
    // Arrange
    const chrome = browser([[{ id: 11 }], [{ id: 22 }]]);
    // Act
    const chosen = chrome.run("pick");
    chrome.windows.reverse();
    const refreshed = chrome.run("read", chosen.tabID);
    // Assert
    assert.equal(chosen.tabID, 11);
    assert.equal(refreshed.account, "fixture-11");
    assert.equal(refreshed.tabID, 11);
    assert.equal(refreshed.reusedDocument, undefined);
    assert.deepEqual(chrome.events, ["reload 11", "sample 11", "reload 11", "sample 11"]);
});

test("Chrome's text tab IDs round-trip through a numeric pick and a bound read after window reordering", () => {
    // Arrange
    const chrome = browser([[{ id: "15324" }], [{ id: "22987" }]]);
    // Act
    const chosen = chrome.run("pick");
    chrome.windows.reverse();
    const refreshed = chrome.run("read", chosen.tabID);
    // Assert
    assert.equal(chosen.tabID, 15324);
    assert.equal(refreshed.tabID, 15324);
    assert.equal(refreshed.account, "fixture-15324");
    assert.deepEqual(chrome.events, ["reload 15324", "sample 15324", "reload 15324", "sample 15324"]);
});

test("Open Personal Usage selects a bound string-ID tab instead of its window's active tab", () => {
    // Arrange
    const chrome = browser([[{ id: "7" }], [{ id: "21", url: other }, { id: "32" }]]);
    // Act
    const result = chrome.run("open", 32);
    // Assert
    assert.equal(result, "opened");
    assert.deepEqual(chrome.events, ["select 32", "front 1 1", "activate"]);
});

test("restored Open confirms the current owner before selecting or focusing a background tab", () => {
    // Arrange
    const chrome = browser([[{ id: 9 }], [{ id: 6, url: other }, { id: 7 }]]);

    // Act
    const changed = chrome.run("open", 7, "previous-owner");

    // Assert
    assert.equal(changed.state, "chooseTab");
    assert.deepEqual(chrome.events.filter(event => !event.startsWith("sample")), []);
    assert.deepEqual([...new Set(chrome.scriptExecutions)], [7]);
    assert.equal(chrome.run("open", 7, "fixture-7"), "opened");
    assert.deepEqual(chrome.events.filter(event => !event.startsWith("sample")), ["select 7", "front 1 1", "activate"]);
    const signIn = browser([[{ id: 7, url: "https://github.com/login" }]]);
    assert.equal(signIn.run("open", 7, "fixture-7"), "opened");
    assert.deepEqual(signIn.scriptExecutions, []);
});

test("a tab ID larger than the safe integer range cannot be published or silently ignored", () => {
    // Arrange
    const chrome = browser([[{ id: "9007199254740993" }, { id: "32" }]]);
    // Act
    const result = chrome.run("check");
    // Assert
    assert.equal(result.state, "unavailable");
    assert.equal(result.tabID, undefined);
    assert.deepEqual(chrome.events, []);
});

test("a restored Open withholds focus and keeps the user's tab if the selected document or account changes during selection", () => {
    for (const [nextOwner, sameDocument] of [["fixture-7", false], ["changed-owner", true]]) {
        // Arrange a confirmed dashboard behind another tab. Only the selected document is inspected.
        const chrome = browser([[{ id: 9 }], [{ id: 6, url: other }, { id: 7, replaceAfterSample: nextOwner, sameDocument }]]);

        // Act
        const opened = chrome.run("open", 7, "fixture-7");

        // Assert
        assert.equal(opened.state, "chooseTab");
        assert.deepEqual([...new Set(chrome.scriptExecutions)], [7]);
        assert.deepEqual(chrome.panelReads, []);
        assert.equal(chrome.events.some(event => event === "activate" || event.startsWith("front ")), false);
        // The rejected Open hands the background window back to the tab that was active before it.
        assert.deepEqual(chrome.events.filter(event => event.startsWith("select ")), ["select 7", "select 6"]);
        assert.equal(chrome.windows[1].activeTab.id(), 6);
    }
});

test("a restored Open keeps the user's tab when Chrome detaches the selected tab after selection", () => {
    // Arrange a confirmed dashboard whose final owner check fails because Chrome detached the tab.
    const chrome = browser([[{ id: 9 }], [{ id: 6, url: other }, { id: 7 }]]);
    const [selected] = chrome.windows[1].tabs.whose({ id: "7" })();
    const execute = selected.execute;
    let executions = 0;
    selected.execute = request => {
        if (++executions === 2) throw Object.assign(new Error("Invalid object"), { errorNumber: -1728 });
        return execute(request);
    };

    // Act
    const opened = chrome.run("open", 7, "fixture-7");

    // Assert
    assert.equal(opened.state, "chooseTab");
    assert.equal(chrome.events.includes("activate"), false);
    assert.deepEqual(chrome.events.filter(event => event.startsWith("select ")), ["select 7", "select 6"]);
    assert.equal(chrome.windows[1].activeTab.id(), 6);
});

test("Open selects the chosen tab by its latest index after the owner check", () => {
    // Arrange a two-tab window that is reordered while the owner is being checked.
    const chrome = browser([[{ id: 9 }], [{ id: 6, url: other }, { id: 7, reorderAfterSample: true }]]);
    // Act
    const result = chrome.run("open", 7, "fixture-7");
    // Assert
    assert.equal(result, "opened");
    assert.deepEqual(chrome.events.filter(event => !event.startsWith("sample")), ["select 7", "front 1 1", "activate"]);
    assert.deepEqual([...new Set(chrome.scriptExecutions)], [7]);
});

test("Open resumes a stable inline sign-in on the pinned official document and withholds changed or unverified states", () => {
    const signin = { state: "signin" };
    const scope = { state: "scope" };
    const ready = { state: "ready" };
    for (const [readings, succeeds] of [[[signin], true], [[signin, scope], false], [[signin, ready], false], [[scope], false]]) {
        const chrome = browser([[{ id: 9 }], [{ id: 6, url: other }, { id: 7, readings }]]);
        const result = chrome.run("open", 7, "fixture-7");
        assert.equal(result.state || result, succeeds ? "opened" : "chooseTab");
        assert.equal(chrome.events.includes("activate"), succeeds);
        assert.deepEqual(chrome.panelReads, []);
        assert.deepEqual([...new Set(chrome.scriptExecutions)], [7]);
    }
});

test("bound reads send the selected owner into every document and an explicit pick can select a new owner", () => {
    for (const action of ["read", "check"]) {
        // Arrange and act
        const chrome = browser([[{ id: 7 }]]);
        const changed = chrome.run(action, 7, "different-owner");

        // Assert
        assert.equal(changed.state, "chooseTab");
        assert.deepEqual(chrome.panelReads, []);
        assert.equal(chrome.run(action, 7, "fixture-7").rate.hourly, 10);
        assert.equal(chrome.run("pick", 7, "different-owner").account, "fixture-7");
    }
});

test("the bound tab resumes only supported CodeRabbit and GitHub sign-in destinations without reading their contents", () => {
    const supported = [
        "https://app.coderabbit.ai", "https://app.coderabbit.ai/?next=usage",
        "https://app.coderabbit.ai/login", "https://app.coderabbit.ai/sign-in", "https://app.coderabbit.ai/signin",
        "https://app.coderabbit.ai/auth/github/callback", "https://app.coderabbit.ai/api/auth/signin/github",
        "https://app.coderabbit.ai/api/auth/callback/github", "https://github.com/login/oauth/authorize",
        "https://github.com/session", "https://github.com:443/sessions/two-factor/app"
    ];
    const unrelated = [
        "https://docs.coderabbit.ai/", "https://app.coderabbit.ai.evil.invalid/login",
        "https://app.coderabbit.ai/not-signin", "https://app.coderabbit.ai/logins",
        "https://app.coderabbit.ai/api/auth/callback-helper/github", "https://app.coderabbit.ai/api/auth/signin",
        "https://github.com:8443/login", "https://github.com/settings", "https://github.com/sessions-extra",
        "https://app.coderabbit.ai@other.invalid/login"
    ];
    for (const [addresses, accepted] of [[supported, true], [unrelated, false]]) {
        for (const url of addresses) {
            const chrome = browser([[{ id: 8 }], [{ id: 7, url }]]);
            assert.equal(chrome.run("check", 7, "fixture-7").state, accepted ? "signin" : "chooseTab", url);
            const opened = chrome.run("open", 7, "fixture-7");
            assert.equal(opened.state || opened, accepted ? "opened" : "chooseTab", url);
            assert.deepEqual(chrome.scriptExecutions, [], url);
        }
    }
});

test("a closed bound tab cannot fall back to the only other profile", () => {
    // Arrange
    const chrome = browser([[{ id: 22 }]]);
    // Act
    const missing = chrome.run("check", 11);
    const opened = chrome.run("open", 11);
    // Assert
    assert.equal(missing.state, "chooseTab");
    assert.equal(opened.state, "chooseTab");
    assert.deepEqual(chrome.events, []);
    assert.deepEqual(chrome.urlReads, []);
    assert.deepEqual(chrome.scriptExecutions, []);
});

for (const [description, frontURL] of [["another profile is signed in", personal], ["no dashboard tab is open", other]]) {
    test("Open Personal Usage resumes the bound sign-in when " + description, () => {
        // Arrange
        const chrome = browser([[{ id: 7, url: frontURL }],
            [{ id: 20, url: other }, { id: "11", url: "https://github.com/login" }]]);

        // Act
        const check = chrome.run("check", 11);
        const opened = chrome.run("open", 11);

        // Assert
        assert.equal(check.state, "signin");
        assert.equal(opened, "opened");
        assert.deepEqual(chrome.events, ["select 11", "front 1 1", "activate"]);
        assert.deepEqual([...new Set(chrome.urlReads)], ["11"]);
        assert.deepEqual(chrome.scriptExecutions, []);
        // Once the provider returns, the next check reads the same tab without a new selection.
        chrome.windows[1].activeTab.navigate(personal);
        const signedIn = chrome.run("check", 11);
        assert.equal(signedIn.tabID, 11);
        assert.equal(signedIn.account, "fixture-11");
    });
}

for (const [action, address] of [
    ["read", "https://app.coderabbit.ai/login?next=personal"],
    ["check", "https://app.coderabbit.ai/signin"],
    ["check", "https://github.com/login"]
]) {
    test(action + " recognizes the bound tab at " + address + " without reading any page contents", () => {
        // Arrange
        const chrome = browser([[{ id: 7 }], [{ id: "11", url: address }, { id: 22, url: other }]]);
        // Act
        const result = chrome.run(action, 11);
        // Assert
        assert.equal(result.state, "signin");
        assert.equal(result.tabID, undefined);
        assert.deepEqual(chrome.urlReads, ["11"]);
        assert.deepEqual(chrome.scriptExecutions, []);
    });
}

test("an unrelated site in the bound tab requests a new selection without inspecting any page", () => {
    // Arrange
    const chrome = browser([[{ id: 7 }], [{ id: 11, url: other }]]);
    // Act
    const result = chrome.run("check", 11);
    // Assert
    assert.equal(result.state, "chooseTab");
    assert.deepEqual(chrome.urlReads, [11]);
    assert.deepEqual(chrome.scriptExecutions, []);
    const opened = chrome.run("open", 11);
    assert.equal(opened.state, "chooseTab");
    assert.deepEqual(chrome.events, []);
});

test("opening a closed binding requests tab selection without activating the unrelated front tab", () => {
    // Arrange
    const chrome = browser([[{ id: 7, url: other }], [{ id: 22 }]]);
    // Act
    const open = chrome.run("open", 11);
    const nextRead = chrome.run("check", 11);
    // Assert
    assert.equal(open.state, "chooseTab");
    assert.equal(nextRead.state, "chooseTab");
    assert.deepEqual(chrome.events, []);
});

test("a different active tab during Open cannot be inspected or confirmed as the selected sign-in", () => {
    // Arrange
    const chrome = browser([[{ id: 20, url: "https://github.com/login" }, { id: 11 }]]);
    const window = chrome.windows[0];
    const active = Object.getOwnPropertyDescriptor(window, "activeTab").get;
    let first = true;
    Object.defineProperty(window, "activeTab", { get() {
        const tab = active.call(window);
        if (first) {
            first = false;
            window.activeTabIndex = 1;
        }
        return tab;
    } });

    // Act
    const result = chrome.run("open", 11);

    // Assert
    assert.equal(result.state, "chooseTab");
    assert.equal(chrome.urlReads.includes(20), false);
    assert.equal(chrome.events.includes("activate"), false);
});

test("the personal URL with both trailing slash and self query is readable without admitting other views", () => {
    // Arrange
    const url = "https://app.coderabbit.ai/dashboard/review-capacity/?view=my";
    const chrome = browser([[{ id: 12, url: url + "&user=other" }, { id: 13, url }, { id: 14, url: url + "#other" }]]);

    // Act
    const result = chrome.run("check");

    // Assert
    assert.equal(result.state, "ready");
    assert.equal(result.tabID, 13);
    assert.deepEqual([...new Set(chrome.urlReads)], [13]);
});

test("choosing an unrelated front tab cannot select a personal page in a different window", () => {
    // Arrange
    const chrome = browser([[{ id: 11, url: other }], [{ id: 22 }]]);
    // Act
    const result = chrome.run("pick");
    // Assert
    assert.equal(result.state, "chooseTab");
    assert.deepEqual(chrome.events, []);
});

test("choosing the current tab with incognito in front never binds a background account", () => {
    // Arrange
    const chrome = browser([[{ id: 99 }], [{ id: 11 }]], ["incognito", "normal"]);
    // Act
    const result = chrome.run("pick");
    // Assert
    assert.equal(result.state, "chooseTab");
    assert.equal(result.tabID, undefined);
    assert.deepEqual(chrome.events, []);
});

test("no eligible personal tab shows recovery and leaves the inspected teammate tab untouched", () => {
    // Arrange
    const chrome = browser([[{ id: 11, url: personal + "&user=teammate" }]]);
    // Act
    const result = chrome.run("read");
    // Assert
    assert.equal(result.state, "unavailable");
    assert.match(result.message, /Open Personal Usage/);
    assert.deepEqual(chrome.events, []);
});

test("a recent official document is rechecked in the background without moving the active tab", () => {
    // Arrange
    const chrome = browser([[{ id: 11, url: other }, { id: 22, age: 59_999 }]]);
    // Act
    const result = chrome.run("check");
    // Assert
    assert.equal(result.reusedDocument, true);
    assert.equal(result.tabID, 22);
    assert.equal(chrome.windows[0].activeTab.id(), 11);
    assert.deepEqual(chrome.events, ["sample 22"]);
});

test("unchanged figures keep the same document identifier until the dashboard itself reloads", () => {
    // Arrange
    const chrome = browser([[{ id: 11, age: 1000 }]]);
    // Act
    const first = chrome.run("check", 11);
    const refreshed = chrome.run("read", 11);
    const reopened = chrome.run("check", 11);
    // Assert
    assert.equal(first.documentTimeOrigin, 999_000);
    assert.ok(Number.isFinite(refreshed.documentTimeOrigin) && refreshed.documentTimeOrigin > first.documentTimeOrigin);
    assert.equal(reopened.documentTimeOrigin, refreshed.documentTimeOrigin);
    assert.equal(reopened.reusedDocument, true);
    assert.deepEqual(first.rate, reopened.rate);
});

for (const age of [60_000, -5000]) {
    test("a document aged " + age + " milliseconds must reload before reporting fresh figures", () => {
        // Arrange
        const chrome = browser([[{ id: 11 }, { id: 22, age }]]);
        // Act
        const result = chrome.run("check", 22);
        // Assert
        assert.equal(result.tabID, 22);
        assert.equal(result.reusedDocument, undefined);
        assert.deepEqual(chrome.events, ["reload 22", "sample 22"]);
        assert.equal(chrome.windows[0].activeTab.id(), 11);
    });
}

test("leaving the official page while the sample is being read discards its figures", () => {
    // Arrange
    const chrome = browser([[{ id: 11, afterSample: other }]]);
    // Act
    const result = chrome.run("check", 11);
    // Assert
    assert.equal(result.state, "chooseTab");
    assert.equal(result.rate, undefined);
    assert.deepEqual(chrome.events, ["sample 11"]);
});

test("refresh does not reload or read an unrelated page opened after the first document check", () => {
    // Arrange
    const chrome = browser([[{ id: 11, afterPreflight: other }]]);
    // Act
    const result = chrome.run("read", 11);
    // Assert
    assert.equal(result.state, "chooseTab");
    assert.deepEqual(chrome.events, []);
});

test("a newer official document already loaded by Chrome is sampled without another reload", () => {
    // Arrange
    const chrome = browser([[{ id: 11, afterPreflight: personal }]]);
    // Act
    const result = chrome.run("read", 11);
    // Assert
    assert.equal(result.tabID, 11);
    assert.deepEqual(chrome.events, ["sample 11"]);
});

for (const action of ["read", "check", "pick"]) {
    test(action + " reloads a restored history document before publishing its figures", () => {
        // Arrange
        const chrome = browser([[{ id: 11, afterPreflight: personal, restoredAge: 600_000 }]]);
        // Act
        const result = chrome.run(action, 11);
        // Assert
        assert.equal(result.state, "ready");
        assert.equal(result.reusedDocument, undefined);
        assert.deepEqual(chrome.events, ["reload 11", "sample 11"]);
    });
}

test("an intervening history entry created after the original document still requires a fresh read", () => {
    // Arrange
    const chrome = browser([[{ id: 11, age: 120_000, afterPreflight: personal, restoredAge: 90_000 }]]);
    // Act
    const result = chrome.run("read", 11);
    // Assert
    assert.equal(result.state, "ready");
    assert.deepEqual(chrome.events, ["reload 11", "sample 11"]);
});

test("a same-URL document replacing the sampled account is re-read before publishing its figures", () => {
    // Arrange
    const chrome = browser([[{ id: 11, replaceAfterSample: "replacement-account" }]]);
    // Act
    const result = chrome.run("check", 11);
    // Assert
    assert.equal(result.account, "replacement-account");
    assert.equal(result.tabID, 11);
    assert.equal(result.documentTimeOrigin, 1_000_001);
    assert.equal(result.reusedDocument, undefined);
    assert.deepEqual(chrome.events, ["sample 11", "sample 11"]);
});

for (const action of ["check", "read", "pick"]) {
    test(action + " withholds a complete sample if the personal account changes before release in the same document", () => {
        // Arrange
        const changed = browser([[{ id: 7, replaceAfterSample: "replacement-owner", sameDocument: true }]]);
        const stable = browser([[{ id: 7 }]]);
        // Act
        const withheld = changed.run(action, 7, "fixture-7");
        const ready = stable.run(action, 7, "fixture-7");
        // Assert
        assert.equal(withheld.state, "chooseTab");
        assert.equal(withheld.account, undefined);
        assert.equal(withheld.rate, undefined);
        assert.equal(withheld.activity, undefined);
        assert.deepEqual(changed.panelReads, [7]);
        assert.deepEqual(changed.scopeChecks, [7]);
        assert.equal(ready.state, "ready");
        assert.equal(ready.account, "fixture-7");
        assert.equal(ready.rate.hourly, 10);
        assert.deepEqual(stable.panelReads, [7]);
        assert.deepEqual(stable.scopeChecks, [7]);
    });
}

for (const [condition, loadingPolls, scopeChangeAt] of [
    ["settled", 0, { elapsed: 4500, organization: "another-organization" }],
    ["deadline", 60, { elapsed: 24000, account: "replacement-owner" }],
]) {
    test("the " + condition + " partial requires the same organization and owner at its final scope-only check", () => {
        // Arrange and act
        const loading = { state: "loading", rate: null, activity: null };
        const partial = { state: "ready", rate: { hourly: 7 }, activity: null };
        const readings = [...Array(loadingPolls).fill(loading), partial];
        const chrome = browser([[{ id: 7, readings, scopeChangeAt }]]);
        const result = chrome.run("check", 7, "fixture-7");
        // Assert the terminal probe is identity-only and forwards no former owner's figures.
        assert.equal(result.state, "chooseTab");
        assert.equal(result.rate, undefined);
        assert.equal(result.activity, undefined);
        assert.deepEqual(chrome.scopeChecks, [7]);
    });
}

test("an inline sign-in appearing after extraction returns sign-in recovery without figures", () => {
    const full = { state: "ready", rate: { hourly: 7 }, activity: { days: [] } };
    const chrome = browser([[{ id: 7, readings: [full, { state: "signin" }] }]]);
    const result = chrome.run("check", 7, "fixture-7");
    assert.equal(result.state, "signin");
    assert.equal(result.rate, undefined);
    assert.equal(result.activity, undefined);
    assert.deepEqual(chrome.panelReads, [7]);
    assert.deepEqual(chrome.scopeChecks, [7]);
});

test("disabled Chrome JavaScript and denied macOS Automation name their distinct settings", () => {
    // Arrange
    const javascript = browser([[{ id: 11, error: new Error("JavaScript from Apple Events is turned off") }]]);
    const denied = Object.assign(new Error("Not authorized"), { errorNumber: -1743 });
    const automation = browser([[{ id: 22, error: denied }]]);
    // Act
    const scriptFailure = javascript.run("check");
    const deniedFailure = automation.run("check");
    // Assert
    assert.equal(scriptFailure.state, "unavailable");
    assert.match(scriptFailure.message, /View → Developer/);
    assert.equal(deniedFailure.state, "unavailable");
    assert.match(deniedFailure.message, /Privacy & Security → Automation/);
});

// /gstack-ship coverage audit
// Value: protects=Chrome waits for a late panel, preserves a verified partial, and times out a page still loading;
// fails_when=a partial publishes before hydration or a page still loading yields usage;
// why_new=the existing bridge fixtures always return both panels immediately;
// seam=none; no_claim=the bridge uses synthetic Chrome windows and a simulated clock.
test("Chrome reports the fullest verified reading that finishes loading before its deadline", () => {
    // Arrange
    const rate = { hourly: 7, used: 1, threshold: 10, percent: 10 };
    const day = { date: "2026-11-23", within: 2, limited: 1, credits: 0 };
    const activity = { period: "Nov 23", timezone: "UTC", days: [day] };
    const partial = { state: "ready", rate, activity: null };
    const complete = { state: "ready", rate, activity };
    const loading = { state: "loading", rate: null, activity: null };
    const lateChart = browser([[{ id: 11, readings: [partial, complete] }]]);
    const missingChart = browser([[{ id: 12, readings: [partial] }]]);
    const stillLoading = browser([[{ id: 13, readings: [loading] }]]);

    // Act
    const full = lateChart.run("check");
    const settled = missingChart.run("check");
    const timeout = stillLoading.run("check");

    // Assert
    assert.equal(full.state, "ready");
    assert.deepEqual(full.activity.days, [{ date: "2026-11-23", within: 2, limited: 1, credits: 0 }]);
    assert.equal(settled.state, "ready");
    assert.equal(settled.rate.hourly, 7);
    assert.equal(settled.activity, null);
    assert.equal(timeout.state, "unavailable");
    assert.match(timeout.message, /didn’t finish loading/);
    assert.equal(timeout.rate, undefined);
});

test("only Open Personal Usage switches Chrome to the bound background tab", () => {
    // Arrange
    const chrome = browser([[{ id: 11 }], [{ id: 20, url: other }, { id: 22 }]]);
    // Act
    const result = chrome.run("open", 22);
    // Assert
    assert.equal(result, "opened");
    assert.deepEqual(chrome.events, ["select 22", "front 1 1", "activate"]);
});

test("Chrome publishes the verified refill rate that appears just before its final chart poll", () => {
    // Arrange: the dashboard does not expose a rate until the last three seconds.
    const loading = { state: "loading", rate: null, activity: null };
    const rateOnly = { state: "ready", rate: { hourly: 7 }, activity: null };
    const dashboard = browser([[{ id: 11, readings: [...Array(60).fill(loading), rateOnly] }]]);

    // Act
    const result = dashboard.run("check");

    // Assert
    assert.equal(result.state, "ready");
    assert.equal(result.rate.hourly, 7);
    assert.equal(result.activity, null);
    assert.equal(result.tabID, 11);
});

test("Chrome withholds an earlier partial when the dashboard returns to loading at the deadline", () => {
    // Arrange: the previously identified page no longer yields personal data on the terminal poll.
    const loading = { state: "loading", rate: null, activity: null };
    const rateOnly = { state: "ready", rate: { hourly: 7 }, activity: null };
    const dashboard = browser([[{ id: 12, readings: [...Array(60).fill(loading), ...Array(6).fill(rateOnly), loading] }]]);

    // Act
    const result = dashboard.run("check");

    // Assert
    assert.deepEqual(dashboard.deliveries,
        [...Array(60).fill("loading"), ...Array(6).fill("ready"), ...Array(4).fill("loading")]);
    assert.equal(result.state, "unavailable");
    assert.equal(result.rate, undefined);
});

test("Chrome withholds an earlier partial when the dashboard loses its owner at the deadline", () => {
    // Arrange: the terminal poll still renders a rate, but the page no longer identifies its signed-in owner.
    const loading = { state: "loading", rate: null, activity: null };
    const rateOnly = { state: "ready", rate: { hourly: 7 }, activity: null };
    const ownerless = { ...rateOnly, dropIdentity: true };
    const dashboard = browser([[{ id: 12, readings: [...Array(60).fill(loading), ...Array(6).fill(rateOnly), ownerless] }]]);

    // Act
    const result = dashboard.run("check");

    // Assert
    assert.deepEqual(dashboard.deliveries,
        [...Array(60).fill("loading"), ...Array(6).fill("ready"), ...Array(4).fill("ownerless")]);
    assert.equal(result.state, "chooseTab");
    assert.equal(result.rate, undefined);
    assert.equal(result.account, undefined);
});


test("Chrome can return to the selected GitHub two-factor sign-in tab", () => {
    // Arrange
    const dashboard = browser([[{ id: 23, url: "https://github.com/sessions/two-factor/app" }]]);

    // Act
    const check = dashboard.run("check", 23);
    const open = dashboard.run("open", 23);

    // Assert
    assert.equal(check.state, "signin");
    assert.equal(open, "opened");
    assert.equal(dashboard.events.includes("activate"), true);
});
