# RabbitBar

RabbitBar is a personal Apple Silicon menu bar app for the **laststance** organization. Click the rabbit to see the refill rate and the Daily activity chart of your own CodeRabbit Personal Usage. It works with Google Chrome closed, and it follows macOS Appearance.

## Install and open

You need an Apple Silicon Mac on macOS 14 or later, the Xcode command-line tools with Swift 6.2 or later, and Google Chrome signed in to CodeRabbit. From this repository run:

```sh
./Scripts/install.sh --open
```

The script builds RabbitBar, signs it, installs `~/Applications/RabbitBar.app` and opens its popover. Then:

1. Press **Use Chrome Sign-In**.
2. macOS asks for your Mac login password to let RabbitBar use "Chrome Safe Storage". Choose **Always Allow**.
3. The popover comes back with your numbers.

The prompt appears because Chrome encrypts its cookies with a key that it keeps in your Keychain, and RabbitBar needs that key to read your CodeRabbit sign-in. With **Always Allow** it does not appear again. **Allow** lets RabbitBar in for one moment only, which is not enough: the popover then says that permission is needed, and you press the button once more.

On macOS 27 one step comes first. macOS keeps other apps away from Chrome's data and does not ask, so the first press ends with a "Data Access Blocked" notification, before any password prompt, and the popover says that macOS blocked RabbitBar from Google Chrome's data. Press **Open System Settings** there. It opens **Privacy & Security → Files & Folders**. Turn on **Google Chrome** under RabbitBar and let macOS reopen RabbitBar. Then follow the three steps above. If you chose **Later** when macOS offered to reopen RabbitBar, quit RabbitBar and open it again, or press **Use Chrome Sign-In** under the first button to try again.

## What RabbitBar reads and sends

- It takes one cookie, `cr-session` for `app.coderabbit.ai`, from Chrome's cookie store. To do that it copies Chrome's cookie database to a folder named `sweet-cookie-kit-chrome-cookies-…` in your temporary directory, decrypts the cookies Chrome holds for `app.coderabbit.ai` in memory, keeps `cr-session`, drops the others at once and deletes the copy. The values in that copy stay encrypted. A folder with that name that an interrupted read left behind, RabbitBar's or another app's, is removed at the next launch or read, once it is a minute old.
- It keeps that session in its own Keychain item: a generic password in the login keychain, service `io.laststance.RabbitBar`, account `cr-session`. Refreshes use this copy, so Chrome can be closed.
- It sends three read-only `GET` requests to `https://app.coderabbit.ai/trpc/`: who the session belongs to, which organization is selected, and your own usage history. The `User-Agent` is `RabbitBar/<version>`. It follows no redirect and talks to no other host.
- It never writes the cookie, Chrome's key or a response body to a log, a file or an error message.
- It sends no Apple event. macOS never asks for permission to control Chrome.

RabbitBar shows numbers only for the account it first saw, in the laststance organization. A sign-in for another account, or another organization selected in CodeRabbit, hides the reading.

## The sign-in lasts 72 hours

CodeRabbit ends a web session 72 hours after you signed in, and RabbitBar cannot stay signed in longer than the website does. The **…** menu shows when that is: "Signed in until Tue 2:16 AM".

When the session has ended, the popover shows your last reading dimmed, with its date, and **Sign In to CodeRabbit ↗**. The button opens the sign-in page in Google Chrome. After you signed in, RabbitBar finds the new session by itself: it looks every 3 seconds for two minutes, and after that whenever you open the popover and at each background refresh.

To restart the 72 hours at a moment that suits you, sign out of CodeRabbit in Chrome and sign in again. RabbitBar picks up the new sign-in the same way. A **Renew Sign-In…** menu item that does this for you is planned ([issue #5](https://github.com/laststance/rabbitbar/issues/5)).

## Read your usage

- **Refill rate** shows CodeRabbit's reported hourly rate. The bar shows progress through the current rate band, for example "45 out of 50 reviews used". In the highest band there is no threshold, so the card reads "84 reviews used in the past 7 days". After a week without reviews it reads "No review activity in the last 7 days".
- **Daily activity** opens on the day with the most events across all three outcomes. The latest date wins a tie. Hover or click a bar, or focus the chart and use the arrow keys, to inspect another day. Open the date range to read its exact endpoints and time zone.
- RabbitBar reads when you open the popover and the reading is older than a minute, when you press **Refresh**, and in the background every 30 minutes while the Mac is awake.
- **Open Personal Usage ↗** opens the official page in Google Chrome.
- The **…** menu has **Launch at Login** and **Quit CodeRabbit Usage**. Launch at Login starts disabled on a new installation.

## States and log codes

Every read writes one line to the unified log. Read the last ten minutes with:

```sh
log show --last 10m --info --predicate 'subsystem == "io.laststance.RabbitBar"'
```

A line looks like `trigger=refresh outcome=ready duration_ms=412 request_id=… version=1.2.1`. `trigger` is one of `scheduled`, `popover`, `refresh`, `sign_in` and `waiting`, and `outcome` is one of the log codes below.

| Log code | What the popover shows | What it means | What to do |
|---|---|---|---|
| `ready` | Your numbers | A verified reading was shown and saved. | Nothing. |
| `no_sign_in` | "No CodeRabbit sign-in was found in Chrome." | Chrome holds no usable CodeRabbit sign-in, and RabbitBar has not seen your account yet. | Press **Sign In to CodeRabbit ↗** and sign in in Chrome. |
| `sign_in_expired` | The last reading, dimmed | The 72 hours ended and Chrome holds no newer sign-in. | Press **Sign In to CodeRabbit ↗** and sign in in Chrome. |
| `permission_needed` | The last reading, dimmed | macOS did not release the "Chrome Safe Storage" key, or would have had to ask. This also follows an install signed ad hoc. | Press **Use Chrome Sign-In** and choose **Always Allow**. |
| `chrome_data_blocked` | Where to allow the access and, when there is one, the last reading, dimmed | macOS refused RabbitBar's read of Chrome's data folder. macOS 27 does this without asking, until you allow it. While the access is blocked RabbitBar does not read by itself, because a read cannot work before you allow it. | Press **Open System Settings**, turn on **Google Chrome** under RabbitBar in Files & Folders, and let macOS reopen RabbitBar. If **Use Chrome Sign-In** appears then, press it. If you chose **Later** when macOS offered to reopen RabbitBar, RabbitBar does not read again by itself: quit RabbitBar and open it again. If RabbitBar has no **Google Chrome** switch there, or it is on and the message stays after RabbitBar reopened, the folder's own permissions refuse the read: check that your account can open `~/Library/Application Support/Google/Chrome`. |
| `different_account` | No reading | Chrome is signed in to another account, or another organization is selected in CodeRabbit. | Switch to laststance in CodeRabbit, then press **Refresh**. |
| `format_changed` | The last reading, dimmed, and the rule's name | A response broke a rule. The line adds `rule=<name>`, for example `band_label`, `current_record_date` or `day_total`. | Update RabbitBar. Report the rule's name if no update exists. |
| `unavailable` | The last reading and a warning | CodeRabbit refused or was busy. The line adds `status=<HTTP status or tRPC code>`. After a 429 the background reads pause for as long as CodeRabbit asks, at most 60 minutes. | Press **Refresh** later. |
| `offline` | The last reading and a warning | The request did not reach CodeRabbit within 20 seconds, or the read took more than 30. | Check the connection, then press **Refresh**. |
| `unexpected` | "RabbitBar hit an unexpected error." | Chrome's cookie store or RabbitBar's Keychain item could not be read or written. The line adds `error=<name>`: `chrome:load_failed` means Chrome's cookie store could not be read, `chrome:folder_unreadable` means Chrome's data folder could not be listed for a reason other than a refused read, for example a disk error, and `keychain:<operation>:<number>` names the Keychain operation (`read`, `add` or `delete`) on RabbitBar's own item and the macOS status it returned. | Press **Refresh**, or **Use Chrome Sign-In** if the popover shows that button instead. If `chrome:load_failed` stays, update RabbitBar. If `chrome:folder_unreadable` stays, check that `~/Library/Application Support/Google/Chrome` opens in Finder. If a `keychain:` error stays, delete the item `io.laststance.RabbitBar` in Keychain Access and press **Refresh**. |
| `superseded` | No change | The stored sign-in changed while this read was running, so the read wrote nothing. | Nothing. |
| `cancelled` | No change | You pressed **Use Chrome Sign-In** while a background read was running; that read was dropped. | Nothing. |
| `cache_write_failed` | Your numbers and a warning | The reading is on screen, but preferences could not be written. | Check free disk space, then press **Refresh**. |
| `cache_marker_unavailable` | Your numbers and a warning | The reading is on screen, but RabbitBar cannot write to its Application Support folder. | Make `~/Library/Application Support/io.laststance.RabbitBar` writable. |

## The installer

```sh
./Scripts/install.sh --help
```

- `--open` starts the new build and shows its popover. Without it the script stays quiet.
- Standard output is one line, the installed path. Notes, warnings and errors go to standard error, and each error ends with `fix:` and what to do next.
- If RabbitBar is running from the install folder, the script quits it before the swap and starts the new build afterwards.
- `RABBITBAR_INSTALL_DIR` changes the folder that receives `RabbitBar.app`.

| Exit status | Code in the message | What happened |
|---|---|---|
| 0 | none, or the warning `ADHOC_SIGNING` | Installed. |
| 1 | `DESTINATION_OCCUPIED` | Something that is not RabbitBar is at the install path. Nothing was replaced. |
| 1 | `STILL_RUNNING` | RabbitBar did not quit within 5 seconds. Nothing was replaced. |
| 1 | `RELAUNCH_FAILED` | The new build is installed but did not start. |
| 1 | none | The build or the signing failed; the message is the tool's own. |
| 2 | `UNKNOWN_OPTION` | An argument the script does not know. Nothing was done. |

### Signing

The script signs with the first "Developer ID Application" identity in your Keychain and says which kind it used. A stable identity matters: macOS ties both Keychain permissions to the app's signature, so a reinstall with the same identity asks for nothing.

Without such an identity the script signs ad hoc and warns with `ADHOC_SIGNING`. Every ad hoc build is a different app to macOS, so after each install RabbitBar shows "permission needed" and you press **Use Chrome Sign-In** again. To choose an identity yourself:

```sh
security find-identity -v -p codesigning
RABBITBAR_SIGN_IDENTITY="<an identity from that list>" ./Scripts/install.sh --open
```

`RABBITBAR_SIGN_IDENTITY=-` signs ad hoc on purpose, as CI does.

## Upgrading from 1.1.1

Run the install command. No manual step is needed.

- If 1.1.1 read from Chrome, your account and the previous-rate comparison are kept. If it only used the App Window, both go with the App Window reading, and RabbitBar binds the account it sees at the first **Use Chrome Sign-In**. Either way the first popover after the upgrade shows **Use Chrome Sign-In** and no numbers.
- On its first launch 1.2 removes what the old readers left behind: the browser choice, the chosen Chrome tab, the App Window reading, and the WebKit data and cookies of the App Window in `~/Library/WebKit`, `~/Library/HTTPStorages` and `~/Library/Caches`. If a file cannot be removed, RabbitBar tries again at each launch until all of them are gone.
- macOS still lists RabbitBar under **System Settings → Privacy & Security → Automation** for Google Chrome. RabbitBar no longer uses that permission; you can switch it off there.

## Use another account

RabbitBar binds the first account it sees and never replaces it by itself. To bind another one, quit RabbitBar from its **…** menu, then run:

```sh
defaults delete io.laststance.RabbitBar confirmed-chrome-personal-owner
```

At its next start RabbitBar deletes its stored sign-in and its saved reading and begins again with **Use Chrome Sign-In**.

## Develop and verify

```sh
swift test
swift run RabbitBar
```

`swift run RabbitBar` is not the installed app, so it never reads Chrome's cookie store or the Keychain. It prints `DEV_STORES` on standard error, keeps its sign-in in memory and uses separate preferences. Only the installed `RabbitBar.app` reads your real sign-in.

The tests use synthetic responses and fakes for Chrome, the Keychain and the network. For a live check, open **Personal Usage** on the official site and compare the rate, band count, date interval and each selected day's three outcomes with the popover.

To see the popover in every state without a sign-in, draw them to PNG files:

```sh
RABBITBAR_SNAPSHOT_DIR=/tmp/rabbitbar-shots swift test --filter PopoverSnapshotTests
```
