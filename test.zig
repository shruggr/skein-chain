//! The chain app's pure parts (src/shape.zig, src/checks.zig), natively: its configuration, the
//! facts it raises over a chain state in memory (0.8.0: every status a fact `chain/tx/<txid>`, a
//! reorg's too), and (skein next, SPEC 6; the chain stage, 2026-11-30) chain.beef, validate,
//! recheck, the record step's recording, chain.proof, and `ingest` (always in full). The flow through a kernel is skein's kernel-zig/equiv/chain.ts
//! (waiting on the host build).
const std = @import("std");
const c = @import("chain");
const shape = @import("src/shape.zig");

const cbor = c.cbor;
const Value = cbor.Value;

fn map(a: std.mem.Allocator, es: []const cbor.Entry) !Value {
    return .{ .map = try a.dupe(cbor.Entry, es) };
}

test "configuration: the app record's config.chain, else the genesis defaults, else mainnet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var conf = try shape.configOf(null, null, null);
    try std.testing.expectEqualStrings("chain", conf.app);
    try std.testing.expectEqual(c.chain.Network.main, conf.network);
    try std.testing.expectEqualStrings("chain/state", try conf.stateHead(a));
    const defaults = try map(a, &.{.{ .key = "walletNetwork", .value = .{ .text = "regtest" } }});
    conf = try shape.configOf("chain", null, defaults);
    try std.testing.expectEqual(c.chain.Network.regtest, conf.network);
    const record = try map(a, &.{.{ .key = "config", .value = try map(a, &.{.{ .key = "chain", .value = try map(a, &.{.{ .key = "network", .value = .{ .text = "test" } }}) }}) }});
    conf = try shape.configOf("mychain", record, defaults);
    try std.testing.expectEqual(c.chain.Network.@"test", conf.network);
    try std.testing.expectEqualStrings("mychain/state", try conf.stateHead(a));
    const bad = try map(a, &.{.{ .key = "config", .value = try map(a, &.{.{ .key = "chain", .value = try map(a, &.{.{ .key = "network", .value = .{ .text = "moon" } }}) }}) }});
    try std.testing.expectError(error.BadConfig, shape.configOf("chain", bad, null));
}

// ------------------------------------------------------------ the facts: every status, a reorg's too

fn mine(prev: [32]u8, merkle_root: [32]u8, time: u32) [80]u8 {
    var h = c.header.Header{ .version = 1, .prev_hash = prev, .merkle_root = merkle_root, .time = time, .bits = 0x207fffff, .nonce = 0 };
    while (true) : (h.nonce += 1) {
        const raw = h.serialize();
        if (c.header.powOk(&raw)) return raw;
    }
}

/// A BUMP for a block holding one transaction: its root is the txid.
fn soloPath(a: std.mem.Allocator, height: u32, txid: [32]u8) ![]const u8 {
    var path: std.ArrayList(u8) = .empty;
    try path.appendSlice(a, &.{ 0xfd, 0, 0, 0x01, 0x01, 0x00, 0x02 });
    std.mem.writeInt(u16, path.items[1..3], @intCast(height), .little);
    try path.appendSlice(a, &txid);
    return path.items;
}

const Tx = struct { tx: c.bsvz.transaction.Transaction, raw: []const u8, txid: [32]u8 };
const priv: [32]u8 = .{0x11} ** 32;

fn p2pkh() ![25]u8 {
    const pk = (try (try c.bsvz.primitives.ec.PrivateKey.fromBytes(priv)).publicKey()).toCompressedSec1();
    var s: [25]u8 = undefined;
    s[0..3].* = .{ 0x76, 0xa9, 0x14 };
    s[3..23].* = c.bsvz.crypto.hash.hash160(&pk).bytes;
    s[23..25].* = .{ 0x88, 0xac };
    return s;
}

/// The funding: one input from nowhere, one P2PKH output of 10 000 to our key.
fn funding(a: std.mem.Allocator) !Tx {
    var raw: std.ArrayList(u8) = .empty;
    try raw.appendSlice(a, &.{ 1, 0, 0, 0, 1 });
    try raw.appendSlice(a, &([_]u8{0x72} ** 32));
    try raw.appendSlice(a, &.{ 0, 0, 0, 0, 1, 0x51, 0xff, 0xff, 0xff, 0xff, 1 });
    var sats: [8]u8 = undefined;
    std.mem.writeInt(u64, &sats, 10_000, .little);
    try raw.appendSlice(a, &sats);
    try raw.append(a, 25);
    try raw.appendSlice(a, &(try p2pkh()));
    try raw.appendSlice(a, &.{ 0, 0, 0, 0 });
    return .{ .tx = try c.bsvz.transaction.Transaction.parse(a, raw.items), .raw = raw.items, .txid = c.beef.txidOf(raw.items) };
}

/// The funding's output spent to our key again (signed P2PKH).
fn spend(a: std.mem.Allocator, src: *const c.bsvz.transaction.Transaction) !Tx {
    const bsvz = c.bsvz;
    var b = bsvz.transaction.Builder.init(a);
    try b.addInputFromTx(src, 0);
    try b.addOutput(.{ .satoshis = 9_000, .locking_script = bsvz.script.Script.init(try a.dupe(u8, &(try p2pkh()))) });
    var tx = try b.build();
    const key = try bsvz.crypto.PrivateKey.fromBytes(priv);
    const prev = src.outputs[0];
    const u = try bsvz.transaction.templates.p2pkh_spend.signAndBuildUnlockingScript(a, &tx, 0, prev.locking_script, prev.satoshis, key, bsvz.transaction.templates.p2pkh_spend.default_scope);
    @constCast(tx.inputs)[0].unlocking_script = u;
    const raw = try tx.serialize(a);
    return .{ .tx = tx, .raw = raw, .txid = c.beef.txidOf(raw) };
}

fn expectFact(e: Value, txid: [32]u8, status: []const u8, height: ?u64) !void {
    var name: [64 + 9]u8 = undefined;
    _ = try std.fmt.bufPrint(&name, "chain/tx/{s}", .{&c.header.toHex(txid)});
    try std.testing.expectEqualStrings(&name, e.getText("event").?);
    try std.testing.expectEqualStrings(status, e.getText("status").?);
    try std.testing.expectEqual(height, e.getUint("height"));
}

/// The fact about `txid` among `facts` (exactly one).
fn factOf(facts: []const Value, txid: [32]u8) !Value {
    var name: [64 + 9]u8 = undefined;
    _ = try std.fmt.bufPrint(&name, "chain/tx/{s}", .{&c.header.toHex(txid)});
    var found: ?Value = null;
    for (facts) |f| if (std.mem.eql(u8, f.getText("event").?, &name)) {
        try std.testing.expect(found == null);
        found = f;
    };
    return found orelse error.NoFact;
}

test "every status a fact (0.12.0): pending at intake (its proven parent mined), a network status changes nothing, mined at 2, seen+reorged, mined at 4 — chain/tx/<txid> each time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const State = c.state.State;

    // Height 1 holds the funding; the child comes in unproven over it.
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    var st = try State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&h1});
    const child = try spend(a, &fund.tx);
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid))};
    var entries = [_]c.beef.Entry{
        .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx },
        .{ .txid = child.txid, .format = .raw, .raw = child.raw, .tx = child.tx },
    };
    const beef = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = child.txid, .bumps = &bumps, .entries = &entries });
    _ = try st.ingest(beef);
    // 0.10.0: every transaction gets a status at intake — the funding (proven in) `mined` at 1, the
    // child (only broadcast) `pending`.
    const intake = try shape.statusEvents(a, &st, "chain", child.txid);
    try std.testing.expectEqual(@as(usize, 2), intake.len);
    try expectFact(intake[0], fund.txid, "mined", 1);
    try expectFact(intake[1], child.txid, "pending", null);
    const ingested = try st.save();

    // 0.12.0 (David 2026-11-11): a status that is neither a rejection nor a proof changes nothing —
    // no fact, the state as it was.
    var st1 = try State.load(a, ms.store(), ingested, .regtest);
    try std.testing.expectEqual(State.Outcome.pending, try st1.applyStatus(child.txid, "SEEN_ON_NETWORK", null));
    try std.testing.expectEqual(State.Outcome.pending, try st1.applyStatus(child.txid, "RECEIVED", null));
    var facts = try shape.statusEvents(a, &st1, "chain", null);
    try std.testing.expectEqual(@as(usize, 0), facts.len);
    try std.testing.expectEqualStrings(ingested, try st1.save());
    // Ingested again: its status as it stands, once — still `pending`.
    _ = try st1.ingest(beef);
    facts = try shape.statusEvents(a, &st1, "chain", child.txid);
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try expectFact(facts[0], child.txid, "pending", null);
    const accepted = try st1.save();

    // Proven at height 2.
    var st2 = try State.load(a, ms.store(), accepted, .regtest);
    const h2 = mine(c.header.hash(&h1), child.txid, 1_700_001_200);
    _ = try st2.addHeaders(&.{&h2});
    try std.testing.expectEqual(State.Outcome.proven, try st2.applyStatus(child.txid, "MINED", try soloPath(a, 2, child.txid)));
    // 0.11.0: the step that saved the path raises the linkage; `mined` is the child's `proof` subscription step.
    try std.testing.expectEqual(@as(usize, 0), (try shape.statusEvents(a, &st2, "chain", null)).len);
    try std.testing.expect(factFor(try shape.proofEvents(a, &st2, "mychain"), "mychain/proof/", child.txid) != null);
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    try ix.latest.put(try shape.txName(a, "chain", child.txid), try shape.statusEvent(a, "chain", child.txid, "pending", null, null, null));
    facts = try shape.provenFacts(a, &st2, "chain", child.txid, ix.reader());
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try expectFact(facts[0], child.txid, "mined", 2);
    try ix.latest.put(facts[0].getText("event").?, facts[0]);
    const proven = try st2.save();

    // A heavier branch without it: reorged (no broadcast, no other fact).
    var st3 = try State.load(a, ms.store(), proven, .regtest);
    const alt2 = mine(c.header.hash(&h1), .{3} ** 32, 1_700_001_201);
    const alt3 = mine(c.header.hash(&alt2), .{4} ** 32, 1_700_001_202);
    _ = try st3.addHeaders(&.{ &alt2, &alt3 });
    // 0.11.0: the step that moved the chain raises the block's fact; `seen`/`reorged` is the block's
    // subscription step.
    try std.testing.expectEqual(@as(usize, 0), (try shape.statusEvents(a, &st3, "chain", null)).len);
    const bev = try shape.blockEvents(a, &st3, "chain");
    try std.testing.expectEqual(@as(usize, 1), bev.len);
    try std.testing.expectEqual(false, bev[0].getBool("active").?);
    facts = try shape.blockFacts(a, &st3, "chain", c.header.hash(&h2), 2, ix.reader());
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try expectFact(facts[0], child.txid, "seen", null);
    try std.testing.expectEqualStrings("reorged", facts[0].getText("reason").?);
    try ix.latest.put(facts[0].getText("event").?, facts[0]);
    try std.testing.expectEqual(@as(usize, 0), (try shape.blockFacts(a, &st3, "chain", c.header.hash(&h2), 2, ix.reader())).len); // woken again: nothing
    const reverted = try st3.save();

    // Proven again at height 4, another block: mined again, with its height.
    var st4 = try State.load(a, ms.store(), reverted, .regtest);
    const alt4 = mine(c.header.hash(&alt3), child.txid, 1_700_001_203);
    _ = try st4.addHeaders(&.{&alt4});
    try std.testing.expectEqual(State.Outcome.proven, try st4.applyStatus(child.txid, "MINED", try soloPath(a, 4, child.txid)));
    facts = try shape.provenFacts(a, &st4, "chain", child.txid, ix.reader());
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try expectFact(facts[0], child.txid, "mined", 4);
    // Ingested again, proven: `mined` as it stands.
    _ = try st4.ingest(beef);
    facts = try shape.statusEvents(a, &st4, "chain", child.txid);
    try std.testing.expectEqual(@as(usize, 1), facts.len);
}

test "rejected (0.10.0): a network rejection is the fact `rejected` with its reason, no cause, once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const State = c.state.State;
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    var st = try State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&h1});
    const child = try spend(a, &fund.tx);
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid))};
    var entries = [_]c.beef.Entry{
        .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx },
        .{ .txid = child.txid, .format = .raw, .raw = child.raw, .tx = child.tx },
    };
    const beef = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = child.txid, .bumps = &bumps, .entries = &entries });
    _ = try st.ingest(beef);
    // 0.12.0: DOUBLE_SPEND_ATTEMPTED is no rejection word (nothing); a double spend arrives as REJECTED.
    try std.testing.expectEqual(State.Outcome.pending, try st.applyStatus(child.txid, "DOUBLE_SPEND_ATTEMPTED", null));
    try std.testing.expectEqual(State.Outcome.rejected, try st.applyStatus(child.txid, "REJECTED", null));
    const facts = try shape.statusEvents(a, &st, "chain", child.txid);
    try std.testing.expectEqual(@as(usize, 2), facts.len); // the funding's intake `mined`, the child once
    const f = try factOf(facts, child.txid);
    try expectFact(f, child.txid, "rejected", null);
    try std.testing.expectEqualStrings("REJECTED", f.getText("reason").?);
    try std.testing.expect(f.get("by") == null);
}

test "a proof after a rejection (0.9.0, skein-sdk 0.18.0): the latest fact — `mined` with its height; the rejection's reason kept in state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const State = c.state.State;
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    var st = try State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&h1});
    const child = try spend(a, &fund.tx);
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid))};
    var entries = [_]c.beef.Entry{
        .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx },
        .{ .txid = child.txid, .format = .raw, .raw = child.raw, .tx = child.tx },
    };
    const beef = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = child.txid, .bumps = &bumps, .entries = &entries });
    _ = try st.ingest(beef);
    try std.testing.expectEqual(State.Outcome.rejected, try st.applyStatus(child.txid, "REJECTED", null));
    const rejected = try st.save();

    var st2 = try State.load(a, ms.store(), rejected, .regtest);
    const h2 = mine(c.header.hash(&h1), child.txid, 1_700_001_200);
    _ = try st2.addHeaders(&.{&h2});
    try std.testing.expectEqual(State.Outcome.proven, try st2.applyStatus(child.txid, "MINED", try soloPath(a, 2, child.txid)));
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    const facts = try shape.provenFacts(a, &st2, "chain", child.txid, ix.reader()); // its `proof` subscription step
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try expectFact(facts[0], child.txid, "mined", 2);
    try std.testing.expectEqualStrings("REJECTED", (try st2.record((try st2.settlementCid(child.txid)).?)).getText("reason").?);
}

// ------------------------------------------------------------ 0.10.0: output states, by subscription

/// The event index as the handler reads it: the latest record per name (a stand-in for `events`).
const Index = struct {
    latest: std.StringHashMap(Value),
    posts: usize = 0,
    fn reader(self: *Index) shape.Latest {
        return .{ .ptr = self, .f = struct {
            fn f(p: *anyopaque, _: std.mem.Allocator, name: []const u8) anyerror!?Value {
                const ix: *Index = @ptrCast(@alignCast(p));
                return ix.latest.get(name);
            }
        }.f };
    }
    /// The handler of every status fact a step emitted (each a step of its own: its posts land before the next).
    fn deliver(self: *Index, a: std.mem.Allocator, st: *c.state.State, facts: []const Value) !void {
        for (facts) |f| {
            const name = f.getText("event").?;
            const t = try c.header.fromHex(name[std.mem.lastIndexOfScalar(u8, name, '/').? + 1 ..]);
            for (try shape.outputEvents(a, st, "chain", t, self.reader())) |e| {
                try self.latest.put(e.getText("event").?, e);
                self.posts += 1;
            }
        }
    }
    fn state(self: *Index, a: std.mem.Allocator, txid: [32]u8, vout: u32) !?Value {
        return self.latest.get(try shape.outputName(a, "chain", txid, vout));
    }
};

fn expectOutput(v: ?Value, state: []const u8, by: [32]u8) !void {
    try std.testing.expectEqualStrings(state, v.?.getText("state").?);
    try std.testing.expectEqualStrings(&c.header.toHex(by), v.?.getText("spentBy").?);
}

/// A second spend of the funding's output (another amount: another txid).
fn spendOther(a: std.mem.Allocator, src: *const c.bsvz.transaction.Transaction) !Tx {
    const bsvz = c.bsvz;
    var b = bsvz.transaction.Builder.init(a);
    try b.addInputFromTx(src, 0);
    try b.addOutput(.{ .satoshis = 8_000, .locking_script = bsvz.script.Script.init(try a.dupe(u8, &(try p2pkh()))) });
    var tx = try b.build();
    const key = try bsvz.crypto.PrivateKey.fromBytes(priv);
    const prev = src.outputs[0];
    const u = try bsvz.transaction.templates.p2pkh_spend.signAndBuildUnlockingScript(a, &tx, 0, prev.locking_script, prev.satoshis, key, bsvz.transaction.templates.p2pkh_spend.default_scope);
    @constCast(tx.inputs)[0].unlocking_script = u;
    const raw = try tx.serialize(a);
    return .{ .tx = tx, .raw = raw, .txid = c.beef.txidOf(raw) };
}

fn beefOver(a: std.mem.Allocator, fund: Tx, proven: ?Tx, proven_h: u32, rest: []const Tx) ![]const u8 {
    var bumps: std.ArrayList(c.bsvz.spv.MerklePath) = .empty;
    var entries: std.ArrayList(c.beef.Entry) = .empty;
    try bumps.append(a, try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid)));
    try entries.append(a, .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx });
    if (proven) |p| {
        try bumps.append(a, try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, proven_h, p.txid)));
        try entries.append(a, .{ .txid = p.txid, .format = .raw_with_bump, .bump = 1, .raw = p.raw, .tx = p.tx });
    }
    for (rest) |t| try entries.append(a, .{ .txid = t.txid, .format = .raw, .raw = t.raw, .tx = t.tx });
    return c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = entries.items[entries.items.len - 1].txid, .bumps = bumps.items, .entries = entries.items });
}

test "two spenders (0.10.0): A taken in (spent by A); a proven B — A rejected double-spent by B, the output spent by B; again, nothing posted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const State = c.state.State;
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };

    // Step 1: A comes in unproven over the funding.
    var st = try State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&h1});
    const ta = try spend(a, &fund.tx);
    const g = try st.ingest(try beefOver(a, fund, null, 0, &.{ta}));
    try std.testing.expectEqual(@as(usize, 2), st.added.items.len); // the funding and A: each subscribed
    try ix.deliver(a, &st, try shape.statusEvents(a, &st, "chain", g.txid));
    try expectOutput(try ix.state(a, fund.txid, 0), "spent", ta.txid);
    const s1 = try st.save();

    // Step 2: B, spending the same output, comes in proven at 2.
    var st2 = try State.load(a, ms.store(), s1, .regtest);
    const tb = try spendOther(a, &fund.tx);
    _ = try st2.addHeaders(&.{&mine(c.header.hash(&h1), tb.txid, 1_700_001_200)});
    const g2 = try st2.ingest(try beefOver(a, fund, tb, 2, &.{}));
    const intake = try shape.statusEvents(a, &st2, "chain", g2.txid); // B mined at intake
    try expectFact(try factOf(intake, tb.txid), tb.txid, "mined", 2);
    // 0.11.0: A's double spend is settled in B's `proof` subscription step.
    var lx = Index{ .latest = std.StringHashMap(Value).init(a) };
    for (intake) |f| try lx.latest.put(f.getText("event").?, f);
    const settled = try shape.provenFacts(a, &st2, "chain", tb.txid, lx.reader());
    const facts = try std.mem.concat(a, Value, &.{ intake, settled });
    const fa = try factOf(facts, ta.txid);
    try expectFact(fa, ta.txid, "rejected", null);
    try std.testing.expectEqualStrings("double-spent", fa.getText("reason").?);
    try std.testing.expectEqualStrings(&c.header.toHex(tb.txid), fa.getText("by").?);
    try expectFact(try factOf(facts, tb.txid), tb.txid, "mined", 2);
    const before = ix.posts;
    try ix.deliver(a, &st2, facts);
    try expectOutput(try ix.state(a, fund.txid, 0), "spent", tb.txid);
    try std.testing.expectEqual(before + 1, ix.posts); // one post: A's handler; B's finds it said
    // The same facts again (any order): nothing more to post.
    const rev = try a.dupe(Value, facts);
    std.mem.reverse(Value, rev);
    try ix.deliver(a, &st2, rev);
    try std.testing.expectEqual(before + 1, ix.posts);

    // The other order from step 1's index: B's handler first, then A's — the same end state.
    var ix2 = Index{ .latest = std.StringHashMap(Value).init(a) };
    try ix2.latest.put(try shape.outputName(a, "chain", fund.txid, 0), .{ .map = try a.dupe(c.cbor.Entry, &.{
        .{ .key = "event", .value = .{ .text = try shape.outputName(a, "chain", fund.txid, 0) } },
        .{ .key = "state", .value = .{ .text = "spent" } },
        .{ .key = "spentBy", .value = .{ .text = try a.dupe(u8, &c.header.toHex(ta.txid)) } },
    }) });
    try ix2.deliver(a, &st2, rev);
    try expectOutput(try ix2.state(a, fund.txid, 0), "spent", tb.txid);
}

test "rolled back (0.10.0): the only spender rejected by the network — the output rolled back (by it), once; a later proof of it — spent again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const State = c.state.State;
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    var st = try State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&h1});
    const ta = try spend(a, &fund.tx);
    const g = try st.ingest(try beefOver(a, fund, null, 0, &.{ta}));
    try ix.deliver(a, &st, try shape.statusEvents(a, &st, "chain", g.txid));
    const s1 = try st.save();

    var st2 = try State.load(a, ms.store(), s1, .regtest);
    _ = try st2.applyStatus(ta.txid, "REJECTED", null);
    const facts = try shape.statusEvents(a, &st2, "chain", null);
    try ix.deliver(a, &st2, facts);
    try expectOutput(try ix.state(a, fund.txid, 0), "rolledBack", ta.txid);
    const n = ix.posts;
    try ix.deliver(a, &st2, facts);
    try std.testing.expectEqual(n, ix.posts);
    const s2 = try st2.save();

    // Mined after all (a proof is the latest fact): spent by it again.
    var st3 = try State.load(a, ms.store(), s2, .regtest);
    _ = try st3.addHeaders(&.{&mine(c.header.hash(&h1), ta.txid, 1_700_001_200)});
    _ = try st3.applyStatus(ta.txid, "MINED", try soloPath(a, 2, ta.txid));
    var lx = Index{ .latest = std.StringHashMap(Value).init(a) };
    try ix.deliver(a, &st3, try shape.provenFacts(a, &st3, "chain", ta.txid, lx.reader())); // its `proof` step
    try expectOutput(try ix.state(a, fund.txid, 0), "spent", ta.txid);
}

test "outputs (0.10.0): a coinbase input posts nothing; an output with no message and no live spender posts nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    // A coinbase: one input, txid zero, vout 0xffffffff (putTx does not verify).
    var raw: std.ArrayList(u8) = .empty;
    try raw.appendSlice(a, &.{ 1, 0, 0, 0, 1 });
    try raw.appendSlice(a, &([_]u8{0} ** 32));
    try raw.appendSlice(a, &.{ 0xff, 0xff, 0xff, 0xff, 1, 0x51, 0xff, 0xff, 0xff, 0xff, 1 });
    try raw.appendSlice(a, &.{ 0x10, 0x27, 0, 0, 0, 0, 0, 0, 1, 0x51, 0, 0, 0, 0 });
    const cb = c.beef.txidOf(raw.items);
    _ = try st.putTx(cb, raw.items);
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    try std.testing.expectEqual(@as(usize, 0), (try shape.outputEvents(a, &st, "chain", cb, ix.reader())).len);
    // Not held: nothing.
    try std.testing.expectEqual(@as(usize, 0), (try shape.outputEvents(a, &st, "chain", .{7} ** 32, ix.reader())).len);
}

test "ingest answer (0.10.0): {txid, status, height?, reason?, by?} in the four words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const fund = try funding(a);
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600)});
    const ta = try spend(a, &fund.tx);
    const g = try st.ingest(try beefOver(a, fund, null, 0, &.{ta}));
    const ans = try shape.ingestAnswer(a, &st, "chain", g.txid);
    try std.testing.expectEqualStrings(&c.header.toHex(ta.txid), ans.getText("txid").?);
    try std.testing.expectEqualStrings("pending", ans.getText("status").?);
    try std.testing.expect(ans.get("event") == null);
    const af = try shape.ingestAnswer(a, &st, "chain", fund.txid);
    try std.testing.expectEqualStrings("mined", af.getText("status").?);
    try std.testing.expectEqual(@as(?u64, 1), af.getUint("height"));
}

// ------------------------------------------------------------ 0.11.0: linkage facts; status by subscription

fn pairBytes(a: std.mem.Allocator, height: u32, left: [32]u8, right: [32]u8) ![]const u8 {
    var path: std.ArrayList(u8) = .empty;
    try path.appendSlice(a, &.{ 0xfd, 0, 0, 0x01, 0x02, 0x00, 0x02 });
    std.mem.writeInt(u16, path.items[1..3], @intCast(height), .little);
    try path.appendSlice(a, &left);
    try path.appendSlice(a, &.{ 0x01, 0x00 }); // the right leaf unflagged: a sibling hash
    try path.appendSlice(a, &right);
    return path.items;
}

const Live = struct { fund: Tx, p: Tx, x: Tx, cc: Tx, h1: [80]u8, h2: [80]u8 };

/// The funding at 1; P spends it and X spends P, both mined in block 2 (P at 0, X at 1); C spends X, unmined.
fn liveWorld(a: std.mem.Allocator, st: *c.state.State) !Live {
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    const p = try spend(a, &fund.tx);
    const x = try spend(a, &p.tx);
    const cc = try spend(a, &x.tx);
    const h2 = mine(c.header.hash(&h1), c.store.dblSha256(&(p.txid ++ x.txid)), 1_700_001_200);
    _ = try st.addHeaders(&.{ &h1, &h2 });
    return .{ .fund = fund, .p = p, .x = x, .cc = cc, .h1 = h1, .h2 = h2 };
}

fn factFor(facts: []const Value, name_prefix: []const u8, txid: [32]u8) ?Value {
    for (facts) |f| {
        const n = f.getText("event").?;
        if (std.mem.startsWith(u8, n, name_prefix) and std.mem.endsWith(u8, n, &c.header.toHex(txid))) return f;
    }
    return null;
}

test "0.11.0 the live sequence: P's path saved — chain/proof for P and X (X unflagged, unheld); X arrives bare with child C — X's first fact mined at 2, never broadcast; C pending, its bundle has X proven" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    const z = try liveWorld(a, &st);
    var bumps = [_]c.bsvz.spv.MerklePath{ try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, z.fund.txid)), try c.bsvz.spv.MerklePath.parse(a, try pairBytes(a, 2, z.p.txid, z.x.txid)) };
    var e1 = [_]c.beef.Entry{
        .{ .txid = z.fund.txid, .format = .raw_with_bump, .bump = 0, .raw = z.fund.raw, .tx = z.fund.tx },
        .{ .txid = z.p.txid, .format = .raw_with_bump, .bump = 1, .raw = z.p.raw, .tx = z.p.tx },
    };
    _ = try st.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = z.p.txid, .bumps = &bumps, .entries = &e1 }));
    const proofs = try shape.proofEvents(a, &st, "chain");
    try std.testing.expectEqual(@as(usize, 3), proofs.len); // the funding, P, X
    const px = factFor(proofs, "chain/proof/", z.x.txid).?;
    try std.testing.expectEqual(@as(?u64, 2), px.getUint("height"));
    try std.testing.expectEqual(@as(?u64, 1), px.getUint("position"));
    try std.testing.expectEqualStrings(&c.header.toHex(c.header.hash(&z.h2)), px.getText("block").?);
    const s1 = try st.save();

    var st2 = try c.state.State.load(a, ms.store(), s1, .regtest);
    var e2 = [_]c.beef.Entry{
        .{ .txid = z.p.txid, .format = .txid_only },
        .{ .txid = z.x.txid, .format = .raw, .raw = z.x.raw, .tx = z.x.tx },
        .{ .txid = z.cc.txid, .format = .raw, .raw = z.cc.raw, .tx = z.cc.tx },
    };
    const g = try st2.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = z.cc.txid, .bumps = &.{}, .entries = &e2 }));
    try std.testing.expectEqual(@as(usize, 0), (try shape.proofEvents(a, &st2, "chain")).len); // nothing new linked
    const facts = try shape.statusEvents(a, &st2, "chain", g.txid);
    try expectFact(factFor(facts, "chain/tx/", z.x.txid).?, z.x.txid, "mined", 2);
    try expectFact(factFor(facts, "chain/tx/", z.cc.txid).?, z.cc.txid, "pending", null);
    try std.testing.expectEqual(@as(usize, 1), g.registered.len); // C only: X is never broadcast
    try std.testing.expectEqualSlices(u8, &z.cc.txid, &g.registered[0]);
    const out = try c.beef.parse(a, (try st2.beefOf(z.cc.txid)).?);
    for (out.entries) |e| if (std.mem.eql(u8, &e.txid, &z.x.txid)) try std.testing.expectEqual(c.beef.Format.raw_with_bump, e.format);
}

test "0.11.0 a proof after the transaction: X held pending, P's path arrives — chain/proof/X; X's subscription step raises mined at 2 once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    const z = try liveWorld(a, &st);
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, z.fund.txid))};
    var e1 = [_]c.beef.Entry{
        .{ .txid = z.fund.txid, .format = .raw_with_bump, .bump = 0, .raw = z.fund.raw, .tx = z.fund.tx },
        .{ .txid = z.p.txid, .format = .raw, .raw = z.p.raw, .tx = z.p.tx },
        .{ .txid = z.x.txid, .format = .raw, .raw = z.x.raw, .tx = z.x.tx },
    };
    _ = try st.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = z.x.txid, .bumps = &bumps, .entries = &e1 }));
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    for (try shape.statusEvents(a, &st, "chain", z.x.txid)) |f| try ix.latest.put(f.getText("event").?, f);
    try std.testing.expectEqualStrings("pending", ix.latest.get(try shape.txName(a, "chain", z.x.txid)).?.getText("status").?);
    const s1 = try st.save();

    // The broadcaster's proof of P: its path covers X.
    var st2 = try c.state.State.load(a, ms.store(), s1, .regtest);
    _ = try st2.applyStatus(z.p.txid, "MINED", try pairBytes(a, 2, z.p.txid, z.x.txid));
    const proofs = try shape.proofEvents(a, &st2, "chain");
    try std.testing.expect(factFor(proofs, "chain/proof/", z.x.txid) != null);
    const step_facts = try shape.statusEvents(a, &st2, "chain", null);
    try std.testing.expect(factFor(step_facts, "chain/tx/", z.p.txid) == null); // P's and X's come by their subscriptions
    try std.testing.expect(factFor(step_facts, "chain/tx/", z.x.txid) == null);
    const pp = try shape.provenFacts(a, &st2, "chain", z.p.txid, ix.reader());
    try expectFact(factFor(pp, "chain/tx/", z.p.txid).?, z.p.txid, "mined", 2);
    for (pp) |f| try ix.latest.put(f.getText("event").?, f);
    const s2 = try st2.save();

    // X's `proof` subscription step.
    var st3 = try c.state.State.load(a, ms.store(), s2, .regtest);
    const pf = try shape.provenFacts(a, &st3, "chain", z.x.txid, ix.reader());
    try std.testing.expectEqual(@as(usize, 1), pf.len);
    try expectFact(pf[0], z.x.txid, "mined", 2);
    try std.testing.expect((try st3.broadcastRecord(z.x.txid)) == null);
    try ix.latest.put(pf[0].getText("event").?, pf[0]);
    // Woken again (the same linkage): nothing new.
    try std.testing.expectEqual(@as(usize, 0), (try shape.provenFacts(a, &st3, "chain", z.x.txid, ix.reader())).len);
    // Its output follows from that fact: P.0 spent by X.
    var out_ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    try out_ix.deliver(a, &st3, pf);
    try expectOutput(try out_ix.state(a, z.p.txid, 0), "spent", z.x.txid);
}

test "0.11.0 held rejected, then a path covering it: the subscription step raises mined (a proof overrides a rejection)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    const z = try liveWorld(a, &st);
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, z.fund.txid))};
    var e1 = [_]c.beef.Entry{
        .{ .txid = z.fund.txid, .format = .raw_with_bump, .bump = 0, .raw = z.fund.raw, .tx = z.fund.tx },
        .{ .txid = z.p.txid, .format = .raw, .raw = z.p.raw, .tx = z.p.tx },
        .{ .txid = z.x.txid, .format = .raw, .raw = z.x.raw, .tx = z.x.tx },
    };
    _ = try st.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = z.x.txid, .bumps = &bumps, .entries = &e1 }));
    _ = try st.applyStatus(z.x.txid, "REJECTED", null);
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    try ix.latest.put(try shape.txName(a, "chain", z.x.txid), try shape.statusNow(a, &st, "chain", z.x.txid));
    const s1 = try st.save();

    var st2 = try c.state.State.load(a, ms.store(), s1, .regtest);
    _ = try st2.applyStatus(z.p.txid, "MINED", try pairBytes(a, 2, z.p.txid, z.x.txid));
    const s2 = try st2.save();
    var st3 = try c.state.State.load(a, ms.store(), s2, .regtest);
    const pf = try shape.provenFacts(a, &st3, "chain", z.x.txid, ix.reader());
    try std.testing.expectEqual(@as(usize, 1), pf.len);
    try expectFact(pf[0], z.x.txid, "mined", 2);
}

// ------------------------------------------------------------ 0.11.0 phase 2: parents and blocks by subscription

test "0.11.0 parents: P rejected — X (P's child) rejected input-rejected in P's step, C (X's child) in X's; P proven covering X — X mined, C revived (pending, broadcast again)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    const z = try liveWorld(a, &st);
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, z.fund.txid))};
    var e1 = [_]c.beef.Entry{
        .{ .txid = z.fund.txid, .format = .raw_with_bump, .bump = 0, .raw = z.fund.raw, .tx = z.fund.tx },
        .{ .txid = z.p.txid, .format = .raw, .raw = z.p.raw, .tx = z.p.tx },
        .{ .txid = z.x.txid, .format = .raw, .raw = z.x.raw, .tx = z.x.tx },
        .{ .txid = z.cc.txid, .format = .raw, .raw = z.cc.raw, .tx = z.cc.tx },
    };
    _ = try st.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = z.cc.txid, .bumps = &bumps, .entries = &e1 }));
    const s0 = try st.save();

    var st1 = try c.state.State.load(a, ms.store(), s0, .regtest);
    _ = try st1.applyStatus(z.p.txid, "REJECTED", null);
    const f0 = try shape.statusEvents(a, &st1, "chain", null);
    try expectFact(factFor(f0, "chain/tx/", z.p.txid).?, z.p.txid, "rejected", null);
    try std.testing.expect(factFor(f0, "chain/tx/", z.x.txid) == null); // no walk at the source
    const fx = try shape.parentFacts(a, &st1, "chain", z.p.txid); // P's fact steps `parents`
    const rx = factFor(fx, "chain/tx/", z.x.txid).?;
    try expectFact(rx, z.x.txid, "rejected", null);
    try std.testing.expectEqualStrings("input-rejected", rx.getText("reason").?);
    try std.testing.expectEqualStrings(&c.header.toHex(z.p.txid), rx.getText("by").?);
    const s1 = try st1.save();
    var st1b = try c.state.State.load(a, ms.store(), s1, .regtest);
    const fc = try shape.parentFacts(a, &st1b, "chain", z.x.txid); // X's fact steps `parents`
    const rc = factFor(fc, "chain/tx/", z.cc.txid).?;
    try expectFact(rc, z.cc.txid, "rejected", null);
    try std.testing.expectEqualStrings(&c.header.toHex(z.p.txid), rc.getText("by").?); // the root
    const s2 = try st1b.save();

    // P mined in block 2 with X: the path links both; X's `proof` step: mined (its input-rejected overridden).
    var st2 = try c.state.State.load(a, ms.store(), s2, .regtest);
    _ = try st2.applyStatus(z.p.txid, "MINED", try pairBytes(a, 2, z.p.txid, z.x.txid));
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    try ix.latest.put(try shape.txName(a, "chain", z.x.txid), rx);
    const px = try shape.provenFacts(a, &st2, "chain", z.x.txid, ix.reader());
    try expectFact(factFor(px, "chain/tx/", z.x.txid).?, z.x.txid, "mined", 2);
    // X's fact steps `parents`: C revived — pending, its broadcast registered again (the chain app broadcasts it).
    const fr = try shape.parentFacts(a, &st2, "chain", z.x.txid);
    try expectFact(factFor(fr, "chain/tx/", z.cc.txid).?, z.cc.txid, "pending", null);
    try std.testing.expectEqual(@as(usize, 1), st2.revived.items.len);
    try std.testing.expectEqualSlices(u8, &z.cc.txid, &st2.revived.items[0]);
}

test "0.11.0 block out and back by subscription: seen/reorged when it leaves, mined again when it returns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    const child = try spend(a, &fund.tx);
    const h2 = mine(c.header.hash(&h1), child.txid, 1_700_001_200);
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{ &h1, &h2 });
    var bumps = [_]c.bsvz.spv.MerklePath{ try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid)), try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 2, child.txid)) };
    var e1 = [_]c.beef.Entry{
        .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx },
        .{ .txid = child.txid, .format = .raw_with_bump, .bump = 1, .raw = child.raw, .tx = child.tx },
    };
    _ = try st.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = child.txid, .bumps = &bumps, .entries = &e1 }));
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    for (try shape.statusEvents(a, &st, "chain", child.txid)) |f| try ix.latest.put(f.getText("event").?, f);
    const s1 = try st.save();
    // Out.
    var st2 = try c.state.State.load(a, ms.store(), s1, .regtest);
    const alt2 = mine(c.header.hash(&h1), .{3} ** 32, 1_700_001_201);
    const alt3 = mine(c.header.hash(&alt2), .{4} ** 32, 1_700_001_202);
    _ = try st2.addHeaders(&.{ &alt2, &alt3 });
    const out = try shape.blockFacts(a, &st2, "chain", c.header.hash(&h2), 2, ix.reader());
    try expectFact(factFor(out, "chain/tx/", child.txid).?, child.txid, "seen", null);
    for (out) |f| try ix.latest.put(f.getText("event").?, f);
    const s2 = try st2.save();
    // Back: the first branch heavier again (in one run from the fork).
    var st3 = try c.state.State.load(a, ms.store(), s2, .regtest);
    const h3 = mine(c.header.hash(&h2), .{5} ** 32, 1_700_001_203);
    const h4 = mine(c.header.hash(&h3), .{6} ** 32, 1_700_001_204);
    _ = try st3.addHeaders(&.{ &h2, &h3, &h4 });
    const bev = try shape.blockEvents(a, &st3, "chain");
    try std.testing.expectEqual(@as(usize, 1), bev.len);
    try std.testing.expectEqual(true, bev[0].getBool("active").?);
    const back = try shape.blockFacts(a, &st3, "chain", c.header.hash(&h2), 2, ix.reader());
    try expectFact(factFor(back, "chain/tx/", child.txid).?, child.txid, "mined", 2);
    try std.testing.expect((try st3.broadcastRecord(child.txid)) == null);
}

test "0.11.0 children: P rejected by the network; its child X proven later — X's fact lifts P's rejection (unproven, broadcast again), no linkage invented" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    const p = try spend(a, &fund.tx);
    const x = try spend(a, &p.tx);
    _ = try st.addHeaders(&.{ &h1, &mine(c.header.hash(&h1), x.txid, 1_700_001_200) });
    var bumps = [_]c.bsvz.spv.MerklePath{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid))};
    var e1 = [_]c.beef.Entry{
        .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx },
        .{ .txid = p.txid, .format = .raw, .raw = p.raw, .tx = p.tx },
        .{ .txid = x.txid, .format = .raw, .raw = x.raw, .tx = x.tx },
    };
    _ = try st.ingest(try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = x.txid, .bumps = &bumps, .entries = &e1 }));
    _ = try st.applyStatus(p.txid, "REJECTED", null);
    _ = try st.applyStatus(x.txid, "MINED", try soloPath(a, 2, x.txid));
    var st2 = try c.state.State.load(a, ms.store(), try st.save(), .regtest); // X's `children` step
    const facts = try shape.childFacts(a, &st2, "chain", x.txid);
    try expectFact(factFor(facts, "chain/tx/", p.txid).?, p.txid, "pending", null);
    try std.testing.expectEqual(@as(usize, 1), st2.revived.items.len);
    try std.testing.expect((try st2.proofBlock(p.txid)) == null);
}

// ------------------------------------------------------------ skein next (SPEC 6): the checks and ingest

const checks = @import("src/checks.zig");
const sdkcbor = @import("cbor");
const chaindoor = @import("chaindoor");

/// The funding's output 0 spent to our key for `sats` (signed P2PKH; `bad`: its signature spoiled).
fn spendSats(a: std.mem.Allocator, src: *const c.bsvz.transaction.Transaction, sats: u64, bad: bool) !Tx {
    const bsvz = c.bsvz;
    var b = bsvz.transaction.Builder.init(a);
    try b.addInputFromTx(src, 0);
    try b.addOutput(.{ .satoshis = @intCast(sats), .locking_script = bsvz.script.Script.init(try a.dupe(u8, &(try p2pkh()))) });
    var tx = try b.build();
    const prev = src.outputs[0];
    const sp = bsvz.transaction.templates.p2pkh_spend;
    const u = try sp.signAndBuildUnlockingScript(a, &tx, 0, prev.locking_script, prev.satoshis, try bsvz.crypto.PrivateKey.fromBytes(priv), sp.default_scope);
    if (bad) {
        const bytes = try a.dupe(u8, u.bytes);
        bytes[10] ^= 0x01;
        @constCast(tx.inputs)[0].unlocking_script = bsvz.script.Script.init(bytes);
    } else @constCast(tx.inputs)[0].unlocking_script = u;
    const raw = try tx.serialize(a);
    return .{ .tx = tx, .raw = raw, .txid = c.beef.txidOf(raw) };
}

/// A BEEF V2, Atomic for `child`: the funding proven by its solo BUMP at 1 (when `with_fund`), the child raw.
fn beefWith(a: std.mem.Allocator, fund: Tx, child: Tx, with_fund: bool) ![]const u8 {
    const bumps = try a.dupe(c.bsvz.spv.MerklePath, &.{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, fund.txid))});
    const f: c.beef.Entry = .{ .txid = fund.txid, .format = .raw_with_bump, .bump = 0, .raw = fund.raw, .tx = fund.tx };
    const ch: c.beef.Entry = .{ .txid = child.txid, .format = .raw, .raw = child.raw, .tx = child.tx };
    if (!with_fund) return c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = child.txid, .bumps = &.{}, .entries = try a.dupe(c.beef.Entry, &.{ch}) });
    return c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = child.txid, .bumps = bumps, .entries = try a.dupe(c.beef.Entry, &.{ f, ch }) });
}

/// The instance's store as chaindoor reads it.
fn readerOf(ms: *c.store.MemStore) chaindoor.check.Reader {
    const G = struct {
        fn get(ctx: *anyopaque, al: std.mem.Allocator, cid: []const u8) anyerror!?[]u8 {
            const m: *c.store.MemStore = @ptrCast(@alignCast(ctx));
            const b = m.store().tryGet(al, cid) orelse return null;
            return try al.dupe(u8, b);
        }
    };
    return .{ .ctx = ms, .get = G.get };
}

/// A check's arg as the kernel hands it: {request: {kind: "request", payload: {…, body}}, row}.
fn checkArg(a: std.mem.Allocator, body: []const u8) ![]u8 {
    var p = sdkcbor.MapBuilder.init(a);
    try p.put("method", sdkcbor.string("POST"));
    try p.put("path", sdkcbor.string("/overlay/submit"));
    try p.put("query", sdkcbor.string(""));
    try p.put("headers", .{ .map = &.{} });
    try p.put("body", .{ .bytes = body });
    var r = sdkcbor.MapBuilder.init(a);
    try r.put("kind", sdkcbor.string("request"));
    try r.put("payload", p.value());
    var m = sdkcbor.MapBuilder.init(a);
    try m.put("request", r.value());
    try m.put("row", .{ .map = &.{} });
    return sdkcbor.encode(a, m.value());
}

/// chain.beef passed: the blocks it named written (the kernel's COMMIT), the package it handed back
/// and the envelope it answered (chain's codec), and the blocks named.
const Checked = struct { pkg: Value, env: Value, blocks: []const []const u8 };

fn checkedOf(a: std.mem.Allocator, ms: *c.store.MemStore, state: []const u8, body: []const u8) !Checked {
    const out = try checks.beef(a, readerOf(ms), state, try checkArg(a, body));
    const ans = try cbor.decode(a, out.answer);
    if (ans.get("reject")) |r| {
        std.debug.print("refused: {s}\n", .{r.getText("reason").?});
        return error.Refused;
    }
    const pass = ans.get("pass").?;
    const cids = pass.getArray("blocks").?;
    const names = try a.alloc([]const u8, cids.len);
    for (out.blocks) |b| try ms.store().putBlock(b.cid, b.bytes);
    for (cids, names) |x, *n| n.* = x.cid;
    // The envelope it answers is the one it put where the body was.
    const env = pass.get("envelope").?;
    try std.testing.expectEqualSlices(u8, try cbor.encode(a, bodyEnvelope(pass.get("request").?)), try cbor.encode(a, env));
    return .{ .pkg = pass.get("request").?, .env = env, .blocks = names };
}

/// `validate {beef}` as another app's check calls it: passed, its blocks written (the kernel's COMMIT);
/// the envelope it answered (chain's codec).
fn validatedOf(a: std.mem.Allocator, ms: *c.store.MemStore, state: []const u8, bytes: []const u8) !Value {
    var arg = sdkcbor.MapBuilder.init(a);
    try arg.put("beef", .{ .bytes = bytes });
    const out = try checks.validate(a, readerOf(ms), state, try sdkcbor.encode(a, arg.value()));
    const ans = try cbor.decode(a, out.answer);
    if (ans.get("reject")) |r| {
        std.debug.print("refused: {s}\n", .{r.getText("reason").?});
        return error.Refused;
    }
    const pass = ans.get("pass").?;
    const cids = pass.getArray("blocks").?;
    try std.testing.expectEqual(out.blocks.len, cids.len);
    for (out.blocks, cids) |b, x| {
        try std.testing.expectEqualSlices(u8, b.cid, x.cid);
        try ms.store().putBlock(b.cid, b.bytes);
    }
    return pass.get("envelope").?;
}

/// The envelopes as the entry carries them (`door.chain`, through dag-cbor) and the record step reads
/// them (`args.envelopes`).
fn slotOf(a: std.mem.Allocator, envs: []const Value) ![]const Value {
    const args: Value = .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "fn", .value = .{ .text = "record" } },
        .{ .key = "envelopes", .value = .{ .array = try a.dupe(Value, envs) } },
    }) };
    return (try cbor.decode(a, try cbor.encode(a, args))).getArray("envelopes").?;
}

fn bodyEnvelope(pkg: Value) Value {
    return pkg.get("payload").?.get("body").?;
}

const Net = struct { ms: *c.store.MemStore, state: []const u8, fund: Tx, h1: [80]u8 };

/// A regtest chain to 1, its block the funding alone; the chain state knowing the header (saved).
fn net(a: std.mem.Allocator) !Net {
    const ms = try a.create(c.store.MemStore);
    ms.* = c.store.MemStore.init(std.testing.allocator);
    const fund = try funding(a);
    const h1 = mine(c.header.hash(&c.chain.Network.regtest.genesis()), fund.txid, 1_700_000_600);
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    _ = try st.addHeaders(&.{&h1});
    return .{ .ms = ms, .state = try st.save(), .fund = fund, .h1 = h1 };
}

test "skein next (chain stage): validate proves the BEEF once; recheck passes; the record step over the slot's envelope records it without proving again — spv.calls +1 in total" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const child = try spendSats(a, &n.fund.tx, 9_000, false);
    const calls0 = c.spv.calls;
    const env = try validatedOf(a, n.ms, n.state, try beefWith(a, n.fund, child, true));
    try std.testing.expectEqual(calls0 + 1, c.spv.calls);
    try std.testing.expect(c.record.envelopeOf(env) != null);
    var st = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    const envs = try slotOf(a, &.{env});
    try std.testing.expect((try checks.recheck(a, &st, n.ms.store(), envs)) == null);
    const got = try checks.recordStage(a, &st, envs);
    try std.testing.expectEqual(calls0 + 1, c.spv.calls); // recorded once, not verified twice
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualSlices(u8, &child.txid, &got[0].txid);
    try std.testing.expectEqual(@as(usize, 1), got[0].registered.len); // broadcast
    try std.testing.expect(try st.holds(child.txid));
    // chain.beef's envelope (door 1) records the same way.
    var n2 = try net(a);
    defer n2.ms.deinit();
    const ck = try checkedOf(a, n2.ms, n2.state, try beefWith(a, n2.fund, child, true));
    var st2 = try c.state.State.load(a, n2.ms.store(), n2.state, .regtest);
    const calls1 = c.spv.calls;
    _ = try checks.recordStage(a, &st2, try slotOf(a, &.{ck.env}));
    try std.testing.expectEqual(calls1, c.spv.calls);
    try std.testing.expectEqualStrings(try st.save(), try st2.save());
}

test "skein next (chain stage): record over two envelopes in order — the same chain state as ingesting both BEEFs in full in that order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const ta = try spendSats(a, &n.fund.tx, 9_000, false);
    const tc = try spendSats(a, &ta.tx, 8_000, false);
    // Each BEEF stands on its own: the second carries the first's transaction too.
    const b1 = try beefWith(a, n.fund, ta, true);
    const bumps = try a.dupe(c.bsvz.spv.MerklePath, &.{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, n.fund.txid))});
    const b2 = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = tc.txid, .bumps = bumps, .entries = try a.dupe(c.beef.Entry, &.{
        .{ .txid = n.fund.txid, .format = .raw_with_bump, .bump = 0, .raw = n.fund.raw, .tx = n.fund.tx },
        .{ .txid = ta.txid, .format = .raw, .raw = ta.raw, .tx = ta.tx },
        .{ .txid = tc.txid, .format = .raw, .raw = tc.raw, .tx = tc.tx },
    }) });
    const e1 = try validatedOf(a, n.ms, n.state, b1);
    const e2 = try validatedOf(a, n.ms, n.state, b2);
    const envs = try slotOf(a, &.{ e1, e2 });
    var st = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    st.now = 7;
    try std.testing.expect((try checks.recheck(a, &st, n.ms.store(), envs)) == null);
    const calls0 = c.spv.calls;
    const got = try checks.recordStage(a, &st, envs);
    try std.testing.expectEqual(calls0, c.spv.calls);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualSlices(u8, &ta.txid, &got[0].txid);
    try std.testing.expectEqualSlices(u8, &tc.txid, &got[1].txid);
    try std.testing.expect((try st.holds(ta.txid)) and (try st.holds(tc.txid)));
    var full = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    full.now = 7;
    _ = try full.ingest(b1);
    _ = try full.ingest(b2);
    try std.testing.expectEqualStrings(try full.save(), try st.save());
}

test "skein next (chain stage): a transaction made inside handed to ingest is proven on its own — a forged pointer record verified in full (ScriptFailed); a child's parent taken from held state, not the BEEF's ancestry; a rejected parent is not held" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const child = try spendSats(a, &n.fund.tx, 9_000, false);
    const ck = try checkedOf(a, n.ms, n.state, try beefWith(a, n.fund, child, true));
    // The forgery: the valid record with the child swapped for one whose signature is spoiled, and
    // claiming it proven by the BUMP; put as any program may put a block.
    const bad = try spendSats(a, &n.fund.tx, 9_000, true);
    _ = try n.ms.store().putBitcoin(a, .tx, bad.raw);
    const e = c.record.envelopeOf(ck.env).?;
    const rec0 = try n.ms.store().getValue(a, e.beef);
    var fields: std.ArrayList(cbor.Entry) = .empty;
    for (rec0.map) |f| {
        if (std.mem.eql(u8, f.key, "txs")) {
            try fields.append(a, .{ .key = "txs", .value = .{ .array = try a.dupe(Value, &.{ f.value.array[0], .{ .cid = try a.dupe(u8, &c.store.hashCid(.tx, bad.txid)) } }) } });
        } else if (std.mem.eql(u8, f.key, "bumps")) {
            var bf: std.ArrayList(cbor.Entry) = .empty;
            for (f.value.array[0].map) |x| try bf.append(a, if (std.mem.eql(u8, x.key, "proves")) .{ .key = "proves", .value = .{ .array = try a.dupe(Value, &.{ .{ .uint = 0 }, .{ .uint = 1 } }) } } else x);
            try fields.append(a, .{ .key = "bumps", .value = .{ .array = try a.dupe(Value, &.{.{ .map = bf.items }}) } });
        } else try fields.append(a, f);
    }
    const forged = try n.ms.store().putValue(a, .{ .map = fields.items });
    const env: Value = .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "form", .value = .{ .text = "atomic" } },
        .{ .key = "beef", .value = .{ .cid = forged } },
        .{ .key = "subject", .value = .{ .cid = try a.dupe(u8, &c.store.hashCid(.tx, bad.txid)) } },
    }) };
    const arg: Value = .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "beef", .value = env }}) };
    var st = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    const calls0 = c.spv.calls;
    try std.testing.expectError(error.ScriptFailed, checks.record(a, &st, n.ms.store(), arg));
    try std.testing.expectEqual(calls0 + 1, c.spv.calls);
    try std.testing.expect(!(try st.holds(bad.txid)));

    // The child held (the chain stage recorded it); a grandchild made inside a handler, handed to
    // ingest as an Atomic BEEF of itself alone: its parent is not in the BEEF — looked up in the
    // instance's held transactions (spv.zig) — and the funding is not needed. Verified once, held.
    _ = try checks.recordStage(a, &st, try slotOf(a, &.{ck.env}));
    const held = try st.save();
    const made = try spendSats(a, &child.tx, 8_000, false);
    const alone = try beefWith(a, n.fund, made, false);
    const lone: Value = .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "beef", .value = .{ .bytes = alone } }}) };
    const calls1 = c.spv.calls;
    const got = try checks.record(a, &st, n.ms.store(), lone);
    try std.testing.expectEqual(calls1 + 1, c.spv.calls);
    try std.testing.expectEqualSlices(u8, &made.txid, &got.txid);
    try std.testing.expect(try st.holds(made.txid));
    try std.testing.expectEqual(@as(usize, 1), got.registered.len); // itself only: the child was registered when it was recorded
    // Held means held and not rejected: the child rejected, the same grandchild has no source.
    var st2 = try c.state.State.load(a, n.ms.store(), held, .regtest);
    _ = try st2.applyStatus(child.txid, "REJECTED", null);
    try std.testing.expectError(error.MissingInput, checks.record(a, &st2, n.ms.store(), lone));
    try std.testing.expect(!(try st2.holds(made.txid)));
}

test "skein next (chain stage): validate over an arg that is not dag-cbor, chain.beef over a missing source, a body that is not a BEEF or an event — 400 ERR_BEEF, nothing named to store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const child = try spendSats(a, &n.fund.tx, 9_000, false);
    const missing = try beefWith(a, n.fund, child, false);
    const before = n.ms.count();
    const refused = struct {
        fn f(al: std.mem.Allocator, out: checks.Beef, why: ?[]const u8) !void {
            const ans = try cbor.decode(al, out.answer);
            const r = ans.get("reject").?;
            try std.testing.expectEqual(@as(?u64, 400), r.getUint("status"));
            try std.testing.expectEqualStrings("ERR_BEEF", r.getText("code").?);
            if (why) |w| try std.testing.expect(std.mem.startsWith(u8, r.getText("reason").?, w));
            try std.testing.expectEqual(@as(usize, 0), out.blocks.len);
        }
    }.f;
    try refused(a, try checks.validate(a, readerOf(n.ms), n.state, "not cbor"), "validate takes");
    try refused(a, try checks.beef(a, readerOf(n.ms), n.state, try checkArg(a, missing)), "MissingInput");
    try refused(a, try checks.beef(a, readerOf(n.ms), n.state, try checkArg(a, "{}")), chaindoor.check.NOT_A_BEEF_BODY);
    var ev = sdkcbor.MapBuilder.init(a);
    try ev.put("kind", sdkcbor.string("deploy"));
    try ev.put("beef", .{ .bytes = try beefWith(a, n.fund, child, true) });
    var earg = sdkcbor.MapBuilder.init(a);
    try earg.put("event", ev.value());
    try earg.put("row", .{ .map = &.{} });
    try refused(a, try checks.beef(a, readerOf(n.ms), n.state, try sdkcbor.encode(a, earg.value())), chaindoor.check.NOT_A_REQUEST);
    try std.testing.expectEqual(before, n.ms.count());
}

test "skein next: validate {beef} as another app's check calls it — the envelope and the blocks (chain.beef's over the same BEEF); a non-BEEF, a missing source, a bad arg refused 400 ERR_BEEF, nothing named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const child = try spendSats(a, &n.fund.tx, 9_000, false);
    const vArg = struct {
        fn f(al: std.mem.Allocator, v: sdkcbor.Value) ![]u8 {
            var m = sdkcbor.MapBuilder.init(al);
            try m.put("beef", v);
            return sdkcbor.encode(al, m.value());
        }
    }.f;
    const before = n.ms.count();
    const refused = struct {
        fn f(al: std.mem.Allocator, out: checks.Beef, why: []const u8) !void {
            const r = (try cbor.decode(al, out.answer)).get("reject").?;
            try std.testing.expectEqual(@as(?u64, 400), r.getUint("status"));
            try std.testing.expectEqualStrings("ERR_BEEF", r.getText("code").?);
            try std.testing.expect(std.mem.startsWith(u8, r.getText("reason").?, why));
            try std.testing.expectEqual(@as(usize, 0), out.blocks.len);
        }
    }.f;
    try refused(a, try checks.validate(a, readerOf(n.ms), n.state, try vArg(a, .{ .bytes = try beefWith(a, n.fund, child, false) })), "MissingInput");
    try refused(a, try checks.validate(a, readerOf(n.ms), n.state, try vArg(a, .{ .bytes = "{}" })), chaindoor.check.NOT_A_BEEF);
    try refused(a, try checks.validate(a, readerOf(n.ms), n.state, try vArg(a, sdkcbor.string("beef"))), "validate takes");
    try std.testing.expectEqual(before, n.ms.count());
    const b = try beefWith(a, n.fund, child, true);
    const out = try checks.validate(a, readerOf(n.ms), n.state, try vArg(a, .{ .bytes = b }));
    const pass = (try cbor.decode(a, out.answer)).get("pass").?;
    const ck = try checkedOf(a, n.ms, n.state, b);
    try std.testing.expectEqualSlices(u8, try cbor.encode(a, bodyEnvelope(ck.pkg)), try cbor.encode(a, pass.get("envelope").?));
    const cids = pass.getArray("blocks").?;
    try std.testing.expectEqual(ck.blocks.len, cids.len);
    for (ck.blocks, cids, out.blocks) |x, y, z| {
        try std.testing.expectEqualSlices(u8, x, y.cid);
        try std.testing.expectEqualSlices(u8, x, z.cid);
    }
}

test "skein next (chain stage): recheck — ERR_SPENT for the second of two spending one output (naming the first); a mined one never refused; ERR_REORGED; ERR_HELD for a txid-only entry since rejected; ERR_CONFLICT for two envelopes spending one output (the same one twice passes)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const ta = try spendSats(a, &n.fund.tx, 9_000, false);
    const tb = try spendSats(a, &n.fund.tx, 8_000, false);
    // Both validated against the same committed state: both pass.
    const ea = try validatedOf(a, n.ms, n.state, try beefWith(a, n.fund, ta, true));
    const eb = (try checkedOf(a, n.ms, n.state, try beefWith(a, n.fund, tb, true))).env;
    // In one arrival: ERR_CONFLICT; the same envelope twice is no conflict.
    var st0 = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    const both = (try checks.recheck(a, &st0, n.ms.store(), try slotOf(a, &.{ ea, eb }))).?;
    try std.testing.expectEqual(@as(u16, 409), both.status);
    try std.testing.expectEqualStrings("ERR_CONFLICT", both.code);
    try std.testing.expect(std.mem.indexOf(u8, both.reason, &c.header.toHex(ta.txid)) != null);
    try std.testing.expect(std.mem.indexOf(u8, both.reason, &c.header.toHex(tb.txid)) != null);
    try std.testing.expect((try checks.recheck(a, &st0, n.ms.store(), try slotOf(a, &.{ ea, ea }))) == null);
    // A commits first: recheck passes, the record step records it.
    var st = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    try std.testing.expect((try checks.recheck(a, &st, n.ms.store(), try slotOf(a, &.{ea}))) == null);
    _ = try checks.recordStage(a, &st, try slotOf(a, &.{ea}));
    const tip = try st.save();
    // B's recheck at the tip: refused, A named; nothing of B written.
    var st2 = try c.state.State.load(a, n.ms.store(), tip, .regtest);
    const r = (try checks.recheck(a, &st2, n.ms.store(), try slotOf(a, &.{eb}))).?;
    try std.testing.expectEqual(@as(u16, 409), r.status);
    try std.testing.expectEqualStrings("ERR_SPENT", r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.reason, &c.header.toHex(ta.txid)) != null);
    try std.testing.expect(std.mem.startsWith(u8, r.reason, "InputSpent"));
    try std.testing.expect(!(try st2.holds(tb.txid)));
    // A's child naming A by txid alone (A held, not rejected): validated; A then rejected — ERR_HELD.
    const kid = try spendSats(a, &ta.tx, 8_000, false);
    const v2 = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = null, .bumps = &.{}, .entries = try a.dupe(c.beef.Entry, &.{
        .{ .txid = ta.txid, .format = .txid_only },
        .{ .txid = kid.txid, .format = .raw, .raw = kid.raw, .tx = kid.tx },
    }) });
    const ek = try validatedOf(a, n.ms, tip, v2);
    try std.testing.expect((try checks.recheck(a, &st2, n.ms.store(), try slotOf(a, &.{ek}))) == null);
    var st4 = try c.state.State.load(a, n.ms.store(), tip, .regtest);
    _ = try st4.applyStatus(ta.txid, "REJECTED", null);
    const gone = (try checks.recheck(a, &st4, n.ms.store(), try slotOf(a, &.{ek}))).?;
    try std.testing.expectEqual(@as(u16, 409), gone.status);
    try std.testing.expectEqualStrings("ERR_HELD", gone.code);
    try std.testing.expect(std.mem.indexOf(u8, gone.reason, &c.header.toHex(ta.txid)) != null);
    // B mined (its BEEF proves it at 2): passes — the chain state rejects what it double-spends.
    _ = try st2.addHeaders(&.{&mine(c.header.hash(&n.h1), tb.txid, 1_700_001_200)});
    const tip2 = try st2.save();
    const bumps = try a.dupe(c.bsvz.spv.MerklePath, &.{try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 2, tb.txid))});
    const mined = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = tb.txid, .bumps = bumps, .entries = try a.dupe(c.beef.Entry, &.{.{ .txid = tb.txid, .format = .raw_with_bump, .bump = 0, .raw = tb.raw, .tx = tb.tx }}) });
    const em = try validatedOf(a, n.ms, tip2, mined);
    var st3 = try c.state.State.load(a, n.ms.store(), tip2, .regtest);
    try std.testing.expect((try checks.recheck(a, &st3, n.ms.store(), try slotOf(a, &.{em}))) == null);
    // The header at 2 the check relied on replaced (a reorg between CHECK and COMMIT): refused.
    const alt2 = mine(c.header.hash(&n.h1), .{7} ** 32, 1_700_001_201);
    const alt3 = mine(c.header.hash(&alt2), .{8} ** 32, 1_700_001_202);
    _ = try st3.addHeaders(&.{ &alt2, &alt3 });
    const moved = (try checks.recheck(a, &st3, n.ms.store(), try slotOf(a, &.{em}))).?;
    try std.testing.expectEqual(@as(u16, 409), moved.status);
    try std.testing.expectEqualStrings("ERR_REORGED", moved.code);
}

test "skein next: chain.proof — an early proof (no header yet) refused 425; a bad root refused; a proof under our header passes, nothing put" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var n = try net(a);
    defer n.ms.deinit();
    const child = try spendSats(a, &n.fund.tx, 9_000, false);
    var st = try c.state.State.load(a, n.ms.store(), n.state, .regtest);
    _ = try st.ingest(try beefWith(a, n.fund, child, true));
    const ev = struct {
        fn of(al: std.mem.Allocator, txid: [32]u8, path: []const u8) !Value {
            return .{ .map = try al.dupe(cbor.Entry, &.{
                .{ .key = "kind", .value = .{ .text = "proof" } },
                .{ .key = "txid", .value = .{ .text = try al.dupe(u8, &c.header.toHex(txid)) } },
                .{ .key = "path", .value = .{ .bytes = path } },
            }) };
        }
    }.of;
    const early = (try checks.proof(a, &st, try ev(a, child.txid, try soloPath(a, 2, child.txid)))).?;
    try std.testing.expectEqual(@as(u16, 425), early.status);
    try std.testing.expectEqualStrings("ERR_EARLY_PROOF", early.code);
    const wrong = (try checks.proof(a, &st, try ev(a, child.txid, try soloPath(a, 1, child.txid)))).?;
    try std.testing.expect(std.mem.startsWith(u8, wrong.reason, "RootMismatch"));
    const unheld = (try checks.proof(a, &st, try ev(a, .{3} ** 32, try soloPath(a, 1, .{3} ** 32)))).?;
    try std.testing.expectEqual(@as(u16, 404), unheld.status);
    _ = try st.addHeaders(&.{&mine(c.header.hash(&n.h1), child.txid, 1_700_001_200)});
    try std.testing.expect((try checks.proof(a, &st, try ev(a, child.txid, try soloPath(a, 2, child.txid)))) == null);
    try std.testing.expectEqual(c.state.Status.unproven, try st.status(child.txid));
}

test "skein next: the manifest — a rejection only on its row (/chain/rejected, role chain.status); the pointer event unchecked, the proof event checked; no row of the old forms; only the register row names a recheck or a service" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("etc/app.json"), .{});
    const rows = m.object.get("routes").?.array.items;
    var rejected: usize = 0;
    for (rows) |r| {
        const o = r.object;
        try std.testing.expect(o.get("transport") == null and o.get("address") == null and o.get("filters") == null);
        const kind = o.get("kind").?.string;
        const handler = o.get("handler").?.string;
        if (std.mem.eql(u8, handler, "chain.rejected")) {
            rejected += 1;
            try std.testing.expectEqualStrings("request", kind);
            try std.testing.expectEqualStrings("/chain/rejected", o.get("path").?.string);
            try std.testing.expectEqualStrings("chain.status", o.get("role").?.string);
        }
        if (std.mem.eql(u8, kind, "event")) {
            const name = o.get("name").?.string;
            if (std.mem.eql(u8, name, "chain")) try std.testing.expect(o.get("checks") == null);
            if (std.mem.eql(u8, name, "chain/proof")) try std.testing.expectEqualStrings("chain.proof", o.get("checks").?.array.items[0].string);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), rejected);
    try std.testing.expect(m.object.get("roles").?.object.get("status") != null);
    // The chain stage (2026-11-30): provides `validate` (door 2) beside `ingest`. Step 1 (WP-C1): the one
    // row naming a recheck, and the one naming a service, is the node's register row.
    const fns = m.object.get("provides").?.array.items[0].object.get("functions").?.object;
    try std.testing.expect(fns.get("validate") != null and fns.get("ingest") != null);
    try std.testing.expectEqual(false, fns.get("validate").?.object.get("writes").?.bool);
    for (rows) |r| {
        const is_register = std.mem.eql(u8, r.object.get("handler").?.string, "chain.register");
        try std.testing.expectEqual(is_register, r.object.get("recheck") != null);
        try std.testing.expectEqual(is_register, r.object.get("service") != null);
    }
}

// ------------------------------------------------------------ step 1 (WP-C1): the chain app as the node

/// What a row's recheck gets over the package chain.beef handed back ({request, row, method, path,
/// query, headers, body: <the envelope>}), the register request's query in it.
fn regArg(a: std.mem.Allocator, query: []const u8, pkg: Value) !Value {
    return .{ .map = try a.dupe(cbor.Entry, &.{
        .{ .key = "request", .value = pkg },
        .{ .key = "row", .value = .{ .map = &.{} } },
        .{ .key = "method", .value = .{ .text = "POST" } },
        .{ .key = "path", .value = .{ .text = "/chain/register" } },
        .{ .key = "query", .value = .{ .text = query } },
        .{ .key = "headers", .value = .{ .map = &.{} } },
        .{ .key = "body", .value = bodyEnvelope(pkg) },
    }) };
}

const W_QUERY = "?watcher=ov&callback=overlay%2Fchain";
const W_ID = "ov/overlay/chain";
const W2_QUERY = "?watcher=ov2&callback=overlay/chain";
const W2_ID = "ov2/overlay/chain";

/// One node commit of a register arrival, as the kernel runs it: the claim (`recheck`) and the row's
/// recheck (`registered`) at the tip, both passing; the record step (recorded, its facts raised, the
/// state saved, its fan-out); then the handler, a step of its own (watch rows, the state saved, its
/// one event). `ix` stands in for the event index (the latest fact per name), updated as the kernel's.
const Commit = struct {
    got: []const c.state.Ingested,
    raised: []const Value,
    record_events: []const Value,
    reg: checks.Registered,
    reg_event: ?Value,
    state: []const u8,
};

fn commitReg(a: std.mem.Allocator, ms: *c.store.MemStore, tip: []const u8, ck: Checked, query: []const u8, ix: *Index) !Commit {
    var st = try c.state.State.load(a, ms.store(), tip, .regtest);
    st.now = 7;
    const envs = try slotOf(a, &.{ck.env});
    if (try checks.recheck(a, &st, ms.store(), envs)) |r| {
        std.debug.print("recheck refused: {s}\n", .{r.reason});
        return error.Refused;
    }
    if (try checks.registered(a, &st, ms.store(), try regArg(a, query, ck.pkg))) |r| {
        std.debug.print("registered refused: {s}\n", .{r.reason});
        return error.Refused;
    }
    const got = try checks.recordStage(a, &st, envs);
    const subjects = try a.alloc([32]u8, got.len);
    for (got, subjects) |g, *t| t.* = g.txid;
    const f = try shape.recordFacts(a, &st, "chain", subjects, ix.reader());
    const s1 = try st.save();
    const rev = try shape.watchEvents(a, &st, "chain", s1, st.map("headers").root, f.told);
    for (f.raised) |x| try ix.latest.put(x.getText("event").?, x);
    var st2 = try c.state.State.load(a, ms.store(), s1, .regtest);
    const w = (try checks.watcherOf(a, query)).ok;
    const reg = try checks.register(a, &st2, ms.store(), ck.env, w.id);
    const s2 = try st2.save();
    const ev = try shape.watchEvent(a, &st2, "chain", w.id, s2, st2.map("headers").root, reg.new);
    return .{ .got = got, .raised = f.raised, .record_events = rev, .reg = reg, .reg_event = ev, .state = s2 };
}

/// A watch event's change for `txid` at index `i`: its txid, tx CID and status.
fn expectChange(ev: Value, i: usize, txid: [32]u8, status: []const u8) !Value {
    const ch = ev.getArray("changes").?[i];
    try std.testing.expectEqualStrings(&c.header.toHex(txid), ch.getText("txid").?);
    try std.testing.expectEqualSlices(u8, &c.store.hashCid(.tx, txid), ch.getCid("tx").?);
    try std.testing.expectEqualStrings(status, ch.getText("status").?);
    return ch;
}

/// The event for watcher `id` among `evs` (at most one), or null.
fn eventFor(evs: []const Value, id: []const u8) !?Value {
    var found: ?Value = null;
    for (evs) |e| {
        const name = e.getText("event").?;
        if (!std.mem.eql(u8, name["chain/watch/".len..], id)) continue;
        try std.testing.expect(found == null);
        found = e;
    }
    return found;
}

/// F (the funding, mined at 1), t1 spends F, t2 spends t1; the BEEF {F, t1, t2} (Atomic for t2), checked
/// by chain.beef against the chain state at 1.
const World = struct { n: Net, t1: Tx, t2: Tx, beef: []const u8, ck: Checked };

fn world(a: std.mem.Allocator) !World {
    const n = try net(a);
    const t1 = try spendSats(a, &n.fund.tx, 9_000, false);
    const t2 = try spendSats(a, &t1.tx, 8_000, false);
    const beef = try beefOver(a, n.fund, null, 0, &.{ t1, t2 });
    return .{ .n = n, .t1 = t1, .t2 = t2, .beef = beef, .ck = try checkedOf(a, n.ms, n.state, beef) };
}

test "step 1 node: register one BEEF (F mined, t1, t2) for W — proven once, recorded once, broadcasts for t1 and t2, watch rows for all three, ONE event to W listing them parents first with their statuses, its blocks, the node state and headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const calls0 = c.spv.calls;
    var w = try world(a);
    defer w.n.ms.deinit();
    try std.testing.expectEqual(calls0 + 1, c.spv.calls);
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    const k = try commitReg(a, w.n.ms, w.n.state, w.ck, W_QUERY, &ix);
    try std.testing.expectEqual(calls0 + 1, c.spv.calls); // recorded without proving again
    try std.testing.expectEqual(@as(usize, 1), k.got.len);
    try std.testing.expectEqual(@as(usize, 2), k.got[0].registered.len); // the broadcasts
    try std.testing.expectEqualSlices(u8, &w.t1.txid, &k.got[0].registered[0]);
    try std.testing.expectEqualSlices(u8, &w.t2.txid, &k.got[0].registered[1]);
    try std.testing.expectEqual(@as(usize, 0), k.record_events.len); // nobody watched before
    try std.testing.expectEqual(@as(usize, 3), k.reg.txids.len);
    try std.testing.expectEqual(@as(usize, 3), k.reg.new.len);
    var st = try c.state.State.load(a, w.n.ms.store(), k.state, .regtest);
    for ([_][32]u8{ w.n.fund.txid, w.t1.txid, w.t2.txid }) |t| try std.testing.expect(try st.watches(t, W_ID));
    const ev = k.reg_event.?;
    try std.testing.expectEqualStrings("chain/watch/ov/overlay/chain", ev.getText("event").?);
    try std.testing.expectEqualStrings("ov", ev.getText("watcher").?);
    try std.testing.expectEqualStrings("overlay/chain", ev.getText("callback").?);
    try std.testing.expectEqualSlices(u8, k.state, ev.getCid("node").?);
    try std.testing.expectEqualSlices(u8, st.map("headers").root.?, ev.getCid("headers").?);
    try std.testing.expect(ev.get("kind") == null and ev.get("app") == null); // the kernel's to set
    try std.testing.expectEqual(@as(usize, 3), ev.getArray("changes").?.len);
    const f = try expectChange(ev, 0, w.n.fund.txid, "mined");
    try std.testing.expectEqual(@as(?u64, 1), f.getUint("height"));
    try std.testing.expectEqualStrings(&c.header.toHex(c.header.hash(&w.n.h1)), f.getText("block").?);
    try std.testing.expectEqual(@as(?u64, 0), f.getUint("offset"));
    const p1 = try expectChange(ev, 1, w.t1.txid, "pending");
    try std.testing.expect(p1.get("height") == null and p1.get("block") == null and p1.get("offset") == null);
    _ = try expectChange(ev, 2, w.t2.txid, "pending");
    const blocks = ev.getArray("blocks").?;
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    for (ev.getArray("changes").?, blocks) |ch, b| try std.testing.expectEqualSlices(u8, ch.getCid("tx").?, b.cid);
    for (blocks) |b| try std.testing.expect(w.n.ms.store().tryGet(a, b.cid) != null); // in the node's store
}

test "step 1 node: the claim lost — t2' spending t1's output, checked before t2 was recorded, refused 409 ERR_SPENT at the tip (naming t2); nothing written, no rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try world(a);
    defer w.n.ms.deinit();
    const t2b = try spendSats(a, &w.t1.tx, 7_000, false);
    const ckb = try checkedOf(a, w.n.ms, w.n.state, try beefOver(a, w.n.fund, null, 0, &.{ w.t1, t2b }));
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    const k = try commitReg(a, w.n.ms, w.n.state, w.ck, W_QUERY, &ix);
    var st = try c.state.State.load(a, w.n.ms.store(), k.state, .regtest);
    const r = (try checks.recheck(a, &st, w.n.ms.store(), try slotOf(a, &.{ckb.env}))).?;
    try std.testing.expectEqual(@as(u16, 409), r.status);
    try std.testing.expectEqualStrings("ERR_SPENT", r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.reason, &c.header.toHex(w.t2.txid)) != null);
    try std.testing.expect(!(try st.holds(t2b.txid)));
    try std.testing.expect(!(try st.watches(t2b.txid, W2_ID)));
    try std.testing.expectEqualStrings(k.state, try st.save());
}

test "step 1 node: the claim's sources (ruled 2026-12-01) — a parent read from held state, rejected between check and commit: 409 ERR_HELD; the same when the BEEF carries a copy of it; a parent the BEEF proves is not affected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try world(a);
    defer w.n.ms.deinit();
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    const k = try commitReg(a, w.n.ms, w.n.state, w.ck, W_QUERY, &ix);
    const t3 = try spendSats(a, &w.t2.tx, 7_000, false);
    // t3 alone (t2 read from held state) and t3 with a copy of its ancestry: both pass the check.
    const alone = try checkedOf(a, w.n.ms, k.state, try beefWith(a, w.n.fund, t3, false));
    const carried = try checkedOf(a, w.n.ms, k.state, try beefOver(a, w.n.fund, null, 0, &.{ w.t1, w.t2, t3 }));
    var live = try c.state.State.load(a, w.n.ms.store(), k.state, .regtest);
    try std.testing.expect((try checks.recheck(a, &live, w.n.ms.store(), try slotOf(a, &.{alone.env}))) == null);
    try std.testing.expect((try checks.recheck(a, &live, w.n.ms.store(), try slotOf(a, &.{carried.env}))) == null);
    // t2 rejected before the commit.
    var st = try c.state.State.load(a, w.n.ms.store(), k.state, .regtest);
    _ = try st.applyStatus(w.t2.txid, "REJECTED", null);
    for ([_]Checked{ alone, carried }) |ck| {
        const r = (try checks.recheck(a, &st, w.n.ms.store(), try slotOf(a, &.{ck.env}))).?;
        try std.testing.expectEqual(@as(u16, 409), r.status);
        try std.testing.expectEqualStrings("ERR_HELD", r.code);
        try std.testing.expect(std.mem.startsWith(u8, r.reason, "NotHeld: " ++ c.header.toHex(w.t2.txid)));
    }
    // t2 proven by the BEEF (mined at 2): its rejection does not refuse t3 — a proof stands on its own.
    var sh = try c.state.State.load(a, w.n.ms.store(), k.state, .regtest);
    _ = try sh.addHeaders(&.{&mine(c.header.hash(&w.n.h1), w.t2.txid, 1_700_001_200)});
    const tip2 = try sh.save();
    const proven = try checkedOf(a, w.n.ms, tip2, try beefOver(a, w.n.fund, w.t2, 2, &.{t3}));
    var st2 = try c.state.State.load(a, w.n.ms.store(), tip2, .regtest);
    _ = try st2.applyStatus(w.t2.txid, "REJECTED", null);
    try std.testing.expect((try checks.recheck(a, &st2, w.n.ms.store(), try slotOf(a, &.{proven.env}))) == null);
}

test "step 1 node: a second watcher W2 for the same BEEF — nothing recorded, no broadcast, W2's rows, ONE event to W2 only; the same registration again 409 ERR_KNOWN, nothing written; the same BEEF with t2's BUMP — let in, W and W2 hear mined, no row added" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try world(a);
    defer w.n.ms.deinit();
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    const k1 = try commitReg(a, w.n.ms, w.n.state, w.ck, W_QUERY, &ix);
    // W2, the same BEEF, checked at the tip.
    const ck2 = try checkedOf(a, w.n.ms, k1.state, w.beef);
    const k2 = try commitReg(a, w.n.ms, k1.state, ck2, W2_QUERY, &ix);
    try std.testing.expectEqual(@as(usize, 0), k2.got[0].registered.len);
    try std.testing.expectEqual(@as(usize, 1), k2.raised.len); // the subject restated (a fact, as before)
    try expectFact(k2.raised[0], w.t2.txid, "pending", null);
    try std.testing.expectEqual(@as(usize, 0), k2.record_events.len); // it changed nothing: W hears nothing
    try std.testing.expectEqual(@as(usize, 3), k2.reg.new.len);
    const e2 = k2.reg_event.?;
    try std.testing.expectEqualStrings("chain/watch/ov2/overlay/chain", e2.getText("event").?);
    _ = try expectChange(e2, 0, w.n.fund.txid, "mined");
    _ = try expectChange(e2, 1, w.t1.txid, "pending");
    _ = try expectChange(e2, 2, w.t2.txid, "pending");

    // W again: ERR_KNOWN at the row's recheck (the claim passes); nothing written.
    const ck3 = try checkedOf(a, w.n.ms, k2.state, w.beef);
    var st = try c.state.State.load(a, w.n.ms.store(), k2.state, .regtest);
    try std.testing.expect((try checks.recheck(a, &st, w.n.ms.store(), try slotOf(a, &.{ck3.env}))) == null);
    const known = (try checks.registered(a, &st, w.n.ms.store(), try regArg(a, W_QUERY, ck3.pkg))).?;
    try std.testing.expectEqual(@as(u16, 409), known.status);
    try std.testing.expectEqualStrings("ERR_KNOWN", known.code);
    try std.testing.expectEqualStrings(k2.state, try st.save());

    // The same BEEF with t2's BUMP (a header at 2): it proves what the node holds unproven — let in.
    var sh = try c.state.State.load(a, w.n.ms.store(), k2.state, .regtest);
    const h2 = mine(c.header.hash(&w.n.h1), w.t2.txid, 1_700_001_200);
    _ = try sh.addHeaders(&.{&h2});
    const tip = try sh.save();
    const bumps = try a.dupe(c.bsvz.spv.MerklePath, &.{ try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 1, w.n.fund.txid)), try c.bsvz.spv.MerklePath.parse(a, try soloPath(a, 2, w.t2.txid)) });
    const proved = try c.beef.serialize(a, .{ .version = c.beef.V2, .atomic = w.t2.txid, .bumps = bumps, .entries = try a.dupe(c.beef.Entry, &.{
        .{ .txid = w.n.fund.txid, .format = .raw_with_bump, .bump = 0, .raw = w.n.fund.raw, .tx = w.n.fund.tx },
        .{ .txid = w.t1.txid, .format = .raw, .raw = w.t1.raw, .tx = w.t1.tx },
        .{ .txid = w.t2.txid, .format = .raw_with_bump, .bump = 1, .raw = w.t2.raw, .tx = w.t2.tx },
    }) });
    const ck4 = try checkedOf(a, w.n.ms, tip, proved);
    const k4 = try commitReg(a, w.n.ms, tip, ck4, W_QUERY, &ix);
    try std.testing.expectEqual(@as(usize, 0), k4.reg.new.len);
    try std.testing.expect(k4.reg_event == null);
    try std.testing.expectEqual(@as(usize, 2), k4.record_events.len); // W and W2 watch t2
    for ([_][]const u8{ W_ID, W2_ID }) |id| {
        const e = (try eventFor(k4.record_events, id)).?;
        try std.testing.expectEqual(@as(usize, 1), e.getArray("changes").?.len);
        const m = try expectChange(e, 0, w.t2.txid, "mined");
        try std.testing.expectEqual(@as(?u64, 2), m.getUint("height"));
        try std.testing.expectEqualStrings(&c.header.toHex(c.header.hash(&h2)), m.getText("block").?);
        try std.testing.expectEqual(@as(?u64, 0), m.getUint("offset"));
    }
}

test "step 1 node: the subscription steps tell the watchers — a proof (W hears mined, a watcher of another transaction nothing), a reorg (seen, reorged), a rejection and its input-rejected cascade (each transaction's own watchers)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = try world(a);
    defer w.n.ms.deinit();
    var ix = Index{ .latest = std.StringHashMap(Value).init(a) };
    const k = try commitReg(a, w.n.ms, w.n.state, w.ck, W_QUERY, &ix);
    // V watches t1 alone (its own registration of t1's BEEF).
    const ckv = try checkedOf(a, w.n.ms, k.state, try beefOver(a, w.n.fund, null, 0, &.{w.t1}));
    const kv = try commitReg(a, w.n.ms, k.state, ckv, "?watcher=v&callback=c", &ix);
    try std.testing.expectEqual(@as(usize, 2), kv.reg.new.len); // F, t1

    // The cascade: t1 rejected (the /chain/rejected step), then t1's fact steps `parents`.
    var sr = try c.state.State.load(a, w.n.ms.store(), kv.state, .regtest);
    _ = try sr.applyStatus(w.t1.txid, "REJECTED", null);
    const fr = try shape.statusEvents(a, &sr, "chain", null);
    const s_r = try sr.save();
    const er = try shape.watchEvents(a, &sr, "chain", s_r, sr.map("headers").root, fr);
    try std.testing.expectEqual(@as(usize, 2), er.len); // W and V watch t1
    for ([_][]const u8{ W_ID, "v/c" }) |id| _ = try expectChange((try eventFor(er, id)).?, 0, w.t1.txid, "rejected");
    var sp = try c.state.State.load(a, w.n.ms.store(), s_r, .regtest);
    const fp = try shape.parentFacts(a, &sp, "chain", w.t1.txid);
    const ep = try shape.watchEvents(a, &sp, "chain", try sp.save(), sp.map("headers").root, fp);
    try std.testing.expectEqual(@as(usize, 1), ep.len); // t2's watcher only
    const c2 = try expectChange((try eventFor(ep, W_ID)).?, 0, w.t2.txid, "rejected");
    try std.testing.expectEqualStrings("input-rejected", c2.getText("reason").?);
    try std.testing.expectEqualStrings(&c.header.toHex(w.t1.txid), c2.getText("by").?);

    // A proof of t2 at 2 (the merkle step, then t2's `proof` step): W hears mined; V (t1, F) nothing.
    var sm = try c.state.State.load(a, w.n.ms.store(), k.state, .regtest);
    const h2 = mine(c.header.hash(&w.n.h1), w.t2.txid, 1_700_001_200);
    _ = try sm.addHeaders(&.{&h2});
    _ = try sm.applyStatus(w.t2.txid, "MINED", try soloPath(a, 2, w.t2.txid));
    const s_m = try sm.save();
    var sq = try c.state.State.load(a, w.n.ms.store(), s_m, .regtest);
    const fq = try shape.provenFacts(a, &sq, "chain", w.t2.txid, ix.reader());
    const eq = try shape.watchEvents(a, &sq, "chain", try sq.save(), sq.map("headers").root, fq);
    try std.testing.expectEqual(@as(usize, 1), eq.len);
    const m = try expectChange((try eventFor(eq, W_ID)).?, 0, w.t2.txid, "mined");
    try std.testing.expectEqual(@as(?u64, 2), m.getUint("height"));
    for (fq) |f| try ix.latest.put(f.getText("event").?, f);

    // A reorg: block 2 replaced — t2's block step: seen, reorged, to W.
    const s_q = try sq.save();
    var so = try c.state.State.load(a, w.n.ms.store(), s_q, .regtest);
    const alt2 = mine(c.header.hash(&w.n.h1), .{3} ** 32, 1_700_001_201);
    const alt3 = mine(c.header.hash(&alt2), .{4} ** 32, 1_700_001_202);
    _ = try so.addHeaders(&.{ &alt2, &alt3 });
    const fo = try shape.blockFacts(a, &so, "chain", c.header.hash(&h2), 2, ix.reader());
    const s_o = try so.save();
    const eo = try shape.watchEvents(a, &so, "chain", s_o, so.map("headers").root, fo);
    const seen = try expectChange((try eventFor(eo, W_ID)).?, 0, w.t2.txid, "seen");
    try std.testing.expectEqualStrings("reorged", seen.getText("reason").?);
    try std.testing.expectEqualSlices(u8, s_o, (try eventFor(eo, W_ID)).?.getCid("node").?);
    try std.testing.expectEqualSlices(u8, so.map("headers").root.?, (try eventFor(eo, W_ID)).?.getCid("headers").?);
    try std.testing.expect((try eventFor(eo, "v/c")) == null);
}

test "step 1 node: one fan-out — ONE event per watcher, its changes in raise order (a transaction twice when raised twice), its blocks once each; watchers in the order they first appear" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ms = c.store.MemStore.init(std.testing.allocator);
    defer ms.deinit();
    var st = try c.state.State.load(a, ms.store(), null, .regtest);
    const t1: [32]u8 = .{1} ** 32;
    const t2: [32]u8 = .{2} ** 32;
    const t9: [32]u8 = .{9} ** 32;
    _ = try st.addWatchTx(t2, "z/cb");
    _ = try st.addWatchTx(t1, "a/cb");
    _ = try st.addWatchTx(t1, "z/cb");
    const facts = [_]Value{
        try shape.statusEvent(a, "chain", t2, "pending", null, null, null),
        try shape.statusEvent(a, "chain", t9, "pending", null, null, null), // watched by no one
        try shape.statusEvent(a, "chain", t1, "pending", null, null, null),
        try shape.statusEvent(a, "chain", t2, "rejected", null, "REJECTED", null),
        .{ .map = try a.dupe(cbor.Entry, &.{.{ .key = "event", .value = .{ .text = try shape.outputName(a, "chain", t1, 0) } }}) }, // not a status fact
    };
    const node = try st.save();
    const evs = try shape.watchEvents(a, &st, "chain", node, null, &facts);
    try std.testing.expectEqual(@as(usize, 2), evs.len);
    try std.testing.expectEqualStrings("chain/watch/z/cb", evs[0].getText("event").?); // first to appear
    try std.testing.expectEqualStrings("chain/watch/a/cb", evs[1].getText("event").?);
    try std.testing.expectEqual(@as(usize, 3), evs[0].getArray("changes").?.len);
    _ = try expectChange(evs[0], 0, t2, "pending");
    _ = try expectChange(evs[0], 1, t1, "pending");
    try std.testing.expectEqualStrings("REJECTED", (try expectChange(evs[0], 2, t2, "rejected")).getText("reason").?);
    const b0 = evs[0].getArray("blocks").?;
    try std.testing.expectEqual(@as(usize, 2), b0.len);
    try std.testing.expectEqualSlices(u8, &c.store.hashCid(.tx, t2), b0[0].cid);
    try std.testing.expectEqualSlices(u8, &c.store.hashCid(.tx, t1), b0[1].cid);
    try std.testing.expectEqual(@as(usize, 1), evs[1].getArray("changes").?.len);
    try std.testing.expect(evs[1].get("headers").? == .null);
    try std.testing.expectEqualStrings("a", evs[1].getText("watcher").?);
    try std.testing.expectEqualStrings("cb", evs[1].getText("callback").?);
    try std.testing.expectEqual(@as(usize, 0), (try shape.watchEvents(a, &st, "chain", node, null, &.{})).len);
}

test "step 1 node: the watcher a register query names — decoded, split at the first '/'; missing or malformed: 400 ERR_WATCHER from the row's recheck" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = (try checks.watcherOf(a, W_QUERY)).ok;
    try std.testing.expectEqualStrings("ov", ok.handle);
    try std.testing.expectEqualStrings("overlay/chain", ok.callback);
    try std.testing.expectEqualStrings(W_ID, ok.id);
    try std.testing.expectEqualStrings(W2_ID, (try checks.watcherOf(a, W2_QUERY)).ok.id);
    try std.testing.expectEqualStrings("abc_0/x", (try checks.watcherOf(a, "callback=x&watcher=abc_0")).ok.id);
    var w = try world(a);
    defer w.n.ms.deinit();
    var st = try c.state.State.load(a, w.n.ms.store(), w.n.state, .regtest);
    for ([_][]const u8{ "", "?callback=overlay/chain", "?watcher=ov", "?watcher=&callback=x", "?watcher=a%2Fb&callback=x", "?watcher=a+b&callback=x", "?watcher=ov&callback=overlay//chain", "?watcher=ov&callback=", "?watcher=ov&callback=%2Fx" }) |q| {
        try std.testing.expect(try checks.watcherOf(a, q) == .bad);
        const r = (try checks.registered(a, &st, w.n.ms.store(), try regArg(a, q, w.ck.pkg))).?;
        try std.testing.expectEqual(@as(u16, 400), r.status);
        try std.testing.expectEqualStrings("ERR_WATCHER", r.code);
    }
}

test "step 1 node: the register row — exactly as the contract (A4 (a))" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("etc/app.json"), .{});
    var found: usize = 0;
    for (m.object.get("routes").?.array.items) |r| {
        const o = r.object;
        if (!std.mem.eql(u8, o.get("handler").?.string, "chain.register")) continue;
        found += 1;
        try std.testing.expectEqual(@as(usize, 7), o.count());
        try std.testing.expectEqualStrings("request", o.get("kind").?.string);
        try std.testing.expectEqualStrings("/chain/register", o.get("path").?.string);
        try std.testing.expectEqualStrings("anyone", o.get("role").?.string);
        try std.testing.expectEqualStrings("chain", o.get("service").?.string);
        try std.testing.expectEqual(@as(usize, 1), o.get("checks").?.array.items.len);
        try std.testing.expectEqualStrings("chain.beef", o.get("checks").?.array.items[0].string);
        try std.testing.expectEqualStrings("chain.registered", o.get("recheck").?.string);
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}
