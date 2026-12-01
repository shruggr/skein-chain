# The chain app (skein next)

shruggr/skein#78 (decided 2026-10-01, the tracker issue #31: "the chain is
its own head, owned by a chain module"). **The chain state is global to an
instance**: anyone who references a transaction needs to be able to verify
its chain state. It lives under the chain app's heads, `chain/…`, and the
chain app is its **one writer**: headers, transactions, proofs, spends,
settlement, broadcasts. The wallet and each overlay keep their own records
under their own names and **read** the chain state by CID (`head("chain/state")`,
then `get`); a reader that needs a pointer it does not hold calls the chain
app, and the call hands back CIDs, not data.

What this repo is: the app — `bin/chain.wasm` (Zig 0.16.0, wasm32-wasi)
and `etc/app.json` — over the chain library of shruggr/skein-sdk (module
`chain`, ≥ 0.4.0: `chain/src/state.zig` holds the records; this program is
the VM glue). The skein side (the kernel, the host, the install, the
dispatch table) is shruggr/skein: docs/APPS.md, docs/MESSAGES.md
("Broadcast out, proofs and statuses in"), and the end-to-end case
`kernel-zig/equiv/chain.ts`.

## Its state

The head `chain/state` (`<app>/state`; the app record is `chain/app`):

```
{kind: "chain-state", network: "main" | "test" | "regtest", maps: {<name>: <MST root> | null}}
```

| map | key → value | |
|---|---|---|
| `headers` | height (u32 BE) → header (`bitcoin-block` link) | the best chain, anchored at the network's genesis header |
| `heights` | block hash → height | the best chain, backwards |
| `txs` | txid → transaction (`bitcoin-tx` link) | every transaction ingested; each kept, so its inputs are the kernel's `spends` edges (#42) |
| `proofs` | txid → `{block, depth, position, broadcast?}` | its block's header (a link) and its leaf; `broadcast`: the broadcast record its proof settled (a link); the merkle nodes are 64-byte `bitcoin-tx` blocks under the header's root (a BUMP is rebuilt by descent: `merkle.pathFor`) |
| `proofHeights` | height ‖ txid → null | what a reorg reverts |
| `rejected` | txid → settlement record | `{kind: "settlement", txid, status: "rejected", reason, at, cause?}` |
| `unproven` | txid → null | derived: held, neither proven on the best chain nor rejected |
| `spent` | txid ‖ vout → spending txid | derived: the first held spender that is not rejected |
| `broadcasts` | txid → broadcast record | the broadcast each unproven transaction has registered |
| `watchTx` | txid ‖ `<handle>/<callback>` → null | step 1, the node: who watches the transaction (a row per registration's transaction and watcher; never removed); left out of the record while empty, so a state that never watches saves exactly as before |

Keys are bytes ordered bytewise (the kernel's Merkle search trees, the
SDK's `mst`); txids and block hashes in internal byte order.

**Every unproven transaction at rest has a registered broadcast**: a
transaction is in `unproven` only while `broadcasts` holds its record:

```
{kind: "broadcast", txid (hex), subject: <tx CID>, since: ms}
```

`since` is its first broadcast. skein next: no `watchers`, no `path` (a proof
before its header is in `parked`). Proven or rejected, the record goes.

Status is computed from the records: **rejected** (a settlement record),
**proven** (its proof's block is on the best chain), else **unproven**. A
rejection walks the held transactions that spend it (the `spends` edges)
and rejects them too (`input-rejected`, `cause` the first); a proof rejects
every other held transaction spending one of the same outputs
(`double-spent`, 0.10.0: `cause` the proven winner). Nothing else rejects: a transaction the chain app cannot
prove stays known and unproven for as long as it is held, and the threads
resting on its fact keep resting. A proven transaction is never rejected.
A reorg that replaces the block a proof names turns the transaction back to
unproven — the fact `seen` with `reason: "reorged"` (0.10.0; was `reorged`) — and its broadcast is registered again,
and nothing is sent anywhere (0.7.1, David 2026-10-30: "I see no value in
rebroadcast, as the state should all be tied together and should heal when
updated proofs propagate" — before 0.7.1 it was broadcast again). The new
proof arrives as the first did: the host's status feed carries every
transaction submitted under its token, and a status new by its block hash
is routed to the instance as a proof event. A reorg is another proof for the same
transaction, a different block (shruggr/skein#112): proven again, it is the
fact `mined` again, with the new `height`.

The chain tracker's rules are the SDK's (`chain/src/chain.zig`): every
header must chain back to the network's genesis header; usable target,
proof of work, links; a heavier branch replaces ours from the fork point.
Not checked, by decision (#29 Q3): the difficulty-adjustment rule,
timestamps, versions.

### The header chain is the host's (shruggr/skein#156)

The header chain is **owned by the host, held once per host, and kept by the
host's kernel process** (skein `kernel-zig/src/host_chain.zig`, over the
SDK's `chain.host`): one record per host,

```
{kind: "host-chain", network, maps: {headers: <MST root>, heights: <MST root>}, tip: {height, hash}}
```

in the host's `host/chain` set, which every instance reads (the chain
exception, shruggr/skein#133). The host's network side (its headers feed,
`SKEIN_HEADERS_URL`) hands raw headers to the kernel process, which
validates and appends them as `Chain.add` always did (links, targets, proof
of work, the heavier branch replacing ours from the fork point).

**This app never copies a header.** Its state's `headers` and `heights`
name the host chain record's roots: the host sends a `chain` event,
`{kind: "chain", root: <host chain record>, height}` (the event `chain`) once
per block, and before the instance is handed to anyone (SPEC 8); the app
points its state at that record (skein-sdk `State.pointAt`). The fork is the
highest height where this state's chain and the host's agree (walked back
from this state's tip; an empty state forks at 0). Headers of this state
above the fork that the host's chain replaced revert the proofs against
them, exactly as a heavier branch always did: those transactions are
unproven again (not broadcast again, 0.7.1). Proofs that waited for a header are
tried again. The result record says what happened: `chain: {root, height,
fork}`. A `header` event is refused (`BadEvent`). Every other map (`txs`,
`proofs`, `proofHeights`, `rejected`, `unproven`, `spent`, `broadcasts`) is
this instance's own, as before; every reader reads `chain/state` exactly as
before.

**Birth.** The image a skein is born from still carries the chain
(`chain/headers/<first>`, `chain/tip`: skein docs/BOOTSTRAP.md, "The image's
chain part"), as the host's bootstrap for a fresh host chain: a host whose
chain is empty imports it (the kernel's `chain-import`) before the new
instance's first event. The app never loads an image itself. Replay
resolves the same: the event is a log entry carrying the record's CID, and
the host chain's blocks are never deleted.

## Its interface (skein next, SPEC.md section 6)

Every BEEF enters through the chain app, installed as `chain`: the chain stage (2026-11-30), ahead of
every handler. There is no BEEF trust anywhere else. Two doors lead into it: a row whose body is the
BEEF names `chain.beef` in its `checks` (door 1); a message only its app understands has that app's
own check take the BEEF from the field it knows and call `validate` (door 2). The kernel keeps every
envelope this app answered for the arrival — from its own answers, whichever check asked — and,
dropped on any refusal, writes them into the entry (`door.chain`). At COMMIT it calls `recheck`;
when the entry is processed, before the handler, it runs the step `record`. The handler only reads
the chain state. The app's rows and functions:

| what | where | does |
|---|---|---|
| check `chain.beef` (door 1) | named in another app's row `checks` (the overlay's `/overlay/submit`, `/overlay/sync`) | before the entry, read only: a request whose WHOLE body is a BEEF, proven against `chain/state` (skein-sdk `chaindoor`: SPV, every BUMP's root the header's at its height, every unproven transaction's inputs earlier in the BEEF or held, its scripts run; a txid-only entry only for a transaction held and not rejected). Passed `{pass: {request, blocks, envelope}}`: the transactions, BUMPs, merkle nodes and the pointer record named as the blocks to store (the kernel writes them at COMMIT), the package handed back with the body replaced by its envelope `{form, beef: <pointer record>, subject?, vout?}`, and that envelope (the kernel keeps it for the chain stage). Refused (400 ERR_BEEF, the verifier's error first: MissingInput, ScriptFailed, UnknownHeader, UnknownTxidOnly, …): nothing stored, nothing logged. A body that is not a BEEF (no field of it is looked into) and an event record are refused |
| `validate {beef: bytes}` (door 2) | called by another app's check: `call(<the program at chain/app programs.chain>, "validate", <dag-cbor {beef}>)` | the same proof over a BEEF that check took from a field only its app knows (skein-sdk `chaindoor.check.pointerOf`); the blocks put. Answer `{pass: {envelope, blocks}}` or `{reject: {status: 400, code: "ERR_BEEF", reason}}`. The calling check may put the envelope where the BEEF was in its own package; it need not name the blocks (the kernel takes them from this app's answer). An app adds conditions on top; it never substitutes for this |
| `recheck {envelopes}` | the kernel, at COMMIT, when the arrival carries envelopes (the chain stage; no row names it) | at the tip, read only, before the row's own recheck: refused 409 ERR_SPENT (a transaction an envelope brings in — not held, not proven by its BEEF — spends an output a held, non-rejected other one already spends: `InputSpent: input <txid>.<vout> is already spent by <txid>`), 409 ERR_REORGED (a header a BUMP was checked against no longer ours at its height), 409 ERR_HELD (a transaction named by txid alone no longer held, or now rejected; step 1, ruled 2026-12-01: an input of a transaction brought in whose source is neither proven by the BEEF nor brought in by it, and is not held here and not rejected — whether the BEEF carries a copy of it or the check read it from held state: `NotHeld: <txid>, the source of an input of <txid>, …`), 409 ERR_CONFLICT (two envelopes of the arrival bring in different transactions spending one output), 500 ERR_UNSPENT (a pointer record or transaction unreadable). A transaction its BEEF proves is never refused: the chain state rejects what it double-spends. `{pass: {}}` otherwise |
| step `record` | the kernel, processing an entry that carries `door.chain`, before the handler (args `{fn: "record", envelopes}`) | each envelope in order recorded WITHOUT proving again (skein-sdk `State.ingestChecked`: which transactions a BUMP proves is the record's `proves`); then as `ingest` below: subscriptions, the proof and status facts (each envelope's subject's too), `chain/state` saved and advanced, a broadcast per transaction left unproven. Its result record `{kind: "chain-result", op: "record", txids, facts, state}`; the kernel reads no answer. It reads nothing of the entry but its args. A failure stops the instance at that entry |
| check `chain.proof` | the event row `chain/proof` | before the entry: a proof `{kind: "proof", subject \| txid, path}` for a held transaction whose root is our header's at its height. Refused: an early proof (no header there yet: 425 ERR_EARLY_PROOF — the host offers it again after the header), a wrong root or a malformed path (422), a transaction not held (404) |
| event `chain` | handler `chain.pointer` | the host chain's pointer `{kind: "chain", root, height}`: unsigned and unchecked; this state's headers point at the host chain record (below) |
| event `chain/proof` | handler `chain.merkle` | the checked proof saved (a header that moved between the check and the step is recorded as the outcome) |
| request `/chain/rejected` | role `chain.status`, handler `chain.rejected` | the one status resting on someone's word: body dag-cbor `{txid, txStatus}` from the host's status service (its own key holds `chain.status`). Only a rejection word (REJECTED, INVALID, MALFORMED) changes anything; a transaction not held: outcome `unknown`. Answer `{status: 200, body: {txid, outcome}}` |
| in-VM call `ingest {beef}` | from another app's step, for a transaction made inside a handler | recorded in that step (below) |
| request `/chain/register` | step 1, the node: role `anyone`, `service: "chain"` (only the host's chain service reaches it), checks `[chain.beef]`, recheck `chain.registered`, handler `chain.register` | body the BEEF; query `?watcher=<handle>&callback=<event name, percent-encoded>`. The claim is `recheck` above; then `registered`; the entry; the step `record`; then the handler: a `watchTx` row for every transaction of the BEEF (txid-only ones too), parents first; the state saved; when any row is new, ONE watch event (below) to that watcher listing those transactions with their status as it stands. Answer `{status: 200, body: {txids: [<hex>, …]}}` (every transaction, parents first); result record `{kind: "chain-result", op: "register", watcher, txids, watched, state}` |
| recheck `chain.registered` | the register row's recheck, at COMMIT after `recheck` | 400 ERR_WATCHER: no `watcher` or `callback`, an empty handle or one with `/`, a space or NUL, a callback that is not an event name; 409 ERR_KNOWN: every transaction of the BEEF held, watched by this watcher, and none it proves held unproven or rejected — the registration would change nothing; 500 ERR_UNSPENT: the envelope or its pointer record unreadable. `{pass: {}}` otherwise |

**The watch event** (step 1, the node). After any step that raises status facts (`chain/tx/<txid>`) has
saved its state — the record step, the pointer/merkle/rejected handlers, the `parents`, `children`,
`block` and `proof` subscription steps, `ingest` — each watcher of a transaction among those facts is
told in ONE fact `chain/watch/<handle>/<callback>` (the kernel adds `kind: "event"`, `app: "chain"`):

```
{event: "chain/watch/<handle>/<callback>", kind: "event", app: "chain",
 watcher: "<handle>", callback: "<callback event name>",
 node: <the chain/state record this step saved>,
 headers: <the root of that state's height → header map> | null,
 changes: [{txid: "<hex>", tx: <bitcoin-tx CID>, status: "pending" | "seen" | "mined" | "rejected",
            height?, block?: "<hex>", offset?,     (mined)
            reason?, by?: "<hex>"}],               (rejected; seen: reason "reorged")
 blocks: [<every change's tx, once>]}
```

Changes in the order raised; watchers in the order they first appear. The record step re-raises each
subject's status as it stands; that restatement is told only when it differs from the latest
`chain/tx/<txid>` fact (status, height, reason, cause). The register handler's event lists the
transactions the watcher newly watches, parents first.

**`ingest {beef}`** — bytes, hex, or an envelope (its bytes read back). For a transaction made inside a
handler (the swap a validator signed in its step); an arrival's BEEF is not handed here — the chain
stage recorded it before the handler. Always verified in full (`State.ingest`): the new transaction's
own scripts; its parents are not proven again — one the instance already holds is skipped, and an
input's parent is looked up in the BEEF, then in the instance's held transactions (held and not
rejected). Then every transaction it carries is recorded, every proof it carries put; a transaction spending an
output a proven held one spends is rejected at once (`double-spent`); each one left unproven
registers its broadcast and is **broadcast** — the event `{event: "broadcast", tx: <its CID>, beef:
<its Atomic BEEF>}`, which the host carries to its network. Nothing is awaited and nobody is answered
but the caller of the call: `{txid, status, height?, reason?, by?}` in the four words below; a
refusal is the call's error (`ingest: <ErrorName>`, `args.beef: …`). A kernel call of `ingest` is
refused (`ingest writes: call it from a step`).

**A status is the latest fact** (0.9.0, David 2026-11-09): a valid proof for a transaction makes it proven and emits `mined`, also when it was rejected before (skein-sdk 0.18.0: the `rejected` map no longer overrides a proof; the settlement record stays, read for its reason).

**Four statuses, one at intake** (0.10.0, David 2026-11-09; supersedes 0.8.0's words). Each status of a
transaction a step comes to is recorded (the state above) and emitted as the
fact `<app>/tx/<txid hex>` (skein 0.5.0's event index, under the app's own
name — `chain/tx/<txid>`; a listener's thread rests on the name, skein
0.5.4's `on(name)`, and every fact under it wakes it). None is final: each is
the latest thing known, and a later valid proof is `mined`.

| `status` | when | also |
|---|---|---|
| `pending` | at intake: held, its broadcast asked for; it stays so until a rejection or a proof (0.12.0) | |
| `seen` | 0.12.0: only a reorg turned it back to unproven (it was `mined`). No status from the network makes it (David 2026-11-11: an instance hears only rejected or mined; the broadcaster's other statuses stay in the host) | `reason: "reorged"` |
| `mined` | its proof, on the best chain (at intake for a transaction that arrives proven, a BEEF's ancestors included); again after a reorg, proven in another block | `height` |
| `rejected` | a rejecting status (REJECTED, INVALID, MALFORMED: the reason; 0.12.0: no DOUBLE_SPEND_ATTEMPTED, the broadcaster never produces it), a competing spend proven (`double-spent`), something it spends rejected (`input-rejected`) | `reason` (the settlement record's); `by`: the winner of a double spend, or the cascade's root (the settlement's `cause`, skein-sdk 0.19.0) |

**Every transaction gets a status at intake**: each one a step newly holds
(skein-sdk 0.19.0 `State.added`: an ingest's parents first) — `pending`, or
`mined` when it comes proven, or `rejected` when a proven held one already
spends what it spends. An `ingest` also emits its subject's status as it
stands when it was held before, so a listener that rests on the name before
its ingest hears it.

**Proof linkages** (0.11.0, David 2026-11-10: "the fact that the transaction has a proof is its
status"). When a merkle path is saved (its root the header's on our best chain), every transaction
it covers — each level-0 hash whose root, computed through the path, is that header's merkle root;
no duplicate slot; nothing above level 0 — is linked to the block, held or not, and raised once as

    <app>/proof/<txid hex>   {block: <block hash hex>, height, position}

(skein-sdk 0.21.0 `putProof`, the one writer of the linkage rows, lists exactly what it linked). The
same path again links nothing and raises nothing. A transaction taken in subscribes its fn `proof` to
its own `<app>/proof/<txid>` (beside `outputs` on `<app>/tx/<txid>`): covered already, its status at
intake is `mined` (read from the state) and it is never registered for broadcast; linked later, the
subscription step settles what the proof settles (double spends, its broadcast record) and raises
`<app>/tx/<txid>` `mined` with its height when the latest fact is not already that. Our own outgoing
BEEF carries a linked transaction proven (raw with its BUMP).

**Every dependency by subscription** (0.11.0, David 2026-11-10: "Everything is registered with
events. There shouldn't be any way you can't re-examine them."). Each wake re-reads the state.

| dependency | subscribed | fn | re-reads |
|---|---|---|---|
| a transaction's status on its proof | `<app>/proof/<txid>` (at intake) | `proof` | the linkage; settles its broadcast record, double spends, inputs' spent; raises `mined` |
| an output's state on its spender's status | `<app>/tx/<txid>` (at intake) | `outputs` | each output it spends: the live spender |
| a transaction on its parents | `<app>/tx/<parent>` for each input's transaction (at intake) | `parents` | every held child of that parent: `input-rejected` by the root when a parent is rejected; `revived` (pending, broadcast again) when none is |
| a transaction's parents on it (a proven child) | `<app>/tx/<txid>` (at intake) | `children` | each held parent: a proven descendant lifts any rejection of it (unproven, broadcast again — no linkage is invented; we hold no path for it) |
| a mined transaction on its block | `<app>/block/<hash>` (when its `mined` is raised) | `block` | every held transaction linked to that block: `seen`/`reorged`, or `mined` again |

`<app>/block/<hash>` `{height, active}` is raised when a block a linkage names leaves our best chain
(`active: false`) or comes back (`active: true`) — only for what changed in that step. A rejection rejects only its own transaction, and
never one with a proven descendant (a proven child proves its parents mined). A proof overrides a
rejection, also after a reorg: the settlement leaves `rejected` (its linkage keeps it, read for its
reason). A proof before its header is kept whatever the transaction's status (`parked`).
At intake a transaction is read against facts already raised (a past fact is never delivered to a
subscription made later): covered already → `mined`, settled; a parent rejected already →
`input-rejected`. Transactions held before 0.11.0 have none of these subscriptions: relaunch.

**Output states** (0.10.0, David 2026-11-09). Each output a held transaction
spends has a state, the fact `<app>/output/<txid hex>.<vout>`:

    {state: "spent" | "rolledBack", spentBy: <txid hex>}

The latest message under the name is the output's current state (as a
transaction's latest `chain/tx` fact is its status). It follows the status of
the transaction spending it, by subscription: when the app first holds a
transaction T it subscribes (skein 0.5.2 `on`) its function `outputs` to
`<app>/tx/<T>` — one subscription per transaction, kept — so every status fact
of T, the one at intake included (a subscription made in a step hears that
step's facts), steps `outputs`: each output T spends (coinbase inputs skipped)
is walked from the chain state — its live spender is a held spender that is
not rejected, a mined one first, else the first by txid — and its state is
`spent` by that spender, or `rolledBack` (`spentBy` the spender the latest
message named) when none is left; posted only when it differs from the latest
message (an output with no message yet and no live spender gets none). Nothing
is posted for transactions held before 0.10.0 (no backfill). Who follows an
output subscribes to its name (the wallet app); the app posts for every output.

The chain app is the only thing that emits the broadcast event. The
wallet and the overlay apps (shruggr/skein#79) neither broadcast nor take
headers, proofs or statuses: they call `ingest` and follow its facts. The
host follows `chain/tx/<txid>` for every transaction (it is emitted at intake
for each one) to know which instances hold an unsettled transaction.

## The manifest

`etc/app.json` (skein next: rows with roles, SPEC 3):

```json
"programs": {"chain": "bin/chain.wasm"},
"config":   {"chain": {}},
"roles":    {"status": "the host's status service: posts a rejection"},
"routes": [
  {"kind": "event", "name": "chain", "handler": "chain.pointer"},
  {"kind": "event", "name": "chain/proof", "checks": ["chain.proof"], "handler": "chain.merkle"},
  {"kind": "request", "path": "/chain/rejected", "role": "chain.status", "handler": "chain.rejected"},
  {"kind": "request", "path": "/chain/register", "role": "anyone", "service": "chain",
   "checks": ["chain.beef"], "recheck": "chain.registered", "handler": "chain.register"}
]
```

`config.chain` (read from the app record at every step; the genesis
defaults where it says nothing): `network` (`main` | `test` | `regtest`;
else `defaults.walletNetwork`, else `main`).

Its writes are heads under its name (skein's write-scope rule, #77):
`chain/state`. The image that installs it grants `chain.status` to the host's
status service key.
