//! chain: the chain module (shruggr/skein#78), the one writer of the
//! instance's chain state — headers, transactions, proofs, spends,
//! settlement, broadcasts — under the head `<app>/state` (skein-sdk
//! `chain.state`; docs/CHAIN.md). Everyone else reads it by CID.
//!
//! skein next (SPEC.md section 6). Its rows (etc/app.json):
//!
//!   event `chain`          handler chain.pointer   the host chain's pointer {kind: "chain", root,
//!                                                  height}: unsigned, unchecked; this state's headers
//!                                                  point at the host chain record (State.pointAt)
//!   event `chain/proof`    checks [chain.proof]    a merkle proof {kind: "proof", subject | txid,
//!                          handler chain.merkle    path} for a held transaction: checked BEFORE the
//!                                                  entry (its root our header's; an early one refused),
//!                                                  then saved
//!   request /chain/rejected  role chain.status     a rejection, the one status resting on someone's
//!                          handler chain.rejected  word: body dag-cbor {txid, txStatus}; only a
//!                                                  rejection word (REJECTED, INVALID, MALFORMED)
//!                                                  changes anything; not held → outcome `unknown`.
//!                                                  Answered {status: 200, body: {txid, outcome}}
//!   request /chain/register  role anyone,          step 1 (2026-12-01), the chain app as the install's
//!                          service chain           one node: only the host's chain service reaches it.
//!                          checks [chain.beef]     Body the BEEF; query ?watcher=<handle>&callback=<event
//!                          recheck chain.registered  name>. The claim is the chain stage's (recheck); the
//!                          handler chain.register  row's recheck refuses a malformed watcher (400
//!                                                  ERR_WATCHER) and a registration that changes nothing
//!                                                  (409 ERR_KNOWN); after the record step the handler
//!                                                  adds a watch row per transaction and tells the new
//!                                                  watcher (`onRegister`). Answered {status: 200, body:
//!                                                  {txids}}
//!
//! Step 1, the node's watchers: every step that raises status facts, after its state is saved, tells
//! each watcher of those transactions in ONE event `<app>/watch/<handle>/<callback>` {watcher, callback,
//! node, headers, changes, blocks} (`fanOut`; shape.watchEvents). The record step's restatement of a
//! subject's status that changes nothing is raised as before but told to no one (shape.recordFacts).
//!
//! The chain stage (skein next, 2026-11-30; plan-chain-stage.md section I): every BEEF enters
//! through this app, installed as `chain`, before any handler knows of it. Its functions as checks
//! (calls, `check: true`): `beef` (chain.beef, door 1: a request whose whole body is a BEEF, proven;
//! the blocks named; the package handed back with the body replaced by the envelope; the envelope),
//! `validate` (door 2: another app's check hands it {beef: bytes} from a field only it knows; the
//! envelope and the blocks), `proof` (chain.proof). The kernel keeps every envelope this app
//! answered for an arrival, and at COMMIT calls `recheck {envelopes}` (at the tip: nothing spent by
//! a held other, headers still ours, txid-only entries still held, no two envelopes spending one
//! output); when the entry is processed, before the handler, it runs the step `record` (args {fn:
//! "record", envelopes}: each recorded without proving again, then subscriptions, facts, the state
//! saved, broadcasts). Step 1: `registered`, the register row's recheck. Its in-VM call:
//! `ingest {beef}` from another app's step, for a transaction
//! made inside a handler — always verified in full, recorded in that step, each transaction left
//! unproven broadcast (an emit), answered {txid, status, height?, reason?, by?}. src/checks.zig
//! holds them, pure.
//!
//! The header chain is the host's (shruggr/skein#156): kept once per host by
//! its kernel process, in the `host/chain` set every instance reads. A `chain`
//! event points this state's `headers` and `heights` at the host chain
//! record's (skein-sdk `State.pointAt`): no copy; a reorg the host chain took
//! reverts the proofs above the fork, as a heavier branch always did.
//!
//! Every status of a transaction a step comes to is recorded (the state) and emitted as the fact
//! `<app>/tx/<txid>`, in four words (0.10.0, David 2026-11-09): `pending` (at intake: held, broadcast
//! asked for; until a rejection or a proof), `seen` (only after a reorg, with `reason: "reorged"`),
//! `mined` (`height`), `rejected` (`reason`; `by` the winner of a double spend or the root of an
//! input-rejected cascade). EVERY transaction gets one at intake (skein-sdk 0.19.0 `added`): the host
//! follows it (SPEC 6). None is final: a later proof is `mined`.
//!
//! Output states (0.10.0): when the app first holds a transaction T it subscribes its fn
//! `outputs` to `<app>/tx/<T>`; each status fact of T steps it — the outputs T spends walked
//! from the chain state, each posted as `<app>/output/<txid>.<vout>` {state: spent |
//! rolledBack, spentBy} when it differs from the latest one (shape.outputEvents).
//!
//! Proof linkages (0.11.0): every transaction a saved path covers is raised once as
//! `<app>/proof/<txid>` {block, height, position} (skein-sdk 0.21.0 `State.linked`); a transaction
//! taken in subscribes its fn `proof` to it; that step settles what the proof settles and raises
//! `<app>/tx/<txid>` mined (shape.provenFacts). Every other dependency likewise, re-read from the
//! state on each wake: `parents` on each input's `<app>/tx/<parent>` (shape.parentFacts:
//! input-rejected by the root, or revived and broadcast again), `block` on a mined transaction's
//! `<app>/block/<hash>` (shape.blockFacts: seen/reorged, or mined again).
//!
//! Every step keeps a result record:
//!   {kind: "chain-result", op: "pointer" | "merkle" | "rejected", chain?: {root, height, fork}, txid?, txStatus?, outcome?, facts?: [{event, status}], state}
//!   {kind: "chain-result", op: "outputs", txid, posted}   (a status fact's subscription step; the output facts not listed)
//!   {kind: "chain-result", op: "register", watcher, txids, watched, state}   (kept; the handler answers)
//! and prints its CID; the request handler (`rejected`) prints its answer instead.
const std = @import("std");
const c = @import("chain");
const vm = @import("vm.zig");
const shape = @import("shape.zig");
const checks = @import("checks.zig");
const chaindoor = @import("chaindoor");

const cbor = c.cbor;
const Value = cbor.Value;
const State = c.state.State;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub fn main() u8 {
    return vm.main("chain", run);
}

/// The app's name (its program record's `app`; none: a genesis-wired program, "chain") and record.
fn configure(a: Allocator, in: Value) !shape.Config {
    const s = vm.store();
    var app: ?[]const u8 = null;
    if (in.getCid("thread")) |t| if ((try s.getValue(a, t)).getCid("program")) |p| {
        app = (try s.getValue(a, p)).getText("app");
    };
    var record: ?Value = null;
    if (app) |n| if (try vm.head(a, try std.fmt.allocPrint(a, "{s}/app", .{n}))) |root| {
        const r = try s.getValue(a, root);
        if (eql(u8, r.getText("kind") orelse "", "app")) record = r;
    };
    return shape.configOf(app, record, in.get("defaults"));
}

const Step = struct {
    a: Allocator,
    conf: shape.Config,
    st: State,
    fields: std.ArrayList(cbor.Entry) = .empty,

    fn field(self: *Step, key: []const u8, v: Value) !void {
        try self.fields.append(self.a, .{ .key = key, .value = v });
    }
    fn hex(self: *Step, txid: [32]u8) !Value {
        return .{ .text = try self.a.dupe(u8, &c.header.toHex(txid)) };
    }
};

/// The row handlers (etc/app.json): the pointer event, the proof event, the rejection request.
const POINTER_FN = "pointer";
const MERKLE_FN = "merkle";
const REJECTED_FN = "rejected";
/// Step 1, the node: the register row's handler (request /chain/register) and its recheck (a call).
const REGISTER_FN = "register";
const REGISTERED_FN = "registered";

/// The chain stage's step (plan-chain-stage.md I.6): the kernel runs it when an entry carrying
/// `door.chain` is processed, before the handler, with args {fn: "record", envelopes}.
const RECORD_FN = "record";

fn run(a: Allocator) anyerror!void {
    const in = try vm.input(a);
    if (eql(u8, in.getText("kind") orelse "", "call")) return onCall(a, in);
    const conf = try configure(a, in);
    const s = vm.store();
    const head_name = try conf.stateHead(a);
    const state = try vm.head(a, head_name);
    var p = Step{ .a = a, .conf = conf, .st = try loadState(a, s, state, conf.network) };
    p.st.now = @intCast(in.getUint("at") orelse return error.BadInput);
    const args = in.get("args") orelse return error.BadInput;
    const func = args.getText("fn") orelse "";

    // The chain stage: the entry's envelopes recorded before its handler runs.
    if (eql(u8, func, RECORD_FN)) return onRecord(a, &p, args, state, head_name);
    // 0.10.0: a status fact of a transaction we hold steps the subscription made when it was taken in.
    if (eql(u8, func, OUTPUTS_FN) and args.getCid("event") != null) return onOutputs(a, &p, args);
    // 0.11.0: a linkage fact of a transaction we hold steps the subscription made when it was taken in.
    if (eql(u8, func, PROOF_FN) and args.getCid("event") != null) return onProven(a, &p, args, state, head_name);
    // 0.11.0: a parent's status fact, and a block's place, step the subscriptions made for what depends on them.
    if (eql(u8, func, PARENTS_FN) and args.getCid("event") != null) return onParents(a, &p, args, state, head_name);
    if (eql(u8, func, CHILDREN_FN) and args.getCid("event") != null) return onChildren(a, &p, args, state, head_name);
    if (eql(u8, func, BLOCK_FN) and args.getCid("event") != null) return onBlock(a, &p, args, state, head_name);

    // Step 1, the node: the register row's handler.
    if (eql(u8, func, REGISTER_FN)) return onRegister(a, &p, args, state, head_name);

    var answer: ?Value = null;
    if (eql(u8, func, POINTER_FN) or eql(u8, func, MERKLE_FN)) {
        const ev = try s.getValue(a, args.getCid("event") orelse return error.BadInput);
        try onEvent(&p, func, ev);
    } else if (eql(u8, func, REJECTED_FN)) {
        answer = try onRejected(&p, args);
    } else return error.BadInput;

    // 0.8.0 (David 2026-11-09): every status of a transaction this step came to — rejected,
    // mined (with its height), reorged — is recorded (the state) and emitted as the fact
    // `<app>/tx/<txid>` {status, height?}. A reorg this step turned proven transactions back to
    // unproven is broadcast nowhere (0.7.1): the fact `reorged`; the new proof arrives as the first
    // did, and is the fact `mined` again.
    // 0.10.0: each transaction newly held is tied to its outputs' states: its status fact steps
    // `outputs` (subscribed here; a subscription made in this step hears this step's facts too).
    try subscribeAdded(a, &p.st, conf.app);
    // 0.11.0: every linkage a saved path established this step is a fact, `<app>/proof/<txid>`;
    // every block a linkage names that moved, `<app>/block/<hash>`.
    for (try shape.proofEvents(a, &p.st, conf.app)) |e| _ = try vm.emitEvent(a, e);
    for (try shape.blockEvents(a, &p.st, conf.app)) |e| _ = try vm.emitEvent(a, e);
    const facts = try shape.statusEvents(a, &p.st, conf.app, null);
    try raise(a, &p.st, conf.app, facts);
    if (facts.len > 0) {
        const names = try a.alloc(Value, facts.len);
        for (facts, names) |e, *nm| nm.* = .{ .map = try a.dupe(cbor.Entry, &.{
            .{ .key = "event", .value = e.get("event").? },
            .{ .key = "status", .value = e.get("status").? },
        }) };
        try p.field("facts", .{ .array = names });
    }

    const new_state = try p.st.save();
    if (state == null or !eql(u8, state.?, new_state)) try vm.advance(head_name, new_state);
    try fanOut(a, &p.st, conf.app, new_state, facts);
    var out: std.ArrayList(cbor.Entry) = .empty;
    try out.appendSlice(a, &.{
        .{ .key = "kind", .value = .{ .text = "chain-result" } },
        .{ .key = "op", .value = .{ .text = func } },
    });
    try out.appendSlice(a, p.fields.items);
    try out.append(a, .{ .key = "state", .value = .{ .cid = new_state } });
    const rec: Value = .{ .map = out.items };
    if (answer) |ans| {
        try vm.keep(try vm.store().putValue(a, rec));
        return vm.answer(a, ans);
    }
    _ = try vm.finish(a, rec);
}

/// The function the app subscribes, per transaction taken in, to its status fact `<app>/tx/<txid>`.
const OUTPUTS_FN = "outputs";

/// The chain state, opened: one written before 0.11.0 (skein-sdk 0.21.0's `shape`) is refused by name.
fn loadState(a: Allocator, s: c.store.Store, state: ?[]const u8, network: c.chain.Network) !State {
    return State.load(a, s, state, network) catch |e| switch (e) {
        error.ChainStateBeforeLinkages => vm.refuse("chain state from before 0.11.0: relaunch on a fresh home"),
        else => e,
    };
}

/// The function the app subscribes, per transaction taken in, to its linkage fact `<app>/proof/<txid>`.
const PROOF_FN = "proof";

/// The function the app subscribes, per input transaction of a transaction taken in, to that
/// parent's status fact `<app>/tx/<parent>` (one subscription per parent: it steps all its children).
const PARENTS_FN = "parents";

/// The function the app subscribes, per block a mined transaction is in, to `<app>/block/<hash>`.
const BLOCK_FN = "block";

/// The function the app subscribes, per transaction taken in, to its own `<app>/tx/<txid>` on behalf
/// of its parents (a proven child lifts a parent's rejection).
const CHILDREN_FN = "children";

/// 0.10.0: every transaction this step newly held — its status fact steps `outputs`. 0.11.0: its
/// linkage fact steps `proof`, and each of its parents' status facts steps `parents` (a fact made in
/// this step too: a subscription made in a step hears that step's facts; one made before it is read
/// at intake — the status at intake is the state's).
fn subscribeAdded(a: Allocator, st: *State, app: []const u8) !void {
    for (st.added.items) |t| {
        try vm.on(try shape.txName(a, app, t), OUTPUTS_FN);
        try vm.on(try shape.txName(a, app, t), CHILDREN_FN);
        try vm.on(try shape.proofName(a, app, t), PROOF_FN);
        const raw = (try st.txRaw(t)) orelse continue;
        const tx = try c.bsvz.transaction.Transaction.parse(a, raw);
        for (tx.inputs) |in| {
            const prev = in.previous_outpoint;
            if (prev.index == 0xffffffff and std.mem.allEqual(u8, &prev.txid.bytes, 0)) continue;
            try vm.on(try shape.txName(a, app, prev.txid.bytes), PARENTS_FN); // the kernel keeps one per name
        }
    }
}

/// Emit status facts; a `mined` one ties its transaction to its block: `<app>/block/<hash>` steps
/// `block` (one subscription per block: it steps every transaction mined in it).
fn raise(a: Allocator, st: *State, app: []const u8, facts: []const Value) !void {
    for (facts) |e| {
        _ = try vm.emitEvent(a, e);
        if (!eql(u8, e.getText("status") orelse "", "mined")) continue;
        // A `mined` fact is raised only for a transaction linked on our best chain: its name ends in
        // its txid and it has a block, or the fact is wrong — an error, never skipped.
        const t = try tailHash(e.getText("event").?);
        if ((try st.proofBlock(t)) == null) return error.MinedWithoutLinkage;
        try wireBlock(a, st, app, t);
    }
}

/// Step 1, the node: after a step saved its state (`node`), each watcher of a transaction among the
/// status facts `facts` hears ONE event `<app>/watch/<handle>/<callback>` listing them (shape.watchEvents).
/// Emitted after the save, so every status fact keeps its place; nothing when no one watches.
fn fanOut(a: Allocator, st: *State, app: []const u8, node: []const u8, facts: []const Value) !void {
    for (try shape.watchEvents(a, st, app, node, headersOf(st), facts)) |e| _ = try vm.emitEvent(a, e);
}

/// The root of the saved state's height → header map (what `Chain.at` reads; after a `chain` event,
/// the host chain record's), or null: a watch event's `headers`.
fn headersOf(st: *State) ?[]const u8 {
    return st.map("headers").root;
}

/// A transaction proven on our best chain is tied to the block its linkage names (`block` on
/// `<app>/block/<hash>`; the kernel keeps one subscription per name).
fn wireBlock(a: Allocator, st: *State, app: []const u8, t: [32]u8) !void {
    if (!(try st.holds(t)) or (try st.status(t)) != .proven) return;
    const b = (try st.proofBlock(t)) orelse return error.MinedWithoutLinkage;
    try vm.on(try shape.blockName(a, app, b), BLOCK_FN);
}

fn latestReader() shape.Latest {
    const S = struct {
        var dummy: u8 = 0;
        fn f(_: *anyopaque, al: Allocator, n: []const u8) anyerror!?Value {
            return vm.latestEvent(al, n);
        }
    };
    return .{ .ptr = &S.dummy, .f = S.f };
}

/// The txid or block hash a fact name ends with (`…/<hex>`).
fn tailHash(name: []const u8) ![32]u8 {
    return c.header.fromHex(name[(std.mem.lastIndexOfScalar(u8, name, '/') orelse return error.BadInput) + 1 ..]) catch error.BadInput;
}

/// Save the state when it changed; keep the step's result record.
fn finishStep(a: Allocator, p: *Step, state: ?[]const u8, head_name: []const u8, op: []const u8, subject: [32]u8, facts: []const Value) !void {
    const new_state = try p.st.save();
    if (state == null or !eql(u8, state.?, new_state)) try vm.advance(head_name, new_state);
    try fanOut(a, &p.st, p.conf.app, new_state, facts);
    _ = try vm.finish(a, .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "kind", .value = .{ .text = "chain-result" } },
        .{ .key = "op", .value = .{ .text = op } },
        .{ .key = "txid", .value = try p.hex(subject) },
        .{ .key = "facts", .value = .{ .uint = facts.len } },
        .{ .key = "state", .value = .{ .cid = new_state } },
    }) });
}

/// 0.11.0: a parent's status fact — its subscription's step. Every held child is re-derived from the
/// state; the facts raised (which step the children's own children in turn); a revived child is
/// broadcast again.
fn onParents(a: Allocator, p: *Step, args: Value, state: ?[]const u8, head_name: []const u8) !void {
    const parent = try tailHash(args.getText("box") orelse return error.BadInput);
    const facts = try shape.parentFacts(a, &p.st, p.conf.app, parent);
    try raise(a, &p.st, p.conf.app, facts);
    for (p.st.revived.items) |t| try vm.broadcast(a, t, (try p.st.beefOf(t)).?);
    try finishStep(a, p, state, head_name, PARENTS_FN, parent, facts);
}

/// 0.11.0: a transaction's status fact, on behalf of its parents — its `children` subscription's step.
/// Each held parent is re-derived from the state (a proven child lifts its rejection); a revived one
/// is broadcast again.
fn onChildren(a: Allocator, p: *Step, args: Value, state: ?[]const u8, head_name: []const u8) !void {
    const child = try tailHash(args.getText("box") orelse return error.BadInput);
    const facts = try shape.childFacts(a, &p.st, p.conf.app, child);
    try raise(a, &p.st, p.conf.app, facts);
    for (p.st.revived.items) |t| try vm.broadcast(a, t, (try p.st.beefOf(t)).?);
    try finishStep(a, p, state, head_name, CHILDREN_FN, child, facts);
}

/// 0.11.0: a block's place changed — its subscription's step. What was mined in it is re-read from
/// the state and its facts raised (`seen`/`reorged`, or `mined` again).
fn onBlock(a: Allocator, p: *Step, args: Value, state: ?[]const u8, head_name: []const u8) !void {
    const hash = try tailHash(args.getText("box") orelse return error.BadInput);
    const rec = try vm.store().getValue(a, args.getCid("event").?);
    const height: u32 = @intCast(rec.getUint("height") orelse return error.BadEvent);
    const facts = try shape.blockFacts(a, &p.st, p.conf.app, hash, height, latestReader());
    try raise(a, &p.st, p.conf.app, facts);
    try finishStep(a, p, state, head_name, BLOCK_FN, hash, facts);
}

/// 0.11.0 (David 2026-11-10): a linkage fact of a transaction `t` we hold — its subscription's step.
/// The state is read: what the linkage settles is written (double spends, its broadcast record), and
/// `t`'s `mined` fact raised when it is proven and the latest fact is not already that.
fn onProven(a: Allocator, p: *Step, args: Value, state: ?[]const u8, head_name: []const u8) !void {
    const t = try tailHash(args.getText("box") orelse return error.BadInput);
    const facts = try shape.provenFacts(a, &p.st, p.conf.app, t, latestReader());
    try raise(a, &p.st, p.conf.app, facts);
    // The block subscription follows the linkage, not the fact: re-linked at the same height (no new
    // `mined` fact), it is still tied to its new block.
    try wireBlock(a, &p.st, p.conf.app, t);
    try finishStep(a, p, state, head_name, PROOF_FN, t, facts);
}

/// 0.10.0 (David 2026-11-09): a status fact of a transaction `t` — its subscription's step. Each output
/// `t` spends is walked from the chain state and its state posted as `<app>/output/<txid>.<vout>`
/// when it differs from the latest one (shape.outputEvents). Writes no state.
fn onOutputs(a: Allocator, p: *Step, args: Value) !void {
    const name = args.getText("box") orelse return error.BadInput;
    const t = c.header.fromHex(name[(std.mem.lastIndexOfScalar(u8, name, '/') orelse return error.BadInput) + 1 ..]) catch return error.BadInput;
    var dummy: u8 = 0;
    const latest = shape.Latest{ .ptr = &dummy, .f = struct {
        fn f(_: *anyopaque, al: Allocator, n: []const u8) anyerror!?Value {
            return vm.latestEvent(al, n);
        }
    }.f };
    const events = try shape.outputEvents(a, &p.st, p.conf.app, t, latest);
    for (events) |e| _ = try vm.emitEvent(a, e);
    _ = try vm.finish(a, .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "kind", .value = .{ .text = "chain-result" } },
        .{ .key = "op", .value = .{ .text = OUTPUTS_FN } },
        .{ .key = "txid", .value = try p.hex(t) },
        .{ .key = "posted", .value = .{ .uint = events.len } },
    }) });
}

/// The pointer event (`pointer`: the host's headers intake) or a proof event (`merkle`: checked by
/// chain.proof before its entry).
fn onEvent(p: *Step, func: []const u8, ev: Value) !void {
    const kind = ev.getText("kind") orelse return error.BadEvent;
    try p.field("event", .{ .text = kind });
    if (eql(u8, func, POINTER_FN)) {
        if (!eql(u8, kind, "chain")) return error.BadEvent;
        // shruggr/skein#156: the host chain's record (read through the host/chain exception, #133).
        const root = ev.getCid("root") orelse return error.BadEvent;
        const got = try p.st.pointAt(root);
        try p.field("chain", .{ .map = try p.a.dupe(cbor.Entry, &.{
            .{ .key = "root", .value = .{ .cid = root } },
            .{ .key = "height", .value = .{ .uint = got.height } },
            .{ .key = "fork", .value = .{ .uint = got.fork } },
        }) });
        return;
    }
    if (!eql(u8, kind, "proof")) return error.BadEvent;
    const txid = checks.proofTxid(ev) orelse return error.BadEvent;
    try p.field("txid", try p.hex(txid));
    // Checked before the entry (chain.proof). A header that moved between the check and this step
    // (a pointer event in between) is what is left to meet here: recorded as its outcome.
    const outcome = p.st.applyStatus(txid, "MINED", ev.getBytes("path") orelse return error.BadEvent) catch |e| switch (e) {
        error.UnknownTransaction, error.RootMismatch, error.BadProof => {
            try p.field("outcome", .{ .text = if (e == error.UnknownTransaction) "unknown" else @errorName(e) });
            return;
        },
        else => return e,
    };
    try p.field("outcome", .{ .text = @tagName(outcome) });
}

/// A rejection at `/chain/rejected` (role chain.status: the host's status service): body dag-cbor
/// {txid, txStatus}. Only a rejection word changes anything; a transaction not held: `unknown`.
/// → the answer {status: 200, type, body: {txid, outcome}} (400: no txid).
fn onRejected(p: *Step, args: Value) !Value {
    const a = p.a;
    const body = cbor.decode(a, args.getBytes("body") orelse "") catch Value.null;
    const txid = if (body == .map) (c.header.fromHex(body.getText("txid") orelse "") catch null) else null;
    const t = txid orelse return httpAnswer(a, 400, .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "error", .value = .{ .text = "want dag-cbor {txid: <64 hex>, txStatus}" } }}) });
    try p.field("txid", try p.hex(t));
    const ts = body.getText("txStatus") orelse "";
    try p.field("txStatus", .{ .text = ts });
    // Proofs are never signed (SPEC 6): a rejection carries no path.
    const outcome: []const u8 = if (p.st.applyStatus(t, ts, null)) |o| @tagName(o) else |e| switch (e) {
        error.UnknownTransaction => "unknown",
        else => return e,
    };
    try p.field("outcome", .{ .text = outcome });
    return httpAnswer(a, 200, .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "txid", .value = try p.hex(t) },
        .{ .key = "outcome", .value = .{ .text = outcome } },
    }) });
}

/// Step 1, the node: the register row's handler (request /chain/register, reached only through the
/// host's chain service; its checks and both rechecks passed and the record step recorded the BEEF).
/// The watcher the query names watches every transaction of the BEEF (args.body, the envelope), parents
/// first; the state saved; when any row is new, ONE event to that watcher listing those transactions
/// with their status as it stands. Answered {status: 200, body: dag-cbor {txids: [<hex>, …]}} (every
/// transaction of the BEEF, parents first); the result record {kind: "chain-result", op: "register",
/// watcher, txids, watched, state} kept.
fn onRegister(a: Allocator, p: *Step, args: Value, state: ?[]const u8, head_name: []const u8) !void {
    const w = switch (try checks.watcherOf(a, args.getText("query") orelse "")) {
        .bad => |why| return vm.refuse(why),
        .ok => |x| x,
    };
    const got = try checks.register(a, &p.st, vm.store(), args.get("body") orelse return error.BadInput, w.id);
    const new_state = try p.st.save();
    if (state == null or !eql(u8, state.?, new_state)) try vm.advance(head_name, new_state);
    if (try shape.watchEvent(a, &p.st, p.conf.app, w.id, new_state, headersOf(&p.st), got.new)) |e| _ = try vm.emitEvent(a, e);
    const txids = try a.alloc(Value, got.txids.len);
    for (got.txids, txids) |t, *x| x.* = try p.hex(t);
    try vm.keep(try vm.store().putValue(a, .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "kind", .value = .{ .text = "chain-result" } },
        .{ .key = "op", .value = .{ .text = REGISTER_FN } },
        .{ .key = "watcher", .value = .{ .text = w.id } },
        .{ .key = "txids", .value = .{ .array = txids } },
        .{ .key = "watched", .value = .{ .uint = got.new.len } },
        .{ .key = "state", .value = .{ .cid = new_state } },
    }) }));
    return vm.answer(a, try httpAnswer(a, 200, .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "txids", .value = .{ .array = txids } }}) }));
}

fn httpAnswer(a: Allocator, status: u64, body: Value) !Value {
    return .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "status", .value = .{ .uint = status } },
        .{ .key = "type", .value = .{ .text = "application/cbor" } },
        .{ .key = "body", .value = .{ .bytes = try cbor.encode(a, body) } },
    }) };
}

/// The chain stage's `record` step (plan-chain-stage.md I.6): every envelope the entry carries
/// (`args.envelopes`, the kernel's copy of `door.chain`), in order, recorded without proving again
/// (checks.recordStage); then, as `ingest` does, each newly held transaction subscribed, the proof and
/// status facts raised (each envelope's subject's status too), the state saved and advanced, and each
/// transaction left unproven broadcast. Ends finished with its result record {kind: "chain-result",
/// op: "record", txids: [<each subject>], facts, state} (the kernel reads no answer). Any failure
/// fails the step: the kernel stops the instance at that entry.
fn onRecord(a: Allocator, p: *Step, args: Value, state: ?[]const u8, head_name: []const u8) !void {
    const envs = args.getArray("envelopes") orelse return error.BadInput;
    const app = p.conf.app;
    const got = try checks.recordStage(a, &p.st, envs);
    try subscribeAdded(a, &p.st, app);
    for (try shape.proofEvents(a, &p.st, app)) |e| _ = try vm.emitEvent(a, e);
    // Each subject's status as it stands is raised too, also when it was held before (as `ingest`
    // answers it); step 1: its watchers hear it only when it changed (shape.recordFacts).
    const subjects = try a.alloc([32]u8, got.len);
    for (got, subjects) |g, *t| t.* = g.txid;
    const facts = try shape.recordFacts(a, &p.st, app, subjects, latestReader());
    try raise(a, &p.st, app, facts.raised);
    const new_state = try p.st.save();
    if (state == null or !eql(u8, state.?, new_state)) try vm.advance(head_name, new_state);
    try fanOut(a, &p.st, app, new_state, facts.told);
    const txids = try a.alloc(Value, got.len);
    for (got, txids) |g, *t| {
        for (g.registered) |r| try vm.broadcast(a, r, (try p.st.beefOf(r)).?);
        t.* = try p.hex(g.txid);
    }
    _ = try vm.finish(a, .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "kind", .value = .{ .text = "chain-result" } },
        .{ .key = "op", .value = .{ .text = RECORD_FN } },
        .{ .key = "txids", .value = .{ .array = txids } },
        .{ .key = "facts", .value = .{ .uint = facts.raised.len } },
        .{ .key = "state", .value = .{ .cid = new_state } },
    }) });
}

/// A call (`kind: "call"`): the checks (`check: true`: `beef`, `validate`, `proof`), the chain
/// stage's `recheck` at COMMIT, and the in-VM `ingest` (from a step).
fn onCall(a: Allocator, in: Value) !void {
    const name = in.getText("fn") orelse "";
    if (eql(u8, name, "ingest")) return ingestCall(a, in);
    const arg = in.getBytes("arg") orelse return error.BadInput;
    const s = vm.store();
    const conf = shape.Config{}; // a call names no program: the app named "chain"
    const state = try vm.head(a, try conf.stateHead(a));
    if (eql(u8, name, "beef") or eql(u8, name, "validate")) {
        const out = if (eql(u8, name, "beef")) try checks.beef(a, reader(), state, arg) else try checks.validate(a, reader(), state, arg);
        for (out.blocks) |b| try s.putBlock(b.cid, b.bytes);
        return vm.write(out.answer);
    }
    const network = if (state) |sc| c.chain.Network.parse((try s.getValue(a, sc)).getText("network") orelse "") orelse .main else .main;
    var st = try loadState(a, s, state, network);
    const v = try cbor.decode(a, arg);
    if (eql(u8, name, "proof")) {
        const ev = v.get("event") orelse return vm.write(try checks.rejectBytes(a, .{ .status = 400, .code = "ERR_PROOF", .reason = "chain.proof is an event row's check" }));
        return vm.write(if (try checks.proof(a, &st, ev)) |r| try checks.rejectBytes(a, r) else try checks.passBytes(a));
    }
    if (eql(u8, name, "recheck")) {
        const envs = v.getArray("envelopes") orelse return error.BadInput;
        return vm.write(if (try checks.recheck(a, &st, s, envs)) |r| try checks.rejectBytes(a, r) else try checks.passBytes(a));
    }
    if (eql(u8, name, REGISTERED_FN)) return vm.write(if (try checks.registered(a, &st, s, v)) |r| try checks.rejectBytes(a, r) else try checks.passBytes(a));
    return error.UnknownFn;
}

/// The instance's store as chaindoor reads it: a block not held is null.
fn reader() chaindoor.check.Reader {
    const G = struct {
        var dummy: u8 = 0;
        fn get(_: *anyopaque, al: Allocator, cid: []const u8) anyerror!?[]u8 {
            const b = vm.store().get(al, cid) catch return null;
            return try al.dupe(u8, b);
        }
    };
    return .{ .ctx = &G.dummy, .get = G.get };
}

/// `ingest {beef}` as an in-VM call (0.10.0, David 2026-11-09; SPEC 6): from a program's step, the
/// chain app takes the BEEF in as part of that step — every transaction recorded and its state
/// advanced (in the chain app's own scope), each newly held one subscribed (`outputs`) and given its
/// status fact, each left unproven broadcast (the event the host carries). For a transaction made
/// inside a handler (the swap a validator signed in its step): always verified in full — its own
/// scripts; a parent taken from the BEEF, else from what the instance holds (held and not rejected),
/// not proven again (the chain stage, 2026-11-30). An arrival's BEEF is not handed here: the chain
/// stage recorded it before the handler (`record`). Answers the subject's status in the four words
/// (shape.ingestAnswer). A kernel call (no step) is refused: it writes.
fn ingestCall(a: Allocator, in: Value) !void {
    const step = in.get("step") orelse return vm.refuse("ingest writes: call it from a step");
    const s = vm.store();
    // The app named "chain" (a call names no program; the name is the app's identity), its record's config.
    var record: ?Value = null;
    if (try vm.head(a, "chain/app")) |root| {
        const r = try s.getValue(a, root);
        if (eql(u8, r.getText("kind") orelse "", "app")) record = r;
    }
    const conf = try shape.configOf("chain", record, in.get("defaults"));
    const head_name = try conf.stateHead(a);
    const state = try vm.head(a, head_name);
    var st = try loadState(a, s, state, conf.network);
    st.now = @intCast(step.getUint("at") orelse in.getUint("now") orelse return error.BadInput);
    const arg = try cbor.decode(a, in.getBytes("arg") orelse return error.BadInput);
    if (arg != .map) return vm.refuse("args: want a map");
    const got = checks.record(a, &st, s, arg) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.BadArgs => return vm.refuse("args.beef: want a BEEF envelope, or a BEEF (bytes, or hex)"),
        error.BadEnvelope => return vm.refuse("args.beef: not a BEEF envelope over a pointer record held here"),
        else => return vm.refuse(try std.fmt.allocPrint(a, "ingest: {s}", .{@errorName(e)})),
    };
    try subscribeAdded(a, &st, conf.app);
    for (try shape.proofEvents(a, &st, conf.app)) |e| _ = try vm.emitEvent(a, e);
    const facts = try shape.statusEvents(a, &st, conf.app, got.txid);
    try raise(a, &st, conf.app, facts);
    const new_state = try st.save();
    if (state == null or !eql(u8, state.?, new_state)) try vm.advance(head_name, new_state);
    try fanOut(a, &st, conf.app, new_state, facts);
    for (got.registered) |t| try vm.broadcast(a, t, (try st.beefOf(t)).?);
    return vm.answer(a, try shape.ingestAnswer(a, &st, conf.app, got.txid));
}
