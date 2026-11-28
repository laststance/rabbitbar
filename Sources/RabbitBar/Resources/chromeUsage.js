// Run by osascript using JavaScript for Automation. Chrome renders the official dashboard.
ObjC.import("Foundation");

const usagePage = "https://app.coderabbit.ai/dashboard/review-capacity";
const personalPage = usagePage + "?view=my";
const personalURLs = [personalPage, usagePage, usagePage + "/", usagePage + "/?view=my"];
const chooseMessage = "Open or select Personal Usage in your intended Chrome profile, then choose Use Current Chrome Tab in RabbitBar.";
const openMessage = "Open Personal Usage in your signed-in Chrome profile, leave its tab open, then reopen the rabbit.";
const signInMessage = "Sign in to CodeRabbit in Chrome with 1Password, then reopen the rabbit.";
const javascriptMessage = "Check View → Developer → Allow JavaScript from Apple Events in Google Chrome, then refresh.";
const allowedInPage = JSON.stringify(personalURLs) + ".includes(location.href)";

function notice(state, message) {
    return JSON.stringify({ state, message });
}

/** Match the official CodeRabbit and GitHub sign-in routes also recognized by the App Window. */
function isSignInDestination(address) {
    const match = /^https:\/\/(app\.coderabbit\.ai|github\.com)(?::443)?(\/[^?#]*)?(?:[?#].*)?$/i.exec(address);
    if (!match) return false;
    const path = (match[2] || "/").toLowerCase();
    if (match[1].toLowerCase() === "github.com") return /^\/(?:login|sessions?)(?:\/|$)/.test(path);
    return path === "/" || /^\/(?:login|sign-?in|auth)(?:\/|$)/.test(path) || /^\/api\/auth\/(?:signin|callback)\//.test(path);
}

/** Chrome may expose a decimal string through Apple Events. Swift and every binding comparison use its integer value. */
function chromeTabID(value) {
    if (typeof value !== "number" && (typeof value !== "string" || !/^[0-9]+$/.test(value))) return null;
    const integer = Number(value);
    return Number.isSafeInteger(integer) && integer > 0 ? integer : null;
}

/** Match only official Personal Usage URLs in normal windows. Chrome's filters keep other tabs' URLs private. */
function dashboardTabs(windows) {
    const matches = [];
    const seen = new Set();
    for (const window of windows) {
        for (const url of personalURLs) {
            const tabs = window.tabs.whose({ url })();
            for (const tab of tabs) {
                const id = chromeTabID(tab.id());
                // Dropping an unidentifiable match could silently select a different person's only remaining tab.
                if (id === null) throw new Error("Chrome reported an invalid tab ID.");
                // A navigation between URL queries must not count one tab twice.
                if (!seen.has(id)) { seen.add(id); matches.push({ window, tab, id }); }
            }
        }
    }
    return matches;
}

/** Find only the previously selected tab, even if a sign-in redirect changed its URL before Refresh. */
function boundTab(windows, id) {
    for (const window of windows) {
        // Chrome's Apple Events dictionary declares the tab ID filter as text.
        const [tab] = window.tabs.whose({ id: String(id) })();
        if (tab && chromeTabID(tab.id()) === id) return { window, tab, id };
    }
    return null;
}

/**
 * Opens the selected dashboard or its sign-in in place when RabbitBar brings Chrome forward.
 * @param {number} pinned - A previously selected tab ID, or zero to find or create a dashboard.
 */
function openDashboard(chrome, windows, pinned, expectedOwner, readerPath) {
    // A pinned sign-in no longer matches a dashboard URL. Look it up by ID and leave other profiles untouched.
    const matches = pinned ? [] : dashboardTabs(windows);
    const bound = pinned ? boundTab(windows, pinned) : matches.length === 1 ? matches[0] : null;
    if (pinned && !bound) return notice("chooseTab", chooseMessage);
    const canFocus = url => personalURLs.includes(url) || (pinned !== 0 && isSignInDestination(url));
    let window = bound?.window || windows[0];
    if (!window) {
        window = chrome.Window();
        chrome.windows.push(window);
        window.activeTab.url = personalPage;
    } else if (!bound && !matches.length) {
        window.tabs.push(chrome.Tab({ url: personalPage }));
    } else {
        let scopeScript;
        let verifiedDocument;
        let restoreID = null;
        // A rejected Open returns the window to the tab the user had selected before RabbitBar changed it.
        const decline = () => {
            if (restoreID !== null && restoreID !== bound?.id) {
                const previous = window.tabs.id().findIndex(value => chromeTabID(value) === restoreID);
                if (previous >= 0) window.activeTabIndex = previous + 1;
            }
            return notice("chooseTab", chooseMessage);
        };
        if (bound) {
            const url = bound.tab.url();
            if (!canFocus(url)) return notice("chooseTab", chooseMessage);
            // A restored tab may now belong to someone else. Verify its own dashboard before selecting it.
            if (expectedOwner && personalURLs.includes(url)) {
                const reader = loadReader(readerPath);
                if (!reader) return notice("chooseTab", chooseMessage);
                scopeScript = "(() => { if (location.href !== " + JSON.stringify(url) + ") return ''; " +
                    "const scopeOnly = true; const expectedAccount = " + JSON.stringify(expectedOwner) + "; const value = " + reader +
                    "; const verified = value.state === 'signin' || (value.state === 'ready' && " +
                    "value.organization === 'laststance' && value.account === expectedAccount); const time = performance.timeOrigin; " +
                    "return verified && Number.isFinite(time) && time > 0 ? JSON.stringify([value.state, time]) : ''; })()";
                verifiedDocument = bound.tab.execute({ javascript: scopeScript });
                if (typeof verifiedDocument !== "string" || !verifiedDocument || verifiedDocument === "missing value" || bound.tab.url() !== url) {
                    return notice("chooseTab", chooseMessage);
                }
            }
            // Tabs may be reordered while the page confirms its owner. Resolve the chosen ID immediately before selection.
            const index = window.tabs.id().findIndex(value => chromeTabID(value) === bound.id);
            if (index < 0) return notice("chooseTab", chooseMessage);
            // Read the index rather than activeTab so restoring adds no extra inspection of the tab itself.
            restoreID = chromeTabID(window.tabs.id()[window.activeTabIndex() - 1]);
            window.activeTabIndex = index + 1;
        }
        try {
            const activeID = chromeTabID(window.activeTab.id());
            const target = bound || matches.find(item => item.id === activeID);
            // Chrome can change activeTab between Apple Events. Inspect only the chosen ID, then confirm it still has focus.
            const selected = target?.id === activeID ? boundTab([window], target.id) : null;
            if (!selected) return decline();
            const finalURL = selected.tab.url();
            if (!canFocus(finalURL)) return decline();
            // The same tab can finish another navigation or switch owners between selection and foregrounding.
            if (expectedOwner && (scopeScript || personalURLs.includes(finalURL))) {
                if (!scopeScript || !personalURLs.includes(finalURL) ||
                    selected.tab.execute({ javascript: scopeScript }) !== verifiedDocument) return decline();
            }
            if (chromeTabID(window.activeTab.id()) !== selected.id) return decline();
        } catch (error) {
            // A failed Apple Event after selection also hands the window back. The original error still decides the notice.
            try { decline(); } catch { /* The window may be gone; report the first failure. */ }
            throw error;
        }
    }
    window.index = 1;
    chrome.activate();
    return "opened";
}

function failure(error) {
    const details = String(error);
    const number = Number(error.errorNumber);
    if (number === -1743 || /not authorized|not permitted to send apple events/i.test(details)) {
        return notice("unavailable", "Allow RabbitBar to use Google Chrome in System Settings → Privacy & Security → Automation, then refresh.");
    }
    if (/JavaScript.*Apple Events|executing JavaScript.*disabled|JavaScript.*turned off/i.test(details)) {
        return notice("unavailable", javascriptMessage);
    }
    // Chrome can close or detach the tab between any two Apple Events.
    if (number === -1728 || /invalid (?:object|index)|object (?:not found|does not exist)/i.test(details)) {
        return notice("chooseTab", chooseMessage);
    }
    return notice("unavailable", "Couldn’t read Personal Usage in Chrome. Open the dashboard and refresh.");
}

/** Return a recovery action when the tab's current URL leaves the self-scoped dashboard. */
function redirected(url) {
    if (personalURLs.includes(url)) return null;
    if (isSignInDestination(url)) {
        return notice("signin", signInMessage);
    }
    return notice("chooseTab", chooseMessage);
}

/** Before publishing figures, confirm their signed-in owner in the same final document check used by the polling loop. */
function confirmDocument(tab, url, documentTime, reader, sampleToPublish) {
    const sameDocument = "location.href === " + JSON.stringify(url) + " && performance.timeOrigin === " + JSON.stringify(documentTime);
    if (!sampleToPublish) return tab.execute({ javascript: sameDocument + " ? 'current' : 'changed'" });
    const { account, organization } = sampleToPublish;
    if (!account || organization !== "laststance") return "chooseTab";
    // A client-side account switch preserves both URL and timeOrigin. Recheck scope without inspecting either figure.
    return tab.execute({ javascript: `(() => {
        if (!(${sameDocument})) return 'changed';
        const scopeOnly = true;
        const expectedAccount = ${JSON.stringify(account)};
        const scope = ${reader};
        if (scope.state === 'signin') return 'signin';
        return scope.state === 'ready' && scope.account === expectedAccount && scope.organization === 'laststance' ? 'current' : 'chooseTab';
    })()` });
}

/** Read a specific tab in place. Refresh waits for a new document; check can reuse a verified young one. */
function readTab(source, reader, action, expectedOwner) {
    const { tab, id } = source;
    if (chromeTabID(tab.id()) !== id) return notice("chooseTab", chooseMessage);
    const startRedirect = redirected(tab.url());
    if (startRedirect) return startRedirect;

    const startedAt = Date.now();
    const before = Number(tab.execute({ javascript: allowedInPage + " ? String(performance.timeOrigin) : ''" }));
    if (!Number.isFinite(before) || before <= 0) {
        return redirected(tab.url()) || notice("unavailable", javascriptMessage);
    }
    const reuse = action === "check" && !tab.loading();
    // A history restoration preserves timeOrigin. Check freshness, origin and reload in the same document.
    const readPage = `(lastReloaded => {
        if (!(${allowedInPage})) return '';
        const documentTime = performance.timeOrigin;
        if (!Number.isFinite(documentTime) || documentTime <= 0) return '';
        const age = Date.now() - documentTime;
        const initial = documentTime === ${before};
        const recentInitial = ${reuse} && initial && age >= 0 && age < 60000;
        const createdDuringRead = !initial && documentTime >= ${startedAt} && age > -1;
        if (!recentInitial && !createdDuringRead) {
            if (documentTime === lastReloaded) return '';
            location.reload();
            return JSON.stringify({ reloading: documentTime });
        }
        const expectedAccount = ${JSON.stringify(expectedOwner || null)};
        return JSON.stringify({ documentTime, sample: ${reader} });
    })`;
    let lastReloaded = null;
    const deadline = Date.now() + 24000;
    let previous;
    let stableSince = 0;
    // At the deadline sample the current tab once more. A previous partial can belong to an older document.
    let finalPoll = false;
    while (!finalPoll) {
        finalPoll = Date.now() >= deadline;
        if (chromeTabID(tab.id()) !== id) return notice("chooseTab", chooseMessage);
        const url = tab.url();
        const redirect = redirected(url);
        if (redirect) return redirect;
        if (!tab.loading()) {
            const raw = tab.execute({ javascript: readPage + "(" + lastReloaded + ")" });
            const packet = raw && raw !== "missing value" ? JSON.parse(raw) : null;
            if (Number.isFinite(packet?.reloading)) lastReloaded = packet.reloading;
            // Only accept the document that was just sampled, in that same still-eligible tab.
            if (packet?.sample && chromeTabID(tab.id()) === id && tab.url() === url && !tab.loading()) {
                const { documentTime, sample } = packet;
                const signature = [documentTime, sample.state, sample.account, sample.organization, !!sample.rate, !!sample.activity].join("|");
                if (previous !== signature) { previous = signature; stableSince = Date.now(); }
                const complete = sample.state === "ready" && sample.rate && sample.activity;
                const settled = sample.state !== "loading" && Date.now() - stableSince >= 4500;
                const verifiedPartial = finalPoll && sample.state === "ready" && (sample.rate || sample.activity);
                const publish = complete || settled || verifiedPartial;
                const confirmation = confirmDocument(tab, url, documentTime, reader, publish && sample.state === "ready" ? sample : null);
                if (confirmation === "chooseTab") return notice("chooseTab", chooseMessage);
                if (confirmation === "signin") return notice("signin", signInMessage);
                if (confirmation !== "current") {
                    previous = undefined;
                    if (!finalPoll) delay(0.35);
                    continue;
                }
                if (sample.state === "signin" || sample.state === "chooseTab") return JSON.stringify(sample);
                if (publish) {
                    if (sample.state === "ready") {
                        sample.documentTimeOrigin = documentTime;
                        sample.tabID = id;
                        if (reuse && documentTime === before) sample.reusedDocument = true;
                    }
                    return JSON.stringify(sample);
                }
            }
        }
        if (!finalPoll) delay(0.35);
    }
    return notice("unavailable", "The dashboard didn’t finish loading. Open Personal Usage in Chrome and refresh.");
}

/** Load the bundled official-page reader for a usage sample or a scope-only Open check. */
function loadReader(path) {
    const reader = ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(path, $.NSUTF8StringEncoding, null));
    return typeof reader === "string" && reader.trim() ? reader : null;
}

function run(args) {
    try {
        const action = args[0];
        if (!["read", "check", "pick", "open"].includes(action)) return notice("unavailable", "Unknown Chrome action.");
        const chrome = Application("com.google.Chrome");
        if (!chrome.running() && action !== "open") return notice("unavailable", openMessage);
        const rawPin = args[2] || "0";
        let pinned = rawPin === "0" ? 0 : chromeTabID(rawPin);
        let windows;
        if (action === "pick") {
            // Ask only for the front window's mode before inspecting any tab. Incognito must never select a background profile.
            const [front] = chrome.windows.whose({ index: 1 })();
            if (!front || front.mode() !== "normal") return notice("chooseTab", chooseMessage);
            pinned = chromeTabID(front.activeTab.id());
            windows = [front];
        } else {
            windows = chrome.windows.whose({ mode: "normal" })();
        }
        if (pinned === null) return notice("chooseTab", chooseMessage);
        if (action === "open") return openDashboard(chrome, windows, pinned, args[3], args[1]);
        let source;
        if (pinned && (action === "read" || action === "check")) {
            source = boundTab(windows, pinned);
        } else {
            const matches = dashboardTabs(windows);
            source = pinned ? matches.find(item => item.id === pinned) : matches.length === 1 ? matches[0] : null;
            if (!pinned && !matches.length) return notice("unavailable", openMessage);
        }
        if (!source) return notice("chooseTab", chooseMessage);
        const reader = loadReader(args[1]);
        if (!reader) return notice("unavailable", "The Chrome reader is missing. Reinstall RabbitBar.");
        return readTab(source, reader, action, action === "pick" ? null : args[3]);
    } catch (error) {
        return failure(error);
    }
}
