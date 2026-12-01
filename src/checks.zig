//! The chain app's side of the chain stage and its checks (skein next, SPEC.md section 6; the chain
//! stage, 2026-11-30, plan-chain-stage.md section I), pure: tested natively (test.zig); main.zig is
//! their glue to the VM.
//!
//!   chain.beef     a row's check, before the entry (door 1): a request whose whole body is a BEEF,
//!                  proven (skein-sdk chaindoor `check`, over the chain state as committed); passed
//!                  with the blocks to store, the package with the body replaced by the envelope,
//!                  and the envelope (the kernel keeps it for the chain stage); anything else refused
//!   validate       called by another app's check (door 2) with dag-cbor {beef: bytes}: the same
//!                  proof (chaindoor `pointerOf`); passed with the envelope and the blocks
//!   recheck        the chain stage at COMMIT, at the tip, over the arrival's envelopes: no
//!                  transaction they bring in spends an output a held, non-rejected other one
//!                  already spends (a BEEF-proven one never refused); every header a BUMP was checked
//!                  against still ours; every txid-only entry still held and not rejected; every
//!                  source of a transaction brought in proven by the BEEF, brought in by it, or held
//!                  and not rejected; no two envelopes spending one output
//!   registered     the node's register row's recheck (step 1): the watcher well formed (400
//!                  ERR_WATCHER); a registration that changes nothing refused (409 ERR_KNOWN)
//!   register       the node's register handler's state part (step 1): a watch row per transaction
//!   record         the chain stage's step when the entry is processed (main.zig `onRecord`): each
//!                  envelope the entry carries in `door.chain` recorded without proving again
//!                  (`State.ingestChecked`, `recordStage` here)
//!   chain.proof    an event row's check, before the entry: a merkle proof's root matches a header
//!                  we hold (`State.checkProof`); an early proof (no header there yet) is refused —
//!                  the host offers it again after the header arrives
//!   ingest         the in-VM call (`record` here), for a transaction made inside a handler: always
//!                  verified in full (`State.ingest`) — bytes, hex, or an envelope's bytes
const std = @import("std");
const c = @import("chain");
const sdkcbor = @import("cbor");
const chaindoor = @import("chaindoor");

const cbor = c.cbor;
const Value = cbor.Value;
const State = c.state.State;
const Store = c.store.Store;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

/// A check's refusal: {reject: {status, code, reason}}.
pub const Refusal = struct { status: u16, code: []const u8, reason: []const u8 };

/// A check's answer, as dag-cbor: {reject: {status, code, reason}} or {pass: {request?, blocks?}}.
pub fn rejectBytes(a: Allocator, r: Refusal) ![]u8 {
    return cbor.encode(a, .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "reject", .value = .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "status", .value = .{ .uint = r.status } },
        .{ .key = "code", .value = .{ .text = r.code } },
        .{ .key = "reason", .value = .{ .text = r.reason } },
    }) } }}) });
}

pub fn passBytes(a: Allocator) ![]u8 {
    return cbor.encode(a, .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "pass", .value = .{ .map = &.{} } }}) });
}

// ------------------------------------------------------------ chain.beef

/// What `chain.beef` / `validate` came to: the answer's bytes, and the blocks it names (each to be
/// put by the caller before it answers: the kernel keeps what the call put, with its bytes, in READY).
pub const Beef = struct { answer: []const u8, blocks: []const chaindoor.check.Block };

fn beefRefused(a: Allocator, why: []const u8) !Beef {
    return .{ .answer = try rejectBytes(a, .{ .status = 400, .code = "ERR_BEEF", .reason = why }), .blocks = &.{} };
}

fn cidsOf(a: Allocator, blocks: []const chaindoor.check.Block) ![]sdkcbor.Value {
    const cids = try a.alloc(sdkcbor.Value, blocks.len);
    for (blocks, cids) |b, *x| x.* = sdkcbor.cidv(b.cid);
    return cids;
}

/// `chain.beef` (door 1) over the check's arg (dag-cbor: {request: <package>, row, …}; an event's
/// {event: <record>, row} is refused): chaindoor's check against the chain state record `state`
/// (null: none yet — refused). Passed: {pass: {request: <the package, body = the envelope>, blocks,
/// envelope}}.
pub fn beef(a: Allocator, r: chaindoor.check.Reader, state: ?[]const u8, arg_bytes: []const u8) !Beef {
    const arg = sdkcbor.decode(a, arg_bytes) catch return beefRefused(a, "the check's arg is not dag-cbor");
    const pkg = arg.get("request") orelse arg.get("event") orelse return beefRefused(a, "the check's arg names no request or event");
    const out = try chaindoor.check.check(a, r, state, pkg);
    if (out.refused) |why| return beefRefused(a, why);
    var pass = sdkcbor.MapBuilder.init(a);
    try pass.put("request", out.package);
    try pass.put("blocks", .{ .array = try cidsOf(a, out.blocks) });
    try pass.put("envelope", out.package.get("payload").?.get("body").?);
    var m = sdkcbor.MapBuilder.init(a);
    try m.put("pass", pass.value());
    return .{ .answer = try sdkcbor.encode(a, m.value()), .blocks = out.blocks };
}

// ------------------------------------------------------------ validate

/// `validate` (door 2), called by another app's check with dag-cbor {beef: bytes} (the BEEF it took
/// from a field only it knows): chaindoor's `pointerOf` against the chain state record `state`.
/// Passed: {pass: {envelope, blocks}}; else {reject: {status: 400, code: "ERR_BEEF", reason}}.
pub fn validate(a: Allocator, r: chaindoor.check.Reader, state: ?[]const u8, arg_bytes: []const u8) !Beef {
    const arg = sdkcbor.decode(a, arg_bytes) catch return beefRefused(a, "validate takes dag-cbor {beef: bytes}");
    const b = sdkcbor.Value.bytesOf(arg.get("beef") orelse .null) orelse return beefRefused(a, "validate takes dag-cbor {beef: bytes}");
    const got = switch (try chaindoor.check.pointerOf(a, r, state, b)) {
        .refused => |why| return beefRefused(a, why),
        .pass => |x| x,
    };
    var pass = sdkcbor.MapBuilder.init(a);
    try pass.put("envelope", got.envelope);
    try pass.put("blocks", .{ .array = try cidsOf(a, got.blocks) });
    var m = sdkcbor.MapBuilder.init(a);
    try m.put("pass", pass.value());
    return .{ .answer = try sdkcbor.encode(a, m.value()), .blocks = got.blocks };
}

// ------------------------------------------------------------ chain.proof

/// The txid a proof event names: `subject` (its bitcoin-tx CID), else `txid` (hex).
pub fn proofTxid(ev: Value) ?[32]u8 {
    if (ev.getCid("subject")) |s| return c.store.bitcoinHash(s);
    return c.header.fromHex(ev.getText("txid") orelse return null) catch null;
}

/// `chain.proof` over an event record {kind: "proof", subject | txid, path}: null (passes) when its
/// root is our header's at its height for a transaction we hold; else the refusal. Nothing is put.
pub fn proof(a: Allocator, st: *State, ev: Value) !?Refusal {
    if (!eql(u8, ev.getText("kind") orelse "", "proof")) return .{ .status = 400, .code = "ERR_PROOF", .reason = "not a proof event ({kind: \"proof\", subject | txid, path})" };
    const txid = proofTxid(ev) orelse return .{ .status = 400, .code = "ERR_PROOF", .reason = "a proof event names its transaction (subject, or txid)" };
    const path = ev.getBytes("path") orelse return .{ .status = 400, .code = "ERR_PROOF", .reason = "a proof event carries its merkle path (path: bytes)" };
    st.checkProof(txid, path) catch |e| return switch (e) {
        error.OutOfMemory => e,
        error.UnknownHeader => .{ .status = 425, .code = "ERR_EARLY_PROOF", .reason = try std.fmt.allocPrint(a, "UnknownHeader: no header at the path's height yet for {s}; offer it again after the header", .{&c.header.toHex(txid)}) },
        error.UnknownTransaction => .{ .status = 404, .code = "ERR_PROOF", .reason = try std.fmt.allocPrint(a, "UnknownTransaction: {s} is not held here", .{&c.header.toHex(txid)}) },
        error.RootMismatch => .{ .status = 422, .code = "ERR_PROOF", .reason = "RootMismatch: the path's root is not our header's at its height" },
        error.BadProof => .{ .status = 422, .code = "ERR_PROOF", .reason = "BadProof: the path is malformed, conflicting, or does not cover the transaction" },
        else => e,
    };
    return null;
}

// ------------------------------------------------------------ recheck

/// `recheck` (the chain stage at COMMIT, at the tip: the chain state as it stands then) over the
/// arrival's envelopes, in the order the kernel captured them: null (passes), or the refusal. Per
/// envelope's pointer record: each BUMP's header (the one the check found, `block`) must still be
/// ours at its height (409 ERR_REORGED); each transaction named by txid alone must still be held and
/// not rejected (409 ERR_HELD); each transaction it brings in — not named by txid alone, not proven
/// by its BEEF, not held already — must take every input from a transaction its BEEF proves, or one
/// held here and still not rejected (whether the BEEF carries a copy of it or not), or one its BEEF
/// brings in (rechecked as itself) — else 409 ERR_HELD (step 1, the node's claim, ruled 2026-12-01);
/// and it must spend no output a held, non-rejected other one spends
/// (`State.spentInput`, 409 ERR_SPENT), nor one a different transaction of another envelope of this
/// arrival spends (409 ERR_CONFLICT). A transaction its BEEF proves (mined) is never refused: the
/// chain state rejects what it double-spends. A record or transaction not readable: 500 ERR_UNSPENT.
pub fn recheck(a: Allocator, st: *State, s: Store, envs: []const Value) !?Refusal {
    const Spend = struct { by: [32]u8, env: usize };
    var spends: std.AutoHashMapUnmanaged([36]u8, Spend) = .empty;
    for (envs, 0..) |env, ei| {
        const e = c.record.envelopeOf(env) orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "an envelope the chain stage carries is not an envelope" };
        const rec = s.getValue(a, e.beef) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "the pointer record the check named is not readable" };
        const txs = rec.getArray("txs") orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
        const marks = rec.getArray("marks") orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
        const by = c.record.provenBy(a, rec) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
        // Step 1 (the node's claim, ruled 2026-12-01): which transactions this BEEF carries, and which
        // of them its BUMPs prove — an input's source is judged against them below.
        var in_beef: std.AutoHashMapUnmanaged([32]u8, bool) = .empty;
        for (txs, by) |t, proven| if (t == .cid) if (c.store.bitcoinHash(t.cid)) |h| {
            const g = try in_beef.getOrPut(a, h);
            if (!g.found_existing or proven != null) g.value_ptr.* = proven != null;
        };
        for (rec.getArray("bumps") orelse &.{}) |b| {
            const block = b.getCid("block") orelse continue;
            const height: u32 = std.math.cast(u32, b.getUint("height") orelse continue) orelse continue;
            const want = c.store.bitcoinHash(block) orelse continue;
            const at = try st.chain().at(height);
            if (at == null or !eql(u8, &at.?.hash, &want))
                return .{ .status = 409, .code = "ERR_REORGED", .reason = try std.fmt.allocPrint(a, "HeaderMoved: the header at height {d} a BUMP was checked against is no longer on our chain", .{height}) };
        }
        for (txs, marks, by) |t, m, proven| {
            if (t != .cid) continue;
            const txid = c.store.bitcoinHash(t.cid) orelse continue;
            if (m == .text) {
                // Named by txid alone: held and not rejected when it was checked; still so now.
                if (!(try st.heldLive(txid)))
                    return .{ .status = 409, .code = "ERR_HELD", .reason = try std.fmt.allocPrint(a, "NotHeld: {s}, named by txid alone, is no longer held here or is now rejected", .{&c.header.toHex(txid)}) };
                continue;
            }
            if (proven != null) continue;
            if (try st.holds(txid)) continue;
            const raw = s.get(a, t.cid) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "a transaction the check named is not readable" };
            const tx = c.bsvz.transaction.Transaction.parse(a, raw) catch continue;
            // Every input's source: a transaction this BEEF proves (a proof stands on its own), or one
            // held here — then still held and not rejected, whether the BEEF carries a copy of it or the
            // check read it from held state —, or one this BEEF brings in, rechecked as itself.
            for (tx.inputs) |in| {
                const src = in.previous_outpoint.txid.bytes;
                const carried = in_beef.get(src);
                if (carried != null and carried.?) continue;
                if (try st.holds(src)) {
                    if (try st.heldLive(src)) continue;
                } else if (carried != null) continue;
                return .{ .status = 409, .code = "ERR_HELD", .reason = try std.fmt.allocPrint(a, "NotHeld: {s}, the source of an input of {s}, is not held here or is now rejected", .{ &c.header.toHex(src), &c.header.toHex(txid) }) };
            }
            if (try st.spentInput(txid, tx)) |sp| {
                const o = try c.store.outpointOf(&sp.op);
                return .{ .status = 409, .code = "ERR_SPENT", .reason = try std.fmt.allocPrint(a, "InputSpent: input {s}.{d} is already spent by {s}", .{ &c.header.toHex(o.txid), o.vout, &c.header.toHex(sp.by) }) };
            }
            for (tx.inputs) |in| {
                const op = c.store.outpointKey(in.previous_outpoint.txid.bytes, in.previous_outpoint.index);
                const g = try spends.getOrPut(a, op);
                if (!g.found_existing) {
                    g.value_ptr.* = .{ .by = txid, .env = ei };
                    continue;
                }
                if (g.value_ptr.env == ei or eql(u8, &g.value_ptr.by, &txid)) continue;
                return .{ .status = 409, .code = "ERR_CONFLICT", .reason = try std.fmt.allocPrint(a, "Conflict: input {s}.{d} is spent by {s} and by {s}, in two BEEFs of this arrival", .{ &c.header.toHex(in.previous_outpoint.txid.bytes), in.previous_outpoint.index, &c.header.toHex(g.value_ptr.by), &c.header.toHex(txid) }) };
            }
        }
    }
    return null;
}

// ------------------------------------------------------------ record

/// The chain stage's `record` step (main.zig `onRecord`), its recording: each envelope the entry
/// carries (`door.chain`, handed in as the step's `args.envelopes`), in order, recorded without
/// proving again (`State.ingestChecked`) — the chain app proved each before the entry, and `recheck`
/// rechecked it at COMMIT. Nothing else of the entry is read.
pub fn recordStage(a: Allocator, st: *State, envs: []const Value) ![]const c.state.Ingested {
    const out = try a.alloc(c.state.Ingested, envs.len);
    for (envs, out) |env, *o| o.* = try st.ingestChecked(env);
    return out;
}

// ------------------------------------------------------------ the node: register (step 1)

/// A watcher as the node's register row names it: `?watcher=<handle>&callback=<event name>`. Its id
/// (the `watchTx` key's tail, skein-sdk `State.addWatchTx`) is `<handle>/<callback>`: a handle has no
/// `/`, so the id splits at its first one.
pub const Watcher = struct { handle: []const u8, callback: []const u8, id: []const u8 };

pub const WatcherOf = union(enum) { ok: Watcher, bad: []const u8 };

/// One query parameter, percent-decoded (`+` a space), its first occurrence; null when absent.
fn queryParam(a: Allocator, query: []const u8, name: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, query, "?")) query[1..] else query, '&');
    while (it.next()) |kv| {
        const i = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (!eql(u8, kv[0..i], name)) continue;
        const v = try a.dupe(u8, kv[i + 1 ..]);
        for (v) |*ch| if (ch.* == '+') {
            ch.* = ' ';
        };
        return std.Uri.percentDecodeInPlace(v);
    }
    return null;
}

fn hasSpaceOrNul(s: []const u8) bool {
    for (s) |ch| if (ch == ' ' or ch == 0) return true;
    return false;
}

/// An event name as the kernel takes one: `/`-separated segments, none empty, no space or NUL.
fn isEventName(s: []const u8) bool {
    if (s.len == 0 or hasSpaceOrNul(s)) return false;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| if (seg.len == 0) return false;
    return true;
}

/// The watcher a register request's query names, or why it names none.
pub fn watcherOf(a: Allocator, query: []const u8) !WatcherOf {
    const handle = (try queryParam(a, query, "watcher")) orelse return .{ .bad = "the query names no watcher (?watcher=<handle>&callback=<event name>)" };
    const callback = (try queryParam(a, query, "callback")) orelse return .{ .bad = "the query names no callback (?watcher=<handle>&callback=<event name>)" };
    if (handle.len == 0 or hasSpaceOrNul(handle) or std.mem.indexOfScalar(u8, handle, '/') != null)
        return .{ .bad = "watcher: a handle is not empty and has no '/', space or NUL" };
    if (!isEventName(callback)) return .{ .bad = "callback: an event name ('/'-separated segments, none empty, no space or NUL)" };
    return .{ .ok = .{ .handle = handle, .callback = callback, .id = try std.mem.concat(a, u8, &.{ handle, "/", callback }) } };
}

/// `registered`, the register row's recheck (at COMMIT, at the tip, after `recheck`), over the arg a
/// row's recheck gets ({request, row, method, path, query, headers, body: <the envelope chain.beef put
/// there>}): null (passes), or the refusal. 400 ERR_WATCHER: the query names no well-formed watcher.
/// 409 ERR_KNOWN: every transaction of the BEEF is held, the watcher watches every one, and the BEEF
/// proves none the node holds unproven or rejected — the registration would change nothing. 500
/// ERR_UNSPENT: the envelope or its pointer record unreadable.
pub fn registered(a: Allocator, st: *State, s: Store, arg: Value) !?Refusal {
    const w = switch (try watcherOf(a, arg.getText("query") orelse "")) {
        .bad => |why| return .{ .status = 400, .code = "ERR_WATCHER", .reason = why },
        .ok => |x| x,
    };
    const e = c.record.envelopeOf(arg.get("body") orelse .null) orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "the register request's body is not the envelope chain.beef put there" };
    const rec = s.getValue(a, e.beef) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "the pointer record the check named is not readable" };
    const txs = rec.getArray("txs") orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
    const by = c.record.provenBy(a, rec) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
    for (txs, by) |t, proven| {
        if (t != .cid) continue;
        const txid = c.store.bitcoinHash(t.cid) orelse continue;
        if (!(try st.holds(txid))) return null;
        if (!(try st.watches(txid, w.id))) return null;
        if (proven != null and (try st.status(txid)) != .proven) return null;
    }
    return .{ .status = 409, .code = "ERR_KNOWN", .reason = try std.fmt.allocPrint(a, "Known: every transaction of this BEEF is held and watched by {s}, and it proves nothing new", .{w.id}) };
}

/// What `register` came to: every transaction of the BEEF, parents first, and those whose watch row
/// it added (the same order).
pub const Registered = struct { txids: []const [32]u8, new: []const [32]u8 };

/// The register handler's state part, after the record step: `id` watches every transaction of the
/// BEEF `envelope` stands for (txid-only ones too), parents first — the order the record step recorded
/// them (`beef.sorted`). error.NotHeld: one is not held (the rechecks and the record step make that
/// impossible).
pub fn register(a: Allocator, st: *State, s: Store, envelope: Value, id: []const u8) !Registered {
    const bytes = c.record.wireOf(a, s, envelope) catch return error.BadEnvelope;
    const parsed = c.beef.parse(a, bytes) catch return error.BadEnvelope;
    const b = c.beef.sorted(a, parsed) catch return error.BadEnvelope;
    const txids = try a.alloc([32]u8, b.entries.len);
    var new: std.ArrayList([32]u8) = .empty;
    for (b.entries, txids) |e, *t| {
        t.* = e.txid;
        if (!(try st.holds(e.txid))) return error.NotHeld;
        if (try st.addWatchTx(e.txid, id)) try new.append(a, e.txid);
    }
    return .{ .txids = txids, .new = new.items };
}

// ------------------------------------------------------------ ingest

/// A BEEF argument: bytes, or hex text.
pub fn beefBytes(a: Allocator, v: Value) !?[]const u8 {
    return switch (v) {
        .bytes => |b| b,
        .text => |t| blk: {
            if (t.len % 2 != 0) break :blk null;
            const out = try a.alloc(u8, t.len / 2);
            _ = std.fmt.hexToBytes(out, t) catch break :blk null;
            break :blk out;
        },
        else => null,
    };
}

/// `ingest {beef}`'s recording (SPEC 6; the chain stage, 2026-11-30): always verified in full — an
/// envelope → its bytes (read from the store); bytes or hex as they are. error.BadArgs: no BEEF;
/// error.BadEnvelope: an envelope over no pointer record held here.
pub fn record(a: Allocator, st: *State, s: Store, arg: Value) !c.state.Ingested {
    const v = arg.get("beef") orelse return error.BadArgs;
    if (v == .map) {
        if (c.record.envelopeOf(v) == null) return error.BadArgs;
        const bytes = c.record.wireOf(a, s, v) catch return error.BadEnvelope;
        return st.ingest(bytes);
    }
    const bytes = (try beefBytes(a, v)) orelse return error.BadArgs;
    return st.ingest(bytes);
}
