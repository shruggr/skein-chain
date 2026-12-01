//! The chain app's pure parts, tested natively (test.zig): its configuration
//! (from its app record, else the genesis defaults) and the facts it raises.
const std = @import("std");
const c = @import("chain");

const cbor = c.cbor;
const Value = cbor.Value;
const State = c.state.State;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// What the app runs with.
pub const Config = struct {
    /// The app's name: the prefix of its heads and facts (`<app>/app`, `<app>/state`).
    app: []const u8 = "chain",
    network: c.chain.Network = .main,

    pub fn stateHead(self: Config, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}/state", .{self.app});
    }
};

/// The configuration: `config.chain` of the app record (`network`: "main" | "test" | "regtest")
/// where it says, else the genesis default `walletNetwork`, else mainnet. `app`: the name the program record names (null:
/// a genesis-wired program — "chain").
pub fn configOf(app: ?[]const u8, record: ?Value, defaults: ?Value) !Config {
    var conf = Config{};
    if (app) |n| conf.app = n;
    if (defaults) |d| {
        if (d.getText("walletNetwork")) |n| conf.network = c.chain.Network.parse(n) orelse return error.BadConfig;
    }
    const ch = if (record) |r| (if (r.get("config")) |x| x.get("chain") else null) else null;
    if (ch) |x| {
        if (x != .map) return error.BadConfig;
        if (x.get("network")) |n| conf.network = c.chain.Network.parse(if (n == .text) n.text else return error.BadConfig) orelse return error.BadConfig;
    }
    return conf;
}

fn txidText(a: Allocator, txid: [32]u8) !Value {
    return .{ .text = try a.dupe(u8, &c.header.toHex(txid)) };
}

/// The fact name of a transaction's status: `<app>/tx/<txid hex>`.
pub fn txName(a: Allocator, app: []const u8, txid: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/tx/{s}", .{ app, &c.header.toHex(txid) });
}

/// The fact name of an output's state (0.10.0): `<app>/output/<txid hex>.<vout>`.
pub fn outputName(a: Allocator, app: []const u8, txid: [32]u8, vout: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/output/{s}.{d}", .{ app, &c.header.toHex(txid), vout });
}

/// A transaction's status as a fact (0.10.0, David 2026-11-09): the emit `{event: "<app>/tx/<txid
/// hex>", status, height?, reason?, by?}` — `status` one of four: "pending" (held, unproven, not
/// rejected: its broadcast asked for), "seen" (0.12.0: only after a reorg, with `reason` "reorged" —
/// it was mined and its block left our best chain; no status from the network makes it), "mined"
/// (with `height`, its block's on our best chain), "rejected" (with `reason`; `by` the winner of a
/// double spend, or the cascade's root for "input-rejected"). None is final.
pub fn statusEvent(a: Allocator, app: []const u8, txid: [32]u8, status: []const u8, height: ?u64, reason: ?[]const u8, by: ?[32]u8) !Value {
    var es: std.ArrayList(cbor.Entry) = .empty;
    try es.appendSlice(a, &.{
        .{ .key = "event", .value = .{ .text = try txName(a, app, txid) } },
        .{ .key = "status", .value = .{ .text = status } },
    });
    if (height) |h| try es.append(a, .{ .key = "height", .value = .{ .uint = h } });
    if (reason) |r| try es.append(a, .{ .key = "reason", .value = .{ .text = r } });
    if (by) |b| try es.append(a, .{ .key = "by", .value = try txidText(a, b) });
    return .{ .map = es.items };
}

/// The height of a proven transaction's block on our best chain (null: not proven).
fn minedHeight(st: *State, txid: [32]u8) !?u64 {
    if ((try st.status(txid)) != .proven) return null;
    const r = (try st.proofRecord(txid)) orelse return null;
    const h = (try st.chain().heightOf(c.store.bitcoinHash(r.block) orelse return null)) orelse return null;
    return h;
}

/// A held transaction's status as it stands: proven "mined"; rejected "rejected" (its settlement's
/// reason and cause); unproven "pending" (0.12.0: no network status accepts it any more).
pub fn statusNow(a: Allocator, st: *State, app: []const u8, txid: [32]u8) !Value {
    return switch (try st.status(txid)) {
        .proven => statusEvent(a, app, txid, "mined", try minedHeight(st, txid), null, null),
        .rejected => blk: {
            const r = (try st.rejectionOf(txid)) orelse break :blk statusEvent(a, app, txid, "rejected", null, "rejected", null);
            break :blk statusEvent(a, app, txid, "rejected", null, r.reason, r.by);
        },
        .unproven => statusEvent(a, app, txid, "pending", null, null, null),
    };
}

/// Every status this step came to, as facts, in order (0.10.0):
///   - each transaction a reorg turned back to unproven (`st.reverted`): "seen", reason "reorged";
///   - each state change of a transaction with a registered broadcast (`st.changes`): "mined" with
///     its height, "rejected" with its reason and cause (0.12.0: no "seen" from a network status);
///   - each transaction this step newly held (`st.added`, skein-sdk 0.19.0): its status at intake
///     ("pending", "mined", "rejected") — every transaction gets one;
///   - an ingest's subject: its status as it stands, also when it was held before.
/// A transaction's same status twice in one step is one fact.
pub fn statusEvents(a: Allocator, st: *State, app: []const u8, ingested: ?[32]u8) ![]Value {
    const Said = struct { txid: [32]u8, status: []const u8 };
    var said: std.ArrayList(Said) = .empty;
    var out: std.ArrayList(Value) = .empty;
    const add = struct {
        fn f(al: Allocator, ss: *std.ArrayList(Said), o: *std.ArrayList(Value), txid: [32]u8, ev: Value) !void {
            const status = ev.getText("status").?;
            for (ss.items) |x| if (eql(u8, &x.txid, &txid) and eql(u8, x.status, status)) return;
            try ss.append(al, .{ .txid = txid, .status = status });
            try o.append(al, ev);
        }
    }.f;
    for (st.changes.items) |ch| try add(a, &said, &out, ch.txid, switch (ch.state) {
        .proven => try statusEvent(a, app, ch.txid, "mined", try minedHeight(st, ch.txid), null, null),
        .rejected => try statusEvent(a, app, ch.txid, "rejected", null, ch.detail, ch.by),
        // 0.11.0: an `input-rejected` that no longer holds: its status as the state has it now.
        .revived => try statusNow(a, st, app, ch.txid),
    });
    for (st.added.items) |t| try add(a, &said, &out, t, try statusNow(a, st, app, t));
    if (ingested) |t| if (try st.holds(t)) try add(a, &said, &out, t, try statusNow(a, st, app, t));
    return out.items;
}

/// The fact name of a transaction's linkage to where its proof is (0.11.0): `<app>/proof/<txid hex>`.
pub fn proofName(a: Allocator, app: []const u8, txid: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/proof/{s}", .{ app, &c.header.toHex(txid) });
}

/// The linkages this step established (0.11.0, David 2026-11-10), as facts: for each transaction
/// a saved merkle path newly linked to its block — held or not (skein-sdk 0.21.0 `State.linked`, the
/// one writer's list) — `{event: "<app>/proof/<txid>", block: <block hash hex>, height, position}`.
pub fn proofEvents(a: Allocator, st: *State, app: []const u8) ![]Value {
    const out = try a.alloc(Value, st.linked.items.len);
    for (st.linked.items, out) |l, *v| v.* = .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "event", .value = .{ .text = try proofName(a, app, l.txid) } },
        .{ .key = "block", .value = try txidText(a, l.block) },
        .{ .key = "height", .value = .{ .uint = l.height } },
        .{ .key = "position", .value = .{ .uint = l.position } },
    }) };
    return out;
}

/// A held transaction's `<app>/proof/<t>` subscription step (0.11.0): what its linkage settles in
/// the state (skein-sdk `settleProven`: double spends, its inputs' spent, its broadcast record), as
/// facts — every other transaction's status the settling changed, and `t`'s own `mined` with its
/// height when the state says it is proven and the latest `<app>/tx/<t>` fact is not already that.
pub fn provenFacts(a: Allocator, st: *State, app: []const u8, t: [32]u8, latest: Latest) ![]Value {
    try st.settleProven(t);
    var out: std.ArrayList(Value) = .empty;
    for (try statusEvents(a, st, app, null)) |e| {
        if (eql(u8, e.getText("event").?, try txName(a, app, t))) continue;
        try out.append(a, e);
    }
    if ((try st.holds(t)) and (try st.status(t)) == .proven) {
        const now = try statusNow(a, st, app, t);
        const last = try latest.of(a, try txName(a, app, t));
        const same = if (last) |l| eql(u8, l.getText("status") orelse "", "mined") and l.getUint("height") == now.getUint("height") else false;
        if (!same) try out.append(a, now);
    }
    return out.items;
}

/// The fact name of a block's place on our best chain (0.11.0): `<app>/block/<block hash hex>`.
pub fn blockName(a: Allocator, app: []const u8, hash: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/block/{s}", .{ app, &c.header.toHex(hash) });
}

/// The blocks this step found moved (0.11.0, skein-sdk `State.blocks`: a block a linkage names that
/// left our best chain or came back), as facts: `{event: "<app>/block/<hash>", height, active}`.
pub fn blockEvents(a: Allocator, st: *State, app: []const u8) ![]Value {
    const out = try a.alloc(Value, st.blocks.items.len);
    for (st.blocks.items, out) |b, *v| v.* = .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "event", .value = .{ .text = try blockName(a, app, b.hash) } },
        .{ .key = "height", .value = .{ .uint = b.height } },
        .{ .key = "active", .value = .{ .boolean = b.active } },
    }) };
    return out;
}

/// Whether the latest fact under `<app>/tx/<t>` is `mined` at `height` (null: any height).
fn latestIsMined(a: Allocator, app: []const u8, t: [32]u8, latest: Latest, height: ?u64) !bool {
    const last = (try latest.of(a, try txName(a, app, t))) orelse return false;
    if (!eql(u8, last.getText("status") orelse "", "mined")) return false;
    return if (height) |h| last.getUint("height") == h else true;
}

/// A block's `<app>/block/<hash>` subscription step (0.11.0): every held transaction linked to it,
/// re-read from the state (skein-sdk `blockChanged`) — proven (it came back): `mined` at its height
/// unless the latest fact is that already; unproven (it left): `seen`, reason `reorged`, when the
/// latest fact was `mined`. Plus every other status the step's settling changed.
pub fn blockFacts(a: Allocator, st: *State, app: []const u8, hash: [32]u8, height: u32, latest: Latest) ![]Value {
    const moved = try st.blockChanged(hash, height);
    var out: std.ArrayList(Value) = .empty;
    // The moved transactions' own facts are raised below: their names, once each (linear).
    var own = std.StringHashMap(void).init(a);
    for (moved) |m| try own.put(try txName(a, app, m.txid), {});
    for (try statusEvents(a, st, app, null)) |e| {
        if (!own.contains(e.getText("event").?)) try out.append(a, e);
    }
    for (moved) |m| {
        if (m.proven) {
            const now = try statusNow(a, st, app, m.txid);
            if (!(try latestIsMined(a, app, m.txid, latest, now.getUint("height")))) try out.append(a, now);
        } else if (try latestIsMined(a, app, m.txid, latest, null)) {
            try out.append(a, try statusEvent(a, app, m.txid, "seen", null, "reorged", null));
        }
    }
    return out.items;
}

/// A parent's `<app>/tx/<parent>` subscription step (0.11.0): every held transaction spending one of
/// its outputs, re-derived from the state (skein-sdk `reexamine`: `input-rejected` by the root, or
/// no longer — `revived`), as facts.
pub fn parentFacts(a: Allocator, st: *State, app: []const u8, parent: [32]u8) ![]Value {
    for (try st.spendersOfTx(parent)) |child| _ = try st.reexamine(child);
    return statusEvents(a, st, app, null);
}

/// A child's `<app>/tx/<child>` subscription step on behalf of its parents (0.11.0, fn `children`):
/// each held parent re-derived from the state (skein-sdk `reexamine`: a proven descendant lifts any
/// rejection of it — it is mined in fact, but no path is held for it, so unproven, broadcast again).
pub fn childFacts(a: Allocator, st: *State, app: []const u8, child: [32]u8) ![]Value {
    const raw = (try st.txRaw(child)) orelse return &.{};
    const tx = try c.bsvz.transaction.Transaction.parse(a, raw);
    for (tx.inputs) |in| {
        const prev = in.previous_outpoint;
        if (prev.index == 0xffffffff and std.mem.allEqual(u8, &prev.txid.bytes, 0)) continue;
        _ = try st.reexamine(prev.txid.bytes);
    }
    return statusEvents(a, st, app, null);
}

/// What a transaction's answer to an in-VM `ingest` call is (0.10.0): its status as the fact says it — `{txid, status, height?, reason?, by?}`.
pub fn ingestAnswer(a: Allocator, st: *State, app: []const u8, txid: [32]u8) !Value {
    const ev = try statusNow(a, st, app, txid);
    var es: std.ArrayList(cbor.Entry) = .empty;
    try es.append(a, .{ .key = "txid", .value = try txidText(a, txid) });
    for (ev.map) |e| if (!eql(u8, e.key, "event")) try es.append(a, e);
    return .{ .map = es.items };
}

/// The record step's facts (the chain stage, main.zig `onRecord`). `raised`: every status this step came
/// to (`statusEvents`), then each recorded subject's status as it stands, also when it was held before
/// (as `ingest` answers it), once — what the step emits as facts, unchanged since 2026-11-30. `told`
/// (step 1, the node): what its watchers hear — the same, less a subject's restatement that changes
/// nothing (its status, height, reason and cause those of the latest `<app>/tx/<txid>` fact): an
/// instance hears only when something it watches changed.
pub const RecordFacts = struct { raised: []const Value, told: []const Value };

pub fn recordFacts(a: Allocator, st: *State, app: []const u8, subjects: []const [32]u8, latest: Latest) !RecordFacts {
    var raised: std.ArrayList(Value) = .empty;
    try raised.appendSlice(a, try statusEvents(a, st, app, null));
    var told: std.ArrayList(Value) = .empty;
    try told.appendSlice(a, raised.items);
    for (subjects) |t| if (try st.holds(t)) {
        const now = try statusNow(a, st, app, t);
        var said = false;
        for (raised.items) |f| {
            if (eql(u8, f.getText("event").?, now.getText("event").?) and eql(u8, f.getText("status").?, now.getText("status").?)) said = true;
        }
        if (said) continue;
        try raised.append(a, now);
        // No watcher, nobody to tell: the index is not read (a chain app that never watches reads
        // exactly what it read before).
        if ((try st.watchersOf(t)).len == 0) continue;
        if (!(try sameAsLatest(a, now, latest))) try told.append(a, now);
    };
    return .{ .raised = raised.items, .told = told.items };
}

/// Whether the latest fact under `fact`'s name says what it says (status, height, reason, cause).
fn sameAsLatest(a: Allocator, fact: Value, latest: Latest) !bool {
    const last = (try latest.of(a, fact.getText("event").?)) orelse return false;
    for ([_][]const u8{ "status", "reason", "by" }) |k| {
        const x = fact.getText(k);
        const y = last.getText(k);
        if ((x == null) != (y == null)) return false;
        if (x != null and !eql(u8, x.?, y.?)) return false;
    }
    return fact.getUint("height") == last.getUint("height");
}

// ------------------------------------------------------------ the node's watchers (step 1)

/// The event a watcher is told by (step 1, the node): `<app>/watch/<handle>/<callback>`, the watcher
/// id (`<handle>/<callback>`) under the app's name.
pub fn watchName(a: Allocator, app: []const u8, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/watch/{s}", .{ app, id });
}

/// The txid a status fact names (`<app>/tx/<txid hex>`), or null for any other fact.
fn factTxid(app: []const u8, fact: Value) ?[32]u8 {
    const name = fact.getText("event") orelse return null;
    if (name.len != app.len + 4 + 64 or !std.mem.startsWith(u8, name, app) or !eql(u8, name[app.len .. app.len + 4], "/tx/")) return null;
    return c.header.fromHex(name[app.len + 4 ..]) catch null;
}

/// One entry of a watch event's `changes`, from a status fact: {txid (hex), tx: <its bitcoin-tx CID>,
/// status, height?, block? (hex), offset?, reason?, by?} — `block` and `offset` (its leaf's) for `mined`.
pub fn changeOf(a: Allocator, st: *State, txid: [32]u8, fact: Value) !Value {
    var es: std.ArrayList(cbor.Entry) = .empty;
    try es.appendSlice(a, &.{
        .{ .key = "txid", .value = try txidText(a, txid) },
        .{ .key = "tx", .value = .{ .cid = try a.dupe(u8, &c.store.hashCid(.tx, txid)) } },
        .{ .key = "status", .value = fact.get("status").? },
    });
    if (fact.get("height")) |h| try es.append(a, .{ .key = "height", .value = h });
    if (eql(u8, fact.getText("status").?, "mined")) if (try st.proofRecord(txid)) |r| {
        try es.append(a, .{ .key = "block", .value = try txidText(a, c.store.bitcoinHash(r.block) orelse return error.BadIndex) });
        try es.append(a, .{ .key = "offset", .value = .{ .uint = r.pos.offset } });
    };
    if (fact.get("reason")) |r| try es.append(a, .{ .key = "reason", .value = r });
    if (fact.get("by")) |b| try es.append(a, .{ .key = "by", .value = b });
    return .{ .map = es.items };
}

/// A watch event (emitted as a fact: the kernel adds `kind: "event"` and `app`): {event:
/// "<app>/watch/<handle>/<callback>", watcher: <handle>, callback, node: <the chain state record the step
/// saved>, headers: <the root of that state's height → header map> | null, changes, blocks: <every
/// change's tx, once>}.
fn watchEventOf(a: Allocator, app: []const u8, id: []const u8, node: []const u8, headers: ?[]const u8, changes: []const Value) !Value {
    const slash = std.mem.indexOfScalar(u8, id, '/') orelse return error.BadWatcher;
    var blocks: std.ArrayList(Value) = .empty;
    each: for (changes) |ch| {
        const t = ch.get("tx").?.cid;
        for (blocks.items) |b| if (eql(u8, b.cid, t)) continue :each;
        try blocks.append(a, .{ .cid = t });
    }
    return .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "event", .value = .{ .text = try watchName(a, app, id) } },
        .{ .key = "watcher", .value = .{ .text = id[0..slash] } },
        .{ .key = "callback", .value = .{ .text = id[slash + 1 ..] } },
        .{ .key = "node", .value = .{ .cid = node } },
        .{ .key = "headers", .value = if (headers) |h| .{ .cid = h } else .null },
        .{ .key = "changes", .value = .{ .array = try a.dupe(Value, changes) } },
        .{ .key = "blocks", .value = .{ .array = blocks.items } },
    }) };
}

/// A step's fan-out (step 1, the node; after its state is saved as `node`): its status facts, in the
/// order raised, grouped by the watchers of each fact's transaction (`watchTx`) — ONE event per
/// watcher, its changes in raise order; watchers in the order they first appear (ties: key order).
pub fn watchEvents(a: Allocator, st: *State, app: []const u8, node: []const u8, headers: ?[]const u8, facts: []const Value) ![]Value {
    const Group = struct { id: []const u8, changes: std.ArrayList(Value) = .empty };
    var groups: std.ArrayList(Group) = .empty;
    for (facts) |f| {
        const t = factTxid(app, f) orelse continue;
        const ws = try st.watchersOf(t);
        if (ws.len == 0) continue;
        const ch = try changeOf(a, st, t, f);
        for (ws) |w| {
            const g = for (groups.items) |*g| {
                if (eql(u8, g.id, w)) break g;
            } else blk: {
                try groups.append(a, .{ .id = w });
                break :blk &groups.items[groups.items.len - 1];
            };
            try g.changes.append(a, ch);
        }
    }
    const out = try a.alloc(Value, groups.items.len);
    for (groups.items, out) |g, *o| o.* = try watchEventOf(a, app, g.id, node, headers, g.changes.items);
    return out;
}

/// The register handler's one event (step 1, the node): each transaction `id` newly watches, in the
/// order given (parents first), with its status as it stands; null when there is none.
pub fn watchEvent(a: Allocator, st: *State, app: []const u8, id: []const u8, node: []const u8, headers: ?[]const u8, txids: []const [32]u8) !?Value {
    if (txids.len == 0) return null;
    const changes = try a.alloc(Value, txids.len);
    for (txids, changes) |t, *ch| ch.* = try changeOf(a, st, t, try statusNow(a, st, app, t));
    return try watchEventOf(a, app, id, node, headers, changes);
}

/// The latest record under a fact's name (the event index's `latest`), or null: in the VM the
/// `events` import; in tests a stand-in.
pub const Latest = struct {
    ptr: *anyopaque,
    f: *const fn (ptr: *anyopaque, a: Allocator, name: []const u8) anyerror!?Value,
    pub fn of(self: Latest, a: Allocator, name: []const u8) !?Value {
        return self.f(self.ptr, a, name);
    }
};

/// The spender an output's state names now, from the chain state (0.10.0): of the held
/// transactions spending it that are not rejected, the mined one, else the first (lowest txid);
/// null when none.
pub fn liveSpender(st: *State, txid: [32]u8, vout: u32) !?[32]u8 {
    var first: ?[32]u8 = null;
    for (try st.spendersOf(c.store.outpointKey(txid, vout))) |sp| switch (try st.status(sp)) {
        .rejected => {},
        .proven => return sp,
        .unproven => if (first == null) {
            first = sp;
        },
    };
    return first;
}

/// The output-state facts a status change of `t` calls for (0.10.0, David 2026-11-09): each output
/// `t` spends (coinbase inputs skipped) walked from the chain state — "spent" by its live spender
/// (`liveSpender`), else "rolledBack" (`spentBy` the spender the latest message named) — posted
/// only when it differs from the latest message under `<app>/output/<txid>.<vout>`; an output with
/// no message yet and no live spender gets none. `{event, state, spentBy}`.
pub fn outputEvents(a: Allocator, st: *State, app: []const u8, t: [32]u8, latest: Latest) ![]Value {
    var out: std.ArrayList(Value) = .empty;
    const raw = (try st.txRaw(t)) orelse return out.items;
    const tx = try c.bsvz.transaction.Transaction.parse(a, raw);
    var names: std.ArrayList([]const u8) = .empty;
    each: for (tx.inputs) |in| {
        const prev = in.previous_outpoint;
        if (prev.index == 0xffffffff and std.mem.allEqual(u8, &prev.txid.bytes, 0)) continue;
        const name = try outputName(a, app, prev.txid.bytes, prev.index);
        for (names.items) |n| if (eql(u8, n, name)) continue :each;
        try names.append(a, name);
        const last = try latest.of(a, name);
        const last_state = if (last) |l| l.getText("state") else null;
        const last_by = if (last) |l| l.getText("spentBy") else null;
        var state: []const u8 = undefined;
        var by: [32]u8 = undefined;
        if (try liveSpender(st, prev.txid.bytes, prev.index)) |s| {
            state = "spent";
            by = s;
            if (last_state != null and eql(u8, last_state.?, "spent") and last_by != null and eql(u8, last_by.?, &c.header.toHex(s))) continue;
        } else {
            const lb = last_by orelse continue;
            if (last_state != null and eql(u8, last_state.?, "rolledBack")) continue;
            state = "rolledBack";
            by = c.header.fromHex(lb) catch continue;
        }
        try out.append(a, .{ .map = try a.dupe(cbor.Entry, &.{
            .{ .key = "event", .value = .{ .text = name } },
            .{ .key = "state", .value = .{ .text = state } },
            .{ .key = "spentBy", .value = try txidText(a, by) },
        }) });
    }
    return out.items;
}
