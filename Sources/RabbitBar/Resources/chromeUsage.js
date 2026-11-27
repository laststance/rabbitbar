// Run by osascript using JavaScript for Automation. Chrome renders the official dashboard.
ObjC.import("Foundation");

const usagePage = "https://app.coderabbit.ai/dashboard/review-capacity";
const personalPage = usagePage + "?view=my";
const personalURLs = [personalPage, usagePage, usagePage + "/"];
const chooseMessage = "Select the Personal Usage tab you want in Chrome, then choose Use Current Chrome Tab in RabbitBar.";
const openMessage = "Open Personal Usage in your signed-in Chrome profile, leave its tab open, then reopen the rabbit.";
const javascriptMessage = "Check View → Developer → Allow JavaScript from Apple Events in Google Chrome, then refresh.";
const allowedInPage = JSON.stringify(personalURLs) + ".includes(location.href)";

function notice(state, message) {
    return JSON.stringify({ state, message });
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
                // A navigation between the three URL queries must not count one tab twice.
                if (!seen.has(id)) { seen.add(id); matches.push({ window, tab, id }); }
            }
        }
    }
    return matches;
}

/** Only the explicit Open Personal Usage action brings Chrome forward or creates a tab. */
function openDashboard(chrome, windows, matches, bound) {
    let window = windows[0];
    if (bound) {
        window = bound.window;
        const index = window.tabs.id().findIndex(value => chromeTabID(value) === bound.id);
        if (index >= 0) window.activeTabIndex = index + 1;
    } else if (!window) {
        window = chrome.Window();
        chrome.windows.push(window);
        window.activeTab.url = personalPage;
    } else if (!matches.length) {
        window.tabs.push(chrome.Tab({ url: personalPage }));
    }
    // If the candidates are ambiguous, Chrome opens with the user's original tab selection.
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
    if (/^https:\/\/(?:app\.coderabbit\.ai\/(?:login|sign-?in|auth)|github\.com\/(?:login|session))(?:[/?#]|$)/i.test(url)) {
        return notice("signin", "Sign in to CodeRabbit in Chrome with 1Password, then reopen the rabbit.");
    }
    return notice("chooseTab", chooseMessage);
}

/** Read a specific tab in place. Refresh waits for a new document; check can reuse a verified young one. */
function readTab(source, reader, action) {
    const { tab, id } = source;
    if (chromeTabID(tab.id()) !== id) return notice("chooseTab", chooseMessage);
    const startRedirect = redirected(tab.url());
    if (startRedirect) return startRedirect;

    const before = Number(tab.execute({ javascript: allowedInPage + " ? String(performance.timeOrigin) : ''" }));
    if (!Number.isFinite(before) || before <= 0) {
        return redirected(tab.url()) || notice("unavailable", javascriptMessage);
    }
    const age = Date.now() - before;
    const reuse = action === "check" && age >= 0 && age < 60000 && !tab.loading();
    if (!reuse) {
        // A new site may occupy the tab since preflight. Check and reload within the same page execution.
        const guardedReload = allowedInPage + " && performance.timeOrigin === " + before + " && (location.reload(), true)";
        tab.execute({ javascript: guardedReload });
    }

    // Guard again inside the page: the tab may navigate after its Apple Event URL check.
    const ignorePrevious = reuse ? "false" : "performance.timeOrigin === " + before;
    const script = "!(" + allowedInPage + ") || " + ignorePrevious + " ? '' : " +
        "JSON.stringify({ documentTime: performance.timeOrigin, sample: " + reader + " })";
    const deadline = Date.now() + 24000;
    let previous;
    let stableSince = 0;
    do {
        if (chromeTabID(tab.id()) !== id) return notice("chooseTab", chooseMessage);
        const url = tab.url();
        const redirect = redirected(url);
        if (redirect) return redirect;
        if (!tab.loading()) {
            const raw = tab.execute({ javascript: script });
            // Only accept the document that was just sampled, in that same still-eligible tab.
            if (raw && raw !== "missing value" && chromeTabID(tab.id()) === id && tab.url() === url && !tab.loading()) {
                const { documentTime, sample } = JSON.parse(raw);
                // A second document can have the same URL but show a different signed-in account.
                const readDocumentTime = "location.href === " + JSON.stringify(url) + " ? String(performance.timeOrigin) : ''";
                if (Number(tab.execute({ javascript: readDocumentTime })) !== documentTime) {
                    previous = undefined;
                    delay(0.35);
                    continue;
                }
                const signature = [documentTime, sample.state, sample.account, sample.organization, !!sample.rate, !!sample.activity].join("|");
                if (previous !== signature) { previous = signature; stableSince = Date.now(); }
                if (sample.state === "signin") return JSON.stringify(sample);
                const complete = sample.state === "ready" && sample.rate && sample.activity;
                const settled = sample.state !== "loading" && Date.now() - stableSince >= 4500;
                if (complete || settled) {
                    if (sample.state === "ready") {
                        sample.tabID = id;
                        if (reuse && documentTime === before) sample.reusedDocument = true;
                    }
                    return JSON.stringify(sample);
                }
            }
        }
        delay(0.35);
    } while (Date.now() < deadline);
    return notice("unavailable", "The dashboard didn’t finish loading. Open Personal Usage in Chrome and refresh.");
}

function run(args) {
    try {
        const action = args[0];
        if (!["read", "check", "pick", "open"].includes(action)) return notice("unavailable", "Unknown Chrome action.");
        const chrome = Application("com.google.Chrome");
        if (!chrome.running() && action !== "open") return notice("unavailable", openMessage);
        const windows = chrome.windows.whose({ mode: "normal" })();
        const matches = dashboardTabs(windows);
        const rawPin = args[2] || "0";
        const pinned = rawPin === "0" ? 0 : chromeTabID(rawPin);
        if (pinned === null) return notice("chooseTab", chooseMessage);
        let source = pinned ? matches.find(item => item.id === pinned) : matches.length === 1 ? matches[0] : null;
        if (action === "open") return openDashboard(chrome, windows, matches, source);
        if (action === "pick") {
            // Window order has meaning only when the owner explicitly chooses Chrome's front tab.
            const activeID = windows[0] && chromeTabID(windows[0].activeTab.id());
            source = matches.find(item => item.id === activeID);
        }
        if (!source) {
            return action === "pick" || pinned || matches.length
                ? notice("chooseTab", chooseMessage) : notice("unavailable", openMessage);
        }
        const reader = ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(args[1], $.NSUTF8StringEncoding, null));
        if (typeof reader !== "string" || !reader.trim()) return notice("unavailable", "The Chrome reader is missing. Reinstall RabbitBar.");
        return readTab(source, reader, action);
    } catch (error) {
        return failure(error);
    }
}
