# RabbitBar

RabbitBar is a personal Apple Silicon menu bar app for the **laststance** organization. Click the rabbit to see the refill rate and the Daily activity chart from your own CodeRabbit PR review dashboard. The app follows macOS Appearance.

## Install and open

With the Xcode command-line tools installed, run these commands from this repository on an Apple Silicon Mac running macOS 14 or later.

```sh
./Scripts/install.sh
open "$HOME/Applications/RabbitBar.app"
```

Click the rabbit and choose **Open Personal Usage**. In your regular Google Chrome profile, sign in to CodeRabbit with GitHub if needed. 1Password handles the passkey in Chrome. Select **laststance → Personal Usage** and leave that tab open. Click the rabbit again to see your figures. Chrome can stay in the background.

On the first read, allow RabbitBar to control Google Chrome if macOS asks. If Chrome blocks the page read, enable **View → Developer → Allow JavaScript from Apple Events** in Chrome. You can review the macOS permission in **System Settings → Privacy & Security → Automation**.

If several Personal Usage tabs are open, bring the intended tab forward in Chrome, click the rabbit and choose **Use Current Chrome Tab**. RabbitBar asks you to choose again if that tab closes, its signed-in account changes, or Chrome restarts. You can also choose a different tab from the **…** menu.

## Read your usage

- **Refill rate** shows CodeRabbit's reported hourly rate. The bar shows progress through the current rate band. Use its information button for the threshold's meaning.
- **Daily activity** opens on the day with the most events across all three outcomes. The latest date wins a tie, including when every day has zero events. Hover or click a bar, or focus the chart and use the arrow keys, to inspect another day. Open the date range to read its exact endpoints and time zone.
- **Refresh** reloads your selected Chrome tab in the background. Reopening the rabbit rechecks that tab. If you use **App Window**, Refresh loads a fresh copy of the page in the background. **Open Personal Usage** brings your dashboard or its active sign-in window forward.
- The settings menu includes **Launch at Login** and **Quit CodeRabbit Usage**. Launch at Login starts disabled on a new installation.

New installations use **Google Chrome**. The Chrome reader gets the usage figures from the rendered official page while Chrome retains its own credentials. RabbitBar checks the signed-in GitHub identity and organization, then saves the verified usage on this Mac. Each browser source has a separate local cache.

Upgrades retain an existing verified **App Window** session. To use a Chrome passkey with that setup, choose **… → Read Usage From → Google Chrome**. The optional **App Window** uses WebKit's own session, reuses verified readings for up to a minute, and labels cached offline readings with their retrieval time. After a Mac restart or an upgrade from an older cache, open Personal Usage online once before using saved figures offline.

If Chrome is missing, choose **… → Read Usage From → App Window** to read through WebKit. While Google Chrome is selected, **Open Personal Usage** opens the official site in your default browser when Chrome is unavailable.

## Verify locally

```sh
swift test
node --test Tests/Reader/*.test.mjs
```

The Swift suite covers visit tracking, concurrent refreshes, identity changes and cached observations. The page-reader tests run local HTML fixtures in headless Google Chrome with a temporary profile. The Chrome tab-selection tests use simulated windows. For a live check, open **Personal Usage** and compare the rate, band count, date interval and each selected day's three outcomes with the popover.
