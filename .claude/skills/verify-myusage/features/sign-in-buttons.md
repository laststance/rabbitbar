# The sections' buttons

Each section starts with one button: **Use Chrome Sign-In** for CodeRabbit, **Add Account** for the Claude Console and **Connect Muse** for Muse. A press reads that service's sign-in from Google Chrome, and only a press does. A development run reads neither Chrome nor the Keychain, so each press there ends in "no sign-in". That answer is what this recipe proves, along with the log line that the press writes.

## Sub-features

- `button-coderabbit`: **Use Chrome Sign-In** answers "No CodeRabbit sign-in was found in Chrome." and offers **Sign In to CodeRabbit** in place of the button.
- `button-console`: **Add Account** answers "No Claude Console sign-in was found in Chrome. Sign in there, then press Add Account." and offers **Sign In to Claude Console**.
- `button-muse`: **Connect Muse** answers "No Muse sign-in was found in Chrome. Sign in there, then press Connect Muse." and offers **Sign In to Muse**.
- `button-log`: each press writes one line `provider=<coderabbit|claude_console|muse> trigger=sign_in outcome=no_sign_in`.
- `button-answer-clears`: the Console's and Muse's answer is gone at the next opening of the popover. CodeRabbit's stays, because it is the section's state.

## How to get to it (user POV)

- Open the popover and press the button in the section.
- In the installed app the same press reads Chrome for real: see the Gotchas.

## Driving it with myusage-verify

Preconditions:

- Baseline state: a fresh `$V launch`, and `$V doctor` all ✔.

- **Console.** Run `$V press "Add Account" --shot console-no-sign-in`. The output has `+ No Claude Console sign-in was found in Chrome. Sign in there, then press Add Account.`, `+ Sign In to Claude Console`, and `-` before the section's introduction. The PNG shows the sentence under Claude Console, with **Sign In to Claude Console ↗** above **Add Account**.
- **CodeRabbit.** Run `$V press "Use Chrome Sign-In" --shot coderabbit-no-sign-in`. The output has `+ No CodeRabbit sign-in was found in Chrome.`, `+ Sign In to CodeRabbit` and `- Use Chrome Sign-In`.
- **Muse.** Run `$V press "Connect Muse" --shot muse-no-sign-in`. The output has `+ No Muse sign-in was found in Chrome. Sign in there, then press Connect Muse.` and `+ Sign In to Muse`.
- **Log lines.** Run `$V log 5m`. There is one line per press: `provider=claude_console trigger=sign_in outcome=no_sign_in`, then the same for `coderabbit` and `muse`. Each ends in `version=dev`.
- **Answer clears.** Run `$V close`, then `$V texts`. The Console's and Muse's sentences are gone and their introductions are back. "No CodeRabbit sign-in was found in Chrome." stays.
- **Side effect.** Run `$V prefs chrome-sign-in-enrolled-v1`. It prints `1` after the CodeRabbit press.

## Gotchas

- Never press **Sign In to CodeRabbit**, **Sign In to Claude Console** or **Sign In to Muse**: they open the service's page in the owner's Chrome.
- Always use `--shot` for these answers. A shot taken after the popover has reopened shows the introduction again, which proves nothing.
- `/usr/bin/log show` lags by about a second. Run `$V log` after the press output has appeared.
- After the CodeRabbit press, each opening writes `provider=coderabbit trigger=popover outcome=no_sign_in`. That is expected: the read finds no session and sends no request.
- In the installed app, these buttons read Chrome's cookie store and can raise a Keychain prompt or a "Data Access Blocked" notification. Press them there only when the change is about them, then compare the result with the README's table of log codes.
