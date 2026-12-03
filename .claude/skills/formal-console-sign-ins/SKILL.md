---
name: formal-console-sign-ins
description: "Model-check, with TLA+ and TLC, how MyUsage reads its Claude Console accounts at the same time, keeps the cookies the Console renews, and removes accounts while reads are on their way (ClaudeConsoleAccounts and ProviderModel). Use when a change touches ClaudeConsoleAccounts' refresh, read, get, keep, remove, signInGroups or connect, ProviderModel's read, connect or remove, or SiteCookieSession.renewed, and to check a fix for a stale-cookie or removed-account bug."
---

# Formal check: Claude Console sign-ins

`run.sh` checks a TLA+ model of how ProviderModel (MainActor) starts reads, presses of Add Account and removals, and how the actor ClaudeConsoleAccounts runs them: the reads of all accounts at once, the accounts of one sign-in one after another, a renewed cookie written to every account of its sign-in, and removals that land while requests are on their way. TLC tries every order in which those steps can interleave within the bounds below.

## What it proves

Each rule holds in every order of steps the model allows:

| Rule | In plain words | Harm if it breaks |
| --- | --- | --- |
| `FreshCookie` | MyUsage never sends a Console cookie that the Console has already replaced. | A Console that stops accepting the replaced cookie ends the account's sign-in, and the owner has to sign in again in Chrome and press Add Account. |
| `KeptCookieIsCurrent` | Whenever no renewing reply of a sign-in is on its way back, every listed account that keeps that sign-in holds the cookie the Console issued last. | The next read of the account that missed the renewal sends a replaced cookie. |
| `RemovedNotSent` | After the owner removes an account, no read sends another request for it. | Removing an account would not stop MyUsage from reading that organization's billing with its sign-in. |
| `RemovedNotRestored` | After the owner removes an account, its Keychain item stays deleted until a press of Add Account adds the account again. | A sign-in the owner removed comes back into MyUsage's Keychain, where no menu item reaches it. |

Result at the sync commit: all four hold. There is no open finding.

## Does a change touch it?

Run `.claude/skills/formal-console-sign-ins/run.sh --stale`. It lists the commits since the sync commit, and the uncommitted changes, in the files of the coverage record below. Then compare each change with the record.

A change touches the verified code when it changes, in a function of the record:

- where the function awaits, or how many awaits it has;
- what it writes to the Keychain or to the stored list;
- which accounts it reads together or one after another;
- a guard, such as `isStored(_:)`, `if let press` or `if let task`.

A change to wording, logging, cards or limits alone does not touch it.

## Run it

- `run.sh` checks the model of the code. It takes about 30 seconds. It prints `PASS`, or `FAIL` with the broken rule and the steps that lead there.
- `run.sh --mutants` checks broken copies of the code and takes about 5 seconds. `Variant` in the model selects a copy: one line of the Swift code broken in a plausible way. Each copy must break its rule. Run it after every change to the model: a rule that no broken copy breaks proves nothing.

The script needs Java 11 or later (`brew install openjdk`). On the first run it downloads TLA+ tools 1.7.4 into `~/Library/Caches/myusage-formal`. It refuses any jar whose SHA-256 is not the one pinned in the script. Each run's copy of the model and TLC's output, `tlc.out`, stay in `~/Library/Caches/myusage-formal/runs/`, ten runs at most.

## Read a result

Read every result with the pstack `/pstack:statechart` skill, giving it `model/ConsoleSignIns.tla` and `model/ConsoleSignIns.cfg`. It tells each broken rule as its shortest path in plain words. When every rule holds, it draws how the system moves; this model is far over its chart budget, so expect bug paths only.

In TLC's own trace each step names an action. The table below and each action's comment name the Swift code the action stands for. Replay the steps against the code:

- **A real bug:** every step can happen, in that order, in the Swift code. Report it with the steps told in the code's words, for example "a1's and a2's credits requests are both on their way with the same cookie; the Console renews it in its reply to a1; a2's request carries the replaced cookie". Open an issue in ryota-murakami/my-usage. Never weaken a rule or the model until it passes. Do not change product code unless the owner asks.
- **A modeling error:** a step cannot happen in the code. Examples: the model lets another task run where the code has no `await`, or it skips a guard the code has. Fix the model to match the code, then run `run.sh --mutants` again.

## Update the model for an intended change

1. Find the actions that stand for the changed code in the coverage record.
2. Change them so that they do what the code now does. Keep one action for each stretch of code that runs without an `await`. Split an action when the change adds an await, and merge two when it removes one.
3. Run `run.sh`, then `run.sh --mutants`. If a broken copy no longer breaks its rule, change that `Variant` so that it is again one plausible broken line of the new code.
4. Move the sync commit forward only after you have checked, function by function, that the model describes the code at the new commit.

## Coverage record

| Swift code | Model |
| --- | --- |
| `ClaudeConsole.swift` `ClaudeConsoleAccounts.refresh(_:now:progress:)` | `RefreshGroups`, `RefreshTakes`, `RefreshReturns` |
| `ClaudeConsoleAccounts.signInGroups(_:)` | `Group`, `After`, `NextIn`, `First` |
| `ClaudeConsoleAccounts.read(_:)`, `label(with:limit:)` | `ReadSendsCredits`, `ReadGetsCredits`, `ReadGetsOrgs`, `ReadGetsLabel` |
| `ClaudeConsoleAccounts.get(_:with:limit:account:)` | the renewal at the start of each `ReadGets*`; `ConsoleAnswersRead` for the reply |
| `ClaudeConsoleAccounts.keep(_:replacing:)` | `KeepRenewal` |
| `ClaudeConsoleAccounts.remove(_:)` | `RemoveRuns` |
| `ClaudeConsoleAccounts.isStored(_:)`, `list()`, `update(_:)` | the variable `listed` |
| `ClaudeConsoleAccounts.connect(now:)` (coarse, see below) | `PressAsksChrome`, `PressSends`, `PressKeeps` |
| `SiteAccess.swift` `SiteCookieSession.renewed(by:now:)` | a reply's `renewTo` |
| `ProviderModel.swift` `ProviderModel.read(_:)` | `OwnerStartsRead`, `RefreshTaskEnds` |
| `ProviderModel.connect()`, `startPress(forWatch:)`; each read of `watchForSignIn(baseline:)` is such a press | `OwnerPresses`, `PressStopsWaiting`, `PressTaskEnds` |
| `ProviderModel.remove(_:)`, `removals` (`enabled: !pressing`) | `OwnerRemoves` |

Sync commit: `8ddbb73`. The model was last confirmed against the code at this commit.

## Bounds and assumptions

- **Accounts:** three, in list order a1, a2, a3. a1 and a2 are two organizations of one sign-in; a3 has its own. The emails of a1 and a2 are not known yet, so their reads ask for the label: two requests per read.
- **Press:** one press of Add Account, which finds a new sign-in in Chrome that reads a2 and a3. After it, a2 and a3 share a sign-in and a1 keeps the old one alone.
- **Counts:** up to 3 reads (Refresh, schedule, wake or popover), 1 press, 2 removals, and 2 renewals per sign-in. That is about 4.4 million states.
- **Strictest Console:** the Console accepts only the cookie it issued last for a sign-in, and a renewal replaces the old cookie at once. Code that is safe against this Console is safe against one that accepts an old cookie for a while.
- **Keychain:** its reads and writes succeed and do not change within one read. `keep(_:replacing:)` documents that a failed write of a renewal leaves an account with the older cookie. A locked Keychain is not modeled.
- **Cookies and waits:** no cookie expires during the check. There is no 429 wait, so every listed account is due; a wait only leaves accounts out of a read.
- **Coarse press:** the press's loop of requests is one request. Chrome's sign-in is one that no account keeps yet, and there is room for every account. `ProviderLimits.accounts`, and the press's order of putting removed accounts last, are not modeled.
- **Merged step:** the hop of `progress` to the MainActor is merged into `RefreshTakes`. While the loop waits there, the actor runs the same other steps it can run while the loop waits for `group.next()`.
- **Actors:** one ProviderModel per provider, as `App.swift` `makeHub()` builds it. The model gives a removal's Task and a press's Task any order on the actor, which is more freedom than the MainActor gives.

## Not covered

- MuseSession, which follows the same pattern in its own code.
- CodeRabbitSession and UsageModel.
- What the cards, notices and log lines say.
- Request limits and deadlines.
- A Chrome profile that holds an older copy of a sign-in MyUsage has already renewed.
- More than one press, or more accounts than the instance above.
