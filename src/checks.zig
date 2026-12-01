//! The chain app's checks and its recording decision (skein next, SPEC.md section 6), pure:
//! tested natively (test.zig); main.zig is their glue to the VM.
//!
//!   chain.beef     a row's check, before the entry: every BEEF the package carries proven
//!                  (skein-sdk chaindoor `check`, over the chain state as committed); passed with
//!                  the blocks to store and the package rewritten (each BEEF's bytes → its envelope)
//!   validate       called by another app's check with dag-cbor {beef: bytes} (a BEEF it took from
//!                  a field only it knows): the same proof (skein-sdk chaindoor `pointerOf`);
//!                  passed with the envelope and the blocks to store
//!   chain.proof    an event row's check, before the entry: a merkle proof's root matches a header
//!                  we hold (`State.checkProof`); an early proof (no header there yet) is refused —
//!                  the host offers it again after the header arrives
//!   chain.unspent  a row's recheck, at COMMIT, at the tip: no transaction the package's BEEFs bring
//!                  in spends an output a held, non-rejected other one already spends; every header
//!                  a BUMP was checked against is still on our chain at its height
//!   ingest         the in-VM call (`record` here): a BEEF envelope over a pointer record the driving
//!                  entry's kernel-written `door.blocks` lists is recorded without proving again
//!                  (`State.ingestChecked`); any other BEEF — bytes, or an envelope over a record
//!                  the entry does not list — is verified in full (`State.ingest`)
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

/// What `chain.beef` came to: the answer's bytes, and the blocks it names (each to be put by the
/// caller before it answers: the kernel keeps what the call put, with its bytes, in READY).
pub const Beef = struct { answer: []const u8, blocks: []const chaindoor.check.Block };

/// `chain.beef` over the check's arg (dag-cbor: {request: <package>, row, …} or {event: <record>,
/// row}): chaindoor's check against the chain state record `state` (null: none yet — refused).
pub fn beef(a: Allocator, r: chaindoor.check.Reader, state: ?[]const u8, arg_bytes: []const u8) !Beef {
    const arg = sdkcbor.decode(a, arg_bytes) catch return .{ .answer = try rejectBytes(a, .{ .status = 400, .code = "ERR_BEEF", .reason = "the check's arg is not dag-cbor" }), .blocks = &.{} };
    const pkg = arg.get("request") orelse arg.get("event") orelse return .{ .answer = try rejectBytes(a, .{ .status = 400, .code = "ERR_BEEF", .reason = "the check's arg names no request or event" }), .blocks = &.{} };
    const out = try chaindoor.check.check(a, r, state, pkg);
    if (out.refused) |why| return .{ .answer = try rejectBytes(a, .{ .status = 400, .code = "ERR_BEEF", .reason = why }), .blocks = &.{} };
    const cids = try a.alloc(sdkcbor.Value, out.blocks.len);
    for (out.blocks, cids) |b, *x| x.* = sdkcbor.cidv(b.cid);
    var pass = sdkcbor.MapBuilder.init(a);
    try pass.put("request", out.package);
    try pass.put("blocks", .{ .array = cids });
    var m = sdkcbor.MapBuilder.init(a);
    try m.put("pass", pass.value());
    return .{ .answer = try sdkcbor.encode(a, m.value()), .blocks = out.blocks };
}

// ------------------------------------------------------------ validate

/// `validate`, called by another app's check with dag-cbor {beef: bytes} (the BEEF it took from a
/// field only it knows): chaindoor's `pointerOf` against the chain state record `state`. Passed:
/// {pass: {envelope, blocks}}; else {reject: {status: 400, code: "ERR_BEEF", reason}}.
pub fn validate(a: Allocator, r: chaindoor.check.Reader, state: ?[]const u8, arg_bytes: []const u8) !Beef {
    const arg = sdkcbor.decode(a, arg_bytes) catch return beefRefused(a, "validate takes dag-cbor {beef: bytes}");
    const b = sdkcbor.Value.bytesOf(arg.get("beef") orelse .null) orelse return beefRefused(a, "validate takes dag-cbor {beef: bytes}");
    const got = switch (try chaindoor.check.pointerOf(a, r, state, b)) {
        .refused => |why| return beefRefused(a, why),
        .pass => |x| x,
    };
    const cids = try a.alloc(sdkcbor.Value, got.blocks.len);
    for (got.blocks, cids) |x, *y| y.* = sdkcbor.cidv(x.cid);
    var pass = sdkcbor.MapBuilder.init(a);
    try pass.put("envelope", got.envelope);
    try pass.put("blocks", .{ .array = cids });
    var m = sdkcbor.MapBuilder.init(a);
    try m.put("pass", pass.value());
    return .{ .answer = try sdkcbor.encode(a, m.value()), .blocks = got.blocks };
}

fn beefRefused(a: Allocator, why: []const u8) !Beef {
    return .{ .answer = try rejectBytes(a, .{ .status = 400, .code = "ERR_BEEF", .reason = why }), .blocks = &.{} };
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

// ------------------------------------------------------------ chain.unspent

/// The envelopes a package carries where `chain.beef` wrote them: a request's body (the envelope
/// itself, or the top-level fields of a dag-cbor body handed back decoded); an event record's own
/// top-level fields.
pub fn envelopes(a: Allocator, pkg: Value) ![]const Value {
    var out: std.ArrayList(Value) = .empty;
    var where = pkg;
    if (eql(u8, pkg.getText("kind") orelse "", "request")) {
        where = (pkg.get("payload") orelse return out.items).get("body") orelse return out.items;
        if (c.record.envelopeOf(where) != null) {
            try out.append(a, where);
            return out.items;
        }
    }
    if (where != .map) return out.items;
    for (where.map) |e| if (c.record.envelopeOf(e.value) != null) try out.append(a, e.value);
    return out.items;
}

/// `chain.unspent` at the tip (the chain state as it stands at COMMIT), over the package as the
/// checks handed it back: null (passes), or the refusal. Per pointer record: each transaction it
/// brings in — not named by txid alone, not proven by its BEEF, not held already — must spend no
/// output a held, non-rejected other one spends (`State.spentInput`); each BUMP's header (the one
/// the check found, `block`) must still be ours at its height. A transaction its BEEF proves (mined)
/// is never refused: the chain state rejects what it double-spends.
pub fn unspent(a: Allocator, st: *State, s: Store, pkg: Value) !?Refusal {
    for (try envelopes(a, pkg)) |env| {
        const e = c.record.envelopeOf(env).?;
        const rec = s.getValue(a, e.beef) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "the pointer record the check named is not readable" };
        const txs = rec.getArray("txs") orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
        const marks = rec.getArray("marks") orelse return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
        const by = c.record.provenBy(a, rec) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "not a pointer record" };
        for (rec.getArray("bumps") orelse &.{}) |b| {
            const block = b.getCid("block") orelse continue;
            const height: u32 = std.math.cast(u32, b.getUint("height") orelse continue) orelse continue;
            const want = c.store.bitcoinHash(block) orelse continue;
            const at = try st.chain().at(height);
            if (at == null or !eql(u8, &at.?.hash, &want))
                return .{ .status = 409, .code = "ERR_REORGED", .reason = try std.fmt.allocPrint(a, "HeaderMoved: the header at height {d} a BUMP was checked against is no longer on our chain", .{height}) };
        }
        for (txs, marks, by) |t, m, proven| {
            if (m == .text) continue; // named by txid alone: held already
            if (proven != null) continue;
            if (t != .cid) continue;
            const txid = c.store.bitcoinHash(t.cid) orelse continue;
            if (try st.holds(txid)) continue;
            const raw = s.get(a, t.cid) catch return .{ .status = 500, .code = "ERR_UNSPENT", .reason = "a transaction the check named is not readable" };
            const tx = c.bsvz.transaction.Transaction.parse(a, raw) catch continue;
            if (try st.spentInput(txid, tx)) |sp| {
                const o = try c.store.outpointOf(&sp.op);
                return .{ .status = 409, .code = "ERR_SPENT", .reason = try std.fmt.allocPrint(a, "InputSpent: input {s}.{d} is already spent by {s}", .{ &c.header.toHex(o.txid), o.vout, &c.header.toHex(sp.by) }) };
            }
        }
    }
    return null;
}

// ------------------------------------------------------------ ingest

/// Whether the entry's kernel-written `door.blocks` lists the pointer record `cid`: then the chain
/// app's own check wrote it for this entry, before it was logged.
pub fn attested(entry: ?Value, cid: []const u8) bool {
    const e = entry orelse return false;
    const door = e.get("door") orelse return false;
    for (door.getArray("blocks") orelse &.{}) |b| if (b == .cid and eql(u8, b.cid, cid)) return true;
    return false;
}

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

pub const Recorded = struct { got: c.state.Ingested, checked: bool };

/// `ingest {beef}`'s recording (SPEC 6): an envelope over a pointer record `entry`'s `door.blocks`
/// lists → `ingestChecked` (no second proof); any other envelope → its bytes, verified in full; bytes
/// or hex → verified in full. error.BadArgs: no BEEF.
pub fn record(a: Allocator, st: *State, s: Store, arg: Value, entry: ?Value) !Recorded {
    const v = arg.get("beef") orelse return error.BadArgs;
    if (v == .map) {
        const e = c.record.envelopeOf(v) orelse return error.BadArgs;
        if (attested(entry, e.beef)) return .{ .got = try st.ingestChecked(v), .checked = true };
        const bytes = c.record.wireOf(a, s, v) catch return error.BadEnvelope;
        return .{ .got = try st.ingest(bytes), .checked = false };
    }
    const bytes = (try beefBytes(a, v)) orelse return error.BadArgs;
    return .{ .got = try st.ingest(bytes), .checked = false };
}
