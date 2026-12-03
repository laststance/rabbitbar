--------------------------- MODULE ConsoleSignIns ---------------------------
(***************************************************************************)
(* How MyUsage reads its Claude Console accounts and keeps their sign-ins. *)
(*                                                                         *)
(* ProviderModel (Sources/MyUsage/ProviderModel.swift, on the MainActor)   *)
(* starts the reads, the press of Add Account and the removals.            *)
(* ClaudeConsoleAccounts (Sources/MyUsage/ClaudeConsole.swift, an actor)   *)
(* runs them. Each action below is one stretch of Swift code that runs     *)
(* without an `await`: a segment of an actor method, or of a Task on the   *)
(* MainActor. Steps of different tasks interleave only between those       *)
(* segments, as the actor and the MainActor guarantee.                     *)
(*                                                                         *)
(* The Console is modelled at its strictest: it accepts only the cookie it *)
(* issued last for a sign-in, and a renewal replaces the old cookie at     *)
(* once. Code that is safe against this Console is safe against a Console  *)
(* that keeps accepting an old cookie for a while.                         *)
(*                                                                         *)
(* Variant is "code" for the model of the code. Every other value is a     *)
(* broken copy of one line of the code; `run.sh --mutants` checks that     *)
(* each one breaks the rule it should, so that every rule is seen to fail. *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    MaxRenewals,  \* how often the Console may renew the cookie of one sign-in
    MaxReads,     \* reads ProviderModel may start: Refresh, the schedule, a wake, the popover
    MaxPresses,   \* presses of Add Account
    MaxRemovals,  \* removals the owner may choose in the ... menu
    Variant       \* "code", or the name of one broken copy of the code

(* The accounts in the order of the stored list (claude-console-accounts-v1). *)
Order == <<"a1", "a2", "a3">>
Accounts == {"a1", "a2", "a3"}
Pos(a) == CHOOSE i \in 1..Len(Order) : Order[i] = a

(* a1 and a2 are two organizations of one sign-in, s1; a3 has its own, s2. *)
Launch == [a \in Accounts |-> IF a = "a3" THEN "s2" ELSE "s1"]
(* A press of Add Account finds a new sign-in in Chrome, s3, that reads a2 *)
(* and a3: after it, a2 and a3 share a sign-in and a1 keeps s1 alone.      *)
ChromeSignIn == "s3"
ChromeOrgs == {"a2", "a3"}
(* The email labels of a1 and a2 are not known yet, so their reads ask for *)
(* them: two requests, and two chances of a renewal, in each such read.    *)
NoEmailYet == {"a1", "a2"}
SignIns == {"s1", "s2", "s3"}
Reads == 1..MaxReads

Cookie(s, g) == [s |-> s, g |-> g]
None == [s |-> "none", g |-> 0]
NoAcct == "none"
NoReq == [phase |-> "none", kind |-> "none", cookie |-> None, status |-> "none", renewTo |-> None]
Sent(kind, c) == [phase |-> "sent", kind |-> kind, cookie |-> c, status |-> "none", renewTo |-> c]
Answered(rq, status, c) == [rq EXCEPT !.phase = "replied", !.status = status, !.renewTo = c]

(* What the Console may answer, as far as the code tells answers apart.     *)
(* "fail" stands for a 401, another 403, a 429, a challenge page or no      *)
(* answer: the read ends with a problem and sends nothing more.             *)
Answers(kind) ==
    CASE kind = "credits" -> {"body", "forbidden", "fail"}
      [] kind = "label"   -> {"body", "fail"}
      [] OTHER            -> {"fail"}   \* the organization list: the read ends either way

VARIABLES
    listed,         \* the accounts of the stored list
    keychain,       \* each account's Keychain item claude-console:<id>: a cookie, or None
    emailKnown,     \* whether the stored account has its email label
    cur,            \* the Console: the generation of the cookie it accepts, per sign-in
    rpc,            \* each read: "idle", "queued", "running", "returned", "ended"
    child,          \* each read's child task per account
    local,          \* the sign-in a child task sends: `session` in read(_:) and get(_:with:)
    outcome,        \* what a finished child task returned
    req,            \* a child task's request on its way, or the Console's reply to it
    next,           \* refresh's `next`: whose read starts when this one's result is taken
    task,           \* ProviderModel.task: the read it points to, or 0
    press,          \* ProviderModel.press, and how far the press got
    awaited,        \* the read the press waits for (`running` in connect()), or 0
    preq,           \* the press's request
    remPending,     \* removals chosen whose Task has not run on the actor yet
    removed,        \* ghost: accounts the owner removed and no press added again
    staleSent,      \* ghost: the Console received a cookie it had replaced
    sentForRemoved, \* ghost: a read sent a request for a removed account
    reads, presses, removals

store   == <<listed, keychain, emailKnown, removed>>
readers == <<rpc, child, local, outcome, req, next>>
owner   == <<task, press, awaited, preq, remPending, reads, presses, removals>>
ghosts  == <<staleSent, sentForRemoved>>
vars    == <<store, cur, readers, owner, ghosts>>

TypeOK ==
    /\ listed \subseteq Accounts
    /\ \A a \in Accounts : keychain[a] = None \/ (keychain[a].s \in SignIns /\ keychain[a].g \in 0..MaxRenewals)
    /\ cur \in [SignIns -> 0..MaxRenewals]
    /\ rpc \in [Reads -> {"idle", "queued", "running", "returned", "ended"}]
    /\ \A r \in Reads, a \in Accounts :
          child[r][a] \in {"idle", "behind", "start", "credits", "orgs", "label", "done"}
    /\ task \in 0..MaxReads
    /\ press \in {"none", "waiting", "queued", "chrome", "request", "returned"}
    /\ removed \subseteq Accounts

Init ==
    /\ listed = Accounts
    /\ keychain = [a \in Accounts |-> Cookie(Launch[a], 0)]
    /\ emailKnown = [a \in Accounts |-> a \notin NoEmailYet]
    /\ cur = [s \in SignIns |-> 0]
    /\ rpc = [r \in Reads |-> "idle"]
    /\ child = [r \in Reads |-> [a \in Accounts |-> "idle"]]
    /\ local = [r \in Reads |-> [a \in Accounts |-> None]]
    /\ outcome = [r \in Reads |-> [a \in Accounts |-> "none"]]
    /\ req = [r \in Reads |-> [a \in Accounts |-> NoReq]]
    /\ next = [r \in Reads |-> [a \in Accounts |-> NoAcct]]
    /\ task = 0
    /\ press = "none"
    /\ awaited = 0
    /\ preq = NoReq
    /\ remPending = {}
    /\ removed = {}
    /\ staleSent = FALSE
    /\ sentForRemoved = FALSE
    /\ reads = 0
    /\ presses = 0
    /\ removals = 0

-----------------------------------------------------------------------------
(* ProviderModel, on the MainActor *)

(* read(_:): Refresh, the schedule, a wake or the popover opening. A read  *)
(* joins a running press or read, which changes nothing, so only a read    *)
(* that starts is a step.                                                  *)
OwnerStartsRead ==
    /\ reads < MaxReads
    /\ listed # {}                                \* guard connected
    /\ press = "none"                             \* if let press { return press }
    /\ task = 0 \/ Variant = "read-skips-join"    \* if let task { return task }
    /\ reads' = reads + 1
    /\ rpc' = [rpc EXCEPT ![reads + 1] = "queued"]
    /\ task' = reads + 1
    /\ UNCHANGED <<store, cur, child, local, outcome, req, next, press, awaited, preq,
                   remPending, presses, removals, ghosts>>

(* The read's Task, after `await source.refresh(...)` returned. *)
RefreshTaskEnds(r) ==
    /\ rpc[r] = "returned"
    /\ rpc' = [rpc EXCEPT ![r] = "ended"]
    /\ task' = 0                                  \* self.task = nil
    /\ UNCHANGED <<store, cur, child, local, outcome, req, next, press, awaited, preq,
                   remPending, reads, presses, removals, ghosts>>

(* connect(): Add Account. A press waits for the running read; it never joins it. *)
OwnerPresses ==
    /\ presses < MaxPresses
    /\ press = "none"                             \* if let press { return press }
    /\ presses' = presses + 1
    /\ awaited' = task                            \* let running = task
    /\ press' = IF task = 0 THEN "queued" ELSE "waiting"
    /\ UNCHANGED <<store, cur, readers, task, preq, remPending, reads, removals, ghosts>>

(* The press's Task, after `await running?.value`: the read it waited for has ended. *)
PressStopsWaiting ==
    /\ press = "waiting"
    /\ rpc[awaited] = "ended"
    /\ press' = "queued"
    /\ awaited' = 0
    /\ UNCHANGED <<store, cur, readers, task, preq, remPending, reads, presses, removals, ghosts>>

(* The press's Task, after `await source.connect(now:)` returned. *)
PressTaskEnds ==
    /\ press = "returned"
    /\ press' = "none"                            \* self.press = nil, pressing = false
    /\ UNCHANGED <<store, cur, readers, task, awaited, preq, remPending, reads, presses, removals, ghosts>>

(* remove(_:): the ... menu's Remove. Its items are off while a press runs *)
(* (`enabled: !pressing`), so the Task captures no press to wait for.      *)
OwnerRemoves(x) ==
    /\ removals < MaxRemovals
    /\ x \in listed
    /\ x \notin remPending
    /\ press = "none"
    /\ remPending' = remPending \cup {x}
    /\ removals' = removals + 1
    /\ UNCHANGED <<store, cur, readers, task, press, awaited, preq, reads, presses, ghosts>>

-----------------------------------------------------------------------------
(* ClaudeConsoleAccounts, the actor *)

(* keep(_:replacing:): every listed account whose Keychain item holds `old` *)
(* gets `new`. Called by get(_:with:) when a reply renewed the cookie.      *)
KeepRenewal(kc, a, old, new) ==
    IF old = new THEN kc
    ELSE IF Variant = "keep-only-own"
         THEN [b \in Accounts |-> IF b = a /\ b \in listed /\ kc[b] = old THEN new ELSE kc[b]]
         ELSE [b \in Accounts |-> IF b \in listed /\ kc[b] = old THEN new ELSE kc[b]]

(* signInGroups(_:): the accounts whose Keychain items hold the same sign-in *)
(* form one group, in list order. An account without an item is alone.      *)
Group(a) == {b \in listed : keychain[b] = keychain[a] /\ keychain[a] # None}
After(a) == {b \in Group(a) : Pos(b) > Pos(a)}
NextIn(a) == IF After(a) = {} THEN NoAcct
             ELSE CHOOSE b \in After(a) : \A c \in After(a) : Pos(b) <= Pos(c)
First(a) == \A b \in Group(a) : Pos(a) <= Pos(b)

(* refresh(_:now:progress:) up to its first `await group.next()`: the first *)
(* account of each group starts; each other one waits for the one before.   *)
RefreshGroups(r) ==
    /\ rpc[r] = "queued"
    /\ rpc' = [rpc EXCEPT ![r] = "running"]
    /\ child' = [child EXCEPT ![r] = [a \in Accounts |->
                    IF a \notin listed THEN "idle"
                    ELSE IF First(a) \/ Variant = "no-chains" THEN "start" ELSE "behind"]]
    /\ next' = [next EXCEPT ![r] = [a \in Accounts |->
                    IF a \in listed /\ Variant # "no-chains" THEN NextIn(a) ELSE NoAcct]]
    /\ UNCHANGED <<store, cur, local, outcome, req, owner, ghosts>>

(* The loop of refresh after `await group.next()` gave a's result: the next *)
(* account of a's group starts, also when a was removed, and a's card is    *)
(* written only while a is listed. The `await progress(...)` that follows   *)
(* is merged into this step: while the loop waits there, the actor runs     *)
(* the same other steps it can run while the loop waits for group.next().   *)
RefreshTakes(r, a) ==
    /\ rpc[r] = "running"
    /\ child[r][a] = "done"
    /\ child' = [child EXCEPT ![r] = [b \in Accounts |->
                    IF b = a THEN "idle" ELSE IF b = next[r][a] THEN "start" ELSE child[r][b]]]
    /\ emailKnown' = IF outcome[r][a] = "cardEmail" /\ a \in listed
                     THEN [emailKnown EXCEPT ![a] = TRUE] ELSE emailKnown
    /\ outcome' = [outcome EXCEPT ![r][a] = "none"]
    /\ local' = [local EXCEPT ![r][a] = None]
    /\ next' = [next EXCEPT ![r][a] = NoAcct]
    /\ UNCHANGED <<listed, keychain, removed, cur, rpc, req, owner, ghosts>>

(* The task group is empty: refresh returns to ProviderModel. *)
RefreshReturns(r) ==
    /\ rpc[r] = "running"
    /\ \A a \in Accounts : child[r][a] = "idle"
    /\ rpc' = [rpc EXCEPT ![r] = "returned"]
    /\ UNCHANGED <<store, cur, child, local, outcome, req, next, owner, ghosts>>

(* read(_:) up to its first request: the account's sign-in comes from the  *)
(* Keychain, and the credits request is sent with it. Without an item it   *)
(* ends as .signInEnded and sends nothing.                                 *)
ReadSendsCredits(r, a) ==
    /\ child[r][a] = "start"
    /\ IF keychain[a] = None
         THEN /\ child' = [child EXCEPT ![r][a] = "done"]
              /\ outcome' = [outcome EXCEPT ![r][a] = "problem"]
              /\ UNCHANGED <<local, req, sentForRemoved>>
         ELSE /\ child' = [child EXCEPT ![r][a] = "credits"]
              /\ local' = [local EXCEPT ![r][a] = keychain[a]]
              /\ req' = [req EXCEPT ![r][a] = Sent("credits", keychain[a])]
              /\ sentForRemoved' = (sentForRemoved \/ a \in removed)
              /\ UNCHANGED outcome
    /\ UNCHANGED <<store, cur, rpc, next, owner, staleSent>>

(* The end of a child task: it returns `o` and leaves the Keychain as kc. *)
Finish(r, a, o, kc, session) ==
    /\ child' = [child EXCEPT ![r][a] = "done"]
    /\ outcome' = [outcome EXCEPT ![r][a] = o]
    /\ req' = [req EXCEPT ![r][a] = NoReq]
    /\ keychain' = IF Variant = "read-saves-own-session" /\ o \in {"card", "cardEmail"}
                   THEN [kc EXCEPT ![a] = session] ELSE kc
    /\ sentForRemoved' = sentForRemoved

(* A further request of the same read, sent with the sign-in it holds now. *)
Ask(r, a, kind, kc, session) ==
    /\ child' = [child EXCEPT ![r][a] = kind]
    /\ outcome' = outcome
    /\ req' = [req EXCEPT ![r][a] = Sent(kind, session)]
    /\ keychain' = kc
    /\ sentForRemoved' = (sentForRemoved \/ a \in removed)

(* read(_:) after the credits reply: get(_:with:) keeps a renewed cookie,  *)
(* then the reply is sorted. A removed account sends nothing more.         *)
ReadGetsCredits(r, a) ==
    /\ child[r][a] = "credits"
    /\ req[r][a].phase = "replied"
    /\ LET rq == req[r][a]
           kc == KeepRenewal(keychain, a, local[r][a], rq.renewTo)
           s  == rq.renewTo
       IN /\ local' = [local EXCEPT ![r][a] = s]
          /\ CASE rq.status = "body" /\ a \notin listed /\ Variant # "label-after-removal" ->
                    Finish(r, a, "dropped", kc, s)   \* guard isStored(account.id) else { return nil }
               [] rq.status = "body" /\ ~emailKnown[a] ->
                    Ask(r, a, "label", kc, s)        \* the label is asked for until it is known
               [] rq.status = "body" ->
                    Finish(r, a, "card", kc, s)
               [] rq.status = "forbidden" /\ a \notin listed ->
                    Finish(r, a, "dropped", kc, s)   \* guard isStored(account.id) else { return nil }
               [] rq.status = "forbidden" ->
                    Ask(r, a, "orgs", kc, s)         \* the list tells an ended sign-in from no access
               [] OTHER ->
                    Finish(r, a, "problem", kc, s)
    /\ UNCHANGED <<listed, emailKnown, removed, cur, rpc, next, owner, staleSent>>

(* read(_:) after the organization list: whatever it says, no card. *)
ReadGetsOrgs(r, a) ==
    /\ child[r][a] = "orgs"
    /\ req[r][a].phase = "replied"
    /\ LET s == req[r][a].renewTo IN
       /\ local' = [local EXCEPT ![r][a] = s]
       /\ Finish(r, a, "problem", KeepRenewal(keychain, a, local[r][a], s), s)
    /\ UNCHANGED <<listed, emailKnown, removed, cur, rpc, next, owner, staleSent>>

(* label(with:limit:) returned: the read ends with its card. *)
ReadGetsLabel(r, a) ==
    /\ child[r][a] = "label"
    /\ req[r][a].phase = "replied"
    /\ LET s == req[r][a].renewTo IN
       /\ local' = [local EXCEPT ![r][a] = s]
       /\ Finish(r, a, IF req[r][a].status = "body" THEN "cardEmail" ELSE "card",
                 KeepRenewal(keychain, a, local[r][a], s), s)
    /\ UNCHANGED <<listed, emailKnown, removed, cur, rpc, next, owner, staleSent>>

(* remove(_:): the Keychain item goes, then the list entry. Nothing runs   *)
(* between the two, so this is one step.                                   *)
RemoveRuns(x) ==
    /\ x \in remPending
    /\ remPending' = remPending \ {x}
    /\ keychain' = [keychain EXCEPT ![x] = None]
    /\ listed' = listed \ {x}
    /\ removed' = removed \cup {x}
    /\ UNCHANGED <<emailKnown, cur, readers, task, press, awaited, preq, reads, presses, removals, ghosts>>

(* connect(now:) up to `await cookies.sessions(...)`: the only look into   *)
(* Chrome's cookie store.                                                  *)
PressAsksChrome ==
    /\ press = "queued"
    /\ press' = "chrome"
    /\ UNCHANGED <<store, cur, readers, task, awaited, preq, remPending, reads, presses, removals, ghosts>>

(* Chrome answered with a sign-in no account keeps yet, and the press sends *)
(* its requests with it. The press's loop of requests is one request here: *)
(* it sends them one after another with the sign-in each reply left.       *)
PressSends ==
    /\ press = "chrome"
    /\ press' = "request"
    /\ preq' = Sent("press", Cookie(ChromeSignIn, cur[ChromeSignIn]))
    /\ UNCHANGED <<store, cur, readers, task, awaited, remPending, reads, presses, removals, ghosts>>

(* The press keeps what it read: a renewed cookie for every listed account *)
(* that held the one sent (keep), and Chrome's sign-in for each            *)
(* organization it read, including one the owner removed before. The      *)
(* label it asks for once per sign-in may fail, which leaves it unknown.   *)
PressKeeps ==
    /\ press = "request"
    /\ preq.phase = "replied"
    /\ LET s == preq.renewTo
           kc == KeepRenewal(keychain, NoAcct, preq.cookie, s)
       IN /\ keychain' = [a \in Accounts |-> IF a \in ChromeOrgs THEN s ELSE kc[a]]
          /\ listed' = listed \cup ChromeOrgs
          /\ \E labelled \in BOOLEAN :
                emailKnown' = [a \in Accounts |-> emailKnown[a] \/ (labelled /\ a \in ChromeOrgs)]
          /\ removed' = removed \ ChromeOrgs
    /\ press' = "returned"
    /\ preq' = NoReq
    /\ UNCHANGED <<cur, readers, task, awaited, remPending, reads, presses, removals, ghosts>>

-----------------------------------------------------------------------------
(* The Console *)

(* The Console answers one request. A cookie it has replaced is refused   *)
(* like a 401. When it renews, the reply carries the next cookie, and the *)
(* one it replaced stops working.                                          *)
Answer(rq, status, renew) ==
    Answered(rq, status, IF renew THEN Cookie(rq.cookie.s, rq.cookie.g + 1) ELSE rq.cookie)

ConsoleAnswersRead(r, a) ==
    /\ req[r][a].phase = "sent"
    /\ LET c == req[r][a].cookie IN
       IF c.g # cur[c.s]
         THEN /\ staleSent' = TRUE
              /\ req' = [req EXCEPT ![r][a] = Answer(req[r][a], "fail", FALSE)]
              /\ UNCHANGED cur
         ELSE \E status \in Answers(req[r][a].kind), renew \in BOOLEAN :
                /\ renew => cur[c.s] < MaxRenewals
                /\ cur' = IF renew THEN [cur EXCEPT ![c.s] = @ + 1] ELSE cur
                /\ req' = [req EXCEPT ![r][a] = Answer(req[r][a], status, renew)]
                /\ UNCHANGED staleSent
    /\ UNCHANGED <<store, rpc, child, local, outcome, next, owner, sentForRemoved>>

ConsoleAnswersPress ==
    /\ preq.phase = "sent"
    /\ LET c == preq.cookie IN
       IF c.g # cur[c.s]
         THEN /\ staleSent' = TRUE
              /\ preq' = Answer(preq, "fail", FALSE)
              /\ UNCHANGED cur
         ELSE \E renew \in BOOLEAN :
                /\ renew => cur[c.s] < MaxRenewals
                /\ cur' = IF renew THEN [cur EXCEPT ![c.s] = @ + 1] ELSE cur
                /\ preq' = Answer(preq, "body", renew)
                /\ UNCHANGED staleSent
    /\ UNCHANGED <<store, readers, task, press, awaited, remPending, reads, presses, removals, sentForRemoved>>

-----------------------------------------------------------------------------

(* Nothing runs and nothing is on its way. This step changes nothing; it   *)
(* keeps TLC from reporting the end of the owner's actions as a deadlock.  *)
Done ==
    /\ \A r \in Reads : rpc[r] \in {"idle", "ended"}
    /\ task = 0
    /\ press = "none"
    /\ remPending = {}
    /\ UNCHANGED vars

Next ==
    \/ OwnerStartsRead
    \/ OwnerPresses
    \/ PressStopsWaiting
    \/ PressTaskEnds
    \/ \E x \in Accounts : OwnerRemoves(x)
    \/ \E r \in Reads : RefreshTaskEnds(r)
    \/ \E r \in Reads : RefreshGroups(r)
    \/ \E r \in Reads, a \in Accounts : RefreshTakes(r, a)
    \/ \E r \in Reads : RefreshReturns(r)
    \/ \E r \in Reads, a \in Accounts : ReadSendsCredits(r, a)
    \/ \E r \in Reads, a \in Accounts : ReadGetsCredits(r, a)
    \/ \E r \in Reads, a \in Accounts : ReadGetsOrgs(r, a)
    \/ \E r \in Reads, a \in Accounts : ReadGetsLabel(r, a)
    \/ \E x \in Accounts : RemoveRuns(x)
    \/ PressAsksChrome
    \/ PressSends
    \/ PressKeeps
    \/ \E r \in Reads, a \in Accounts : ConsoleAnswersRead(r, a)
    \/ ConsoleAnswersPress
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* The rules *)

(* MyUsage never sends a Console cookie that the Console has already       *)
(* replaced. Harm: a Console that stops accepting the replaced cookie ends *)
(* the account's sign-in, and the owner has to sign in again in Chrome and *)
(* press Add Account.                                                      *)
FreshCookie == ~staleSent

(* Whenever no renewing reply of a sign-in is on its way back, every listed *)
(* account that keeps that sign-in holds the cookie the Console issued last.*)
(* Harm: the next read of the account that missed the renewal sends a      *)
(* replaced cookie.                                                        *)
KeptCookieIsCurrent ==
    \A s \in SignIns :
        ( /\ \A r \in Reads, a \in Accounts : req[r][a].phase = "replied" => req[r][a].cookie.s # s
          /\ preq.phase = "replied" => preq.cookie.s # s )
        => \A a \in listed : keychain[a].s = s => keychain[a].g = cur[s]

(* After the owner removes an account, no read sends another request for   *)
(* it. Harm: the owner's removal would not stop MyUsage from using that    *)
(* sign-in to read the organization's billing.                             *)
RemovedNotSent == ~sentForRemoved

(* After the owner removes an account, its Keychain item stays deleted     *)
(* until a press adds the account again. Harm: a sign-in the owner removed *)
(* would come back into MyUsage's Keychain, where no menu item reaches it. *)
RemovedNotRestored == \A a \in removed : keychain[a] = None

=============================================================================
