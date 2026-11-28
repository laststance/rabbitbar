(() => {
  const output = { state: "loading", account: "", organization: "", rate: null, activity: null };
  const documentTimeOrigin = performance.timeOrigin;
  const result = (state, message) => ({
    ...output, state, message, ...(state === "ready" ? { documentTimeOrigin } : {})
  });
  const path = "/dashboard/review-capacity";
  const url = new URL(location.href);
  if (url.origin !== "https://app.coderabbit.ai") return result("scope", "Open the official CodeRabbit dashboard.");
  if (url.pathname.replace(/\/$/, "") !== path) {
    return result(/(?:sign-?in|login|auth)/i.test(url.pathname) ? "signin" : "scope", "Open Personal Usage in CodeRabbit.");
  }

  const text = element => element?.innerText?.trim() || "";
  const elements = (parent, selector) => Array.from(parent?.querySelectorAll(selector) || []);
  const only = items => items.length === 1 ? items[0] : null;
  const visible = element => {
    const bounds = element.getBoundingClientRect();
    if (!bounds.width || !bounds.height || getComputedStyle(element).visibility !== "visible") return false;
    // Account menus can leave the outgoing profile in layout while it is completely transparent.
    if (typeof element.checkVisibility === "function") {
      return element.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true, contentVisibilityAuto: true });
    }
    // Older WebKit versions need the same check on each ancestor of the rendered element.
    for (let ancestor = element; ancestor; ancestor = ancestor.parentElement) {
      const style = getComputedStyle(ancestor);
      if (style.opacity === "0" || style.contentVisibility === "hidden") return false;
    }
    return true;
  };
  const region = name => only(elements(document, "nav").filter(nav => nav.getAttribute("aria-label") === name && visible(nav)));

  // Unknown query parameters may identify a teammate inspected by an administrator.
  if ([...url.searchParams].some(([key, value]) => key !== "view" || value !== "my") || url.hash) {
    return result("scope", "Select your own Personal Usage view.");
  }
  const nav = region("Review usage views");
  const globalNav = region("Global navigation");
  if (!nav || !globalNav) {
    const signin = elements(document, "a, button, h1, h2").some(e => /^(?:sign in|log in|sign in to CodeRabbit)$/i.test(text(e)) && visible(e));
    return result(signin ? "signin" : "loading", "Waiting for the signed-in Personal Usage dashboard.");
  }
  const personalLinks = [url.origin + path + "?view=my", url.origin + path + "/?view=my"];
  const active = only(elements(nav, 'a[aria-current="page"]').filter(visible));
  if (!active?.getAttribute("href")?.trim() || !/^(personal usage|my usage)$/i.test(text(active)) ||
      !personalLinks.includes(active.href)) {
    return result("scope", "Select your own Personal Usage view.");
  }

  const menus = elements(globalNav, 'button[aria-haspopup="menu"]').filter(visible);
  const orgMenu = only(menus.filter(button =>
    /^laststance(?:\n|$)/i.test(text(button)) &&
    elements(button, "img").some(image => visible(image) && /^laststance avatar$/i.test(image.alt))));
  if (!orgMenu) return result("scope", "Select the laststance organization.");

  // The official profile button displays the signed-in GitHub user's own
  // avatar. Its public numeric ID survives display-name or handle changes.
  const profile = only(menus.filter(button => button !== orgMenu && /\n(?:admin|administrator|owner|member|developer)$/i.test(text(button))));
  const avatar = only(elements(profile, "img").filter(visible).map(image => {
    const src = image.currentSrc || image.getAttribute("src");
    if (!src) return null;
    // Ignore a malformed decoration so a separate, valid profile avatar can still identify the account.
    try {
      const imageURL = new URL(src, url);
      return imageURL.origin === "https://avatars.githubusercontent.com" && imageURL.pathname.match(/^\/u\/(\d+)\/?$/)?.[1];
    } catch { return null; }
  }).filter(Boolean));
  if (!avatar) return result("scope", "Confirm your signed-in GitHub account in CodeRabbit.");
  if (!Number.isFinite(documentTimeOrigin) || documentTimeOrigin <= 0) {
    return result("unavailable", "The dashboard document could not be verified. Refresh to try again.");
  }
  const account = "github:" + avatar;
  // A pinned Chrome read must confirm its owner in this document before querying either personal figure.
  if (typeof expectedAccount === "string" && expectedAccount !== account) {
    return result("chooseTab", "The Chrome account changed. Select your Personal Usage tab, then choose Use Current Chrome Tab.");
  }
  output.account = account;
  output.organization = "laststance";
  if (typeof scopeOnly !== "undefined" && scopeOnly) return result("ready", "");

  const main = only(elements(document, "main").filter(visible));
  const figureFor = name => only(elements(main, "figure").filter(figure =>
    visible(figure) && elements(figure, "figcaption h2, figcaption h3").some(h => text(h).toLowerCase() === name)));
  const number = value => typeof value === "string" && /^(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d+)?$/.test(value)
    ? Number(value.replaceAll(",", "")) : NaN;
  const count = value => Number.isSafeInteger(value) && value >= 0;

  /**
   * Read the fields together when the dashboard renders the refill figure.
   * Missing fields leave this panel unavailable while the chart can still load.
   */
  function readRate(figure) {
    if (!figure) return null;
    const content = text(figure);
    const hourly = number(content.match(/^current rate:[ \t]*([\d,]+(?:\.\d+)?)[ \t]*reviews?[ \t]*\/[ \t]*hour$/im)?.[1]);
    const counts = content.match(/^([\d,]+)\s+(?:out of|of)\s+([\d,]+)\s+reviews? used$/im);
    const used = number(counts?.[1]);
    const threshold = number(counts?.[2]);
    const percent = number(content.match(/^(\d+(?:\.\d+)?)\s*%\s*used$/im)?.[1]);
    if (!Number.isFinite(hourly) || hourly < 0 || !count(used) || !count(threshold) || threshold === 0 ||
        !Number.isFinite(percent) || percent < 0 || percent > 100) return null;
    const observed = content.match(/(?:^|\n)(?:last )?observed(?: at| on)?\s*:\s*([^\n]{1,120})/i)?.[1]?.trim();
    return { hourly, used, threshold, percent, ...(observed ? { observed } : {}) };
  }

  const months = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"];
  const datePattern = /\b([A-Za-z]{3,9})\s+(\d{1,2}),\s*(\d{4})\b/g;
  function calendarDate(match) {
    if (!match) return null;
    const month = months.indexOf(match[1].slice(0, 3).toLowerCase()) + 1;
    const day = Number(match[2]);
    const year = Number(match[3]);
    const utc = new Date(Date.UTC(year, month - 1, day));
    if (!month || utc.getUTCMonth() + 1 !== month || utc.getUTCDate() !== day) return null;
    return utc.toISOString().slice(0, 10);
  }

  /**
   * A plotted day's accessible name contains its exact local date, total,
   * and labeled outcomes, including zeros. It stays available without hover.
   */
  function readDay(button) {
    const label = button.getAttribute("aria-label") || "";
    const date = calendarDate([...label.matchAll(datePattern)][0]);
    const total = number(label.match(/:\s*([\d,]+)\s+review events?\b/i)?.[1]);
    const outcome = name => {
      const matches = [...label.matchAll(new RegExp("(?:;\\s*)([\\d,]+)\\s+" + name + "(?=\\s*[;.]|$)", "gi"))];
      return number(only(matches)?.[1]);
    };
    const within = outcome("within limit");
    const limited = outcome("rate limited");
    const credits = outcome("continued with credits");
    if (!date || ![total, within, limited, credits].every(count) || total !== within + limited + credits) return null;
    return { date, within, limited, credits };
  }

  /**
   * Validate the official period against every calendar bucket. This prevents
   * a partially rendered or zoomed graph from masquerading as a complete read.
   */
  function readActivity(figure) {
    if (!figure) return null;
    const description = document.getElementById(figure.getAttribute("aria-describedby") || "");
    if (!description || !figure.contains(description)) return null;
    const header = text(description);
    const period = header.replace(/\.\s*Boundary days[\s\S]*$/i, "").trim();
    const timezone = period.match(/\(([\w+\-./]+)\)\s*\.?$/)?.[1];
    const endpointDates = [...period.matchAll(datePattern)].map(calendarDate);
    if (!timezone || endpointDates.length !== 2 || endpointDates.some(date => !date)) return null;
    // A hidden duplicate, such as an outgoing chart, must not make the displayed plot ambiguous.
    const plot = only(elements(figure, '[role="group"][aria-label="Daily activity plot"]').filter(visible));
    const days = elements(plot, "button").map(readDay);
    if (!days.length || days.some(day => !day)) return null;
    days.sort((a, b) => a.date.localeCompare(b.date));
    if (days[0].date !== endpointDates[0] || days.at(-1).date !== endpointDates[1]) return null;
    for (let i = 1; i < days.length; i++) {
      // Use UTC midnight arithmetic only to compare calendar labels across DST.
      if (Date.parse(days[i].date) - Date.parse(days[i - 1].date) !== 86_400_000) return null;
    }
    return { period, timezone, days };
  }

  const rateFigure = figureFor("refill rate");
  const chartFigure = figureFor("daily activity");
  if (!rateFigure && !chartFigure) return result("loading", "Waiting for CodeRabbit to render your usage.");
  output.rate = readRate(rateFigure);
  output.activity = readActivity(chartFigure);
  return result(output.rate || output.activity ? "ready" : "unavailable",
    output.rate && output.activity ? "" : "Some fields could not be verified on the official dashboard.");
})()
