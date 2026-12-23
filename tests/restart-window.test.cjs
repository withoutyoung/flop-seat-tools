#!/usr/bin/env node
// Tests of restart-window.cjs without a network. Usage: node tests/restart-window.test.cjs
// Part 1 calls the decision with made-up chain values. Part 2 runs the reading code against a fake API and
// breaks one read at a time: whatever is missing, the answer must never be OK.
"use strict";
const { spawn, spawnSync } = require("node:child_process");
const net = require("node:net");
const path = require("node:path");
const { SPEC, STORAGE, decide, evaluate, hider } = require("../restart-window.cjs");

let pass = 0, fail = 0;
function check(text, ok, detail = "") {
  if (ok) pass++; else { fail++; console.log(`  FAIL ${text} ${detail}`); }
}
// check() in the tool turns every error except Fatal into UNKNOWN.
const kind = (e) => (e.constructor.name === "Fatal" ? "error" : "UNKNOWN");
const verdict = (f) => { try { const r = decide(f); return { v: r.verdict, r, why: r.reasons.join("; ") }; } catch (e) { return { v: kind(e), why: e.message }; } };

// Block 1,000,100: session 1111, 699 blocks left; producer epoch 200, 2,999 slots left; payout at 1,036,800.
const SEAT = "seat";
const facts = (over = {}) => ({
  address: SEAT, need: 300, runtime: `${SPEC}/1`, head: 1000100, age: 0, finalized: 1000096, blockSeconds: 1.3,
  active: ["a", "b", "c", SEAT], sessionBlocks: 900, committee: ["a", "b"], committeeSlots: ["a", "b"], previousCommittee: null,
  epochSlots: 3600, slotSeconds: 1, epoch: 200, genesisSlot: 5000, slot: 5000 + 200 * 3600 + 600,
  randomness: new Uint8Array(32), producers: ["a", "c"], nextProducers: ["b", "c"],
  payoutPeriod: 86400, lastPayout: 950400, jailAfter: 300, minJail: 3600, minShare: 500000, banDraws: 2, ...over,
});
const expect = (text, over, v, why = "") => {
  const got = verdict(facts(over));
  check(text, got.v === v && got.why.includes(why), `got ${got.v}: ${got.why}`);
};

console.log("decision");
expect("nothing scheduled", {}, "OK");
check("window ends with the session", verdict(facts()).r.windowBlocks === 699);
expect("on the committee", { committee: ["a", SEAT], committeeSlots: ["a", SEAT] }, "WAIT", "on the finality committee");
expect("on the committee without a session key", { committee: ["a", SEAT], committeeSlots: ["a"] }, "WAIT", "on the finality committee");
expect("producing now", { producers: ["a", SEAT] }, "WAIT", "block producer in this epoch (chain setting");
expect("producing now, settings not read", { producers: ["a", SEAT], minShare: null, banDraws: null }, "WAIT", "block producer in this epoch");
expect("producing next, far away", { nextProducers: [SEAT] }, "OK");
expect("producing next, close", { nextProducers: [SEAT], slot: 5000 + 201 * 3600 - 400 }, "WAIT", "becomes a block producer");
expect("300 blocks left in the session", { head: 1000499, finalized: 1000495 }, "OK");
expect("299 blocks left in the session", { head: 1000500, finalized: 1000496 }, "WAIT", "only 299 blocks left");
expect("a larger --need", { need: 800 }, "WAIT", "only 699 blocks left");
expect("finality 60 behind", { finalized: 1000040 }, "OK");
expect("finality 61 behind", { finalized: 1000039 }, "WAIT", "61 blocks behind");
const early = { head: 999905, finalized: 999890 }; // the session began at 999,900
expect("previous committee pending", { ...early, previousCommittee: ["a", SEAT] }, "WAIT", "previous session");
expect("previous committee pending, seat not on it", { ...early, previousCommittee: ["a"] }, "OK");
expect("previous committee pending, list not read", { ...early, previousCommittee: null }, "UNKNOWN", "previous finality committee");
const beforePayout = (blocks) => ({ head: 1036800 - blocks, finalized: 1036800 - blocks });
expect("payout exactly --need plus the jail term away", { ...beforePayout(4000), minJail: 3700 }, "OK");
expect("payout one block closer", { ...beforePayout(3999), minJail: 3700 }, "WAIT", "reward payout is 3999 blocks away");
expect("payout close, last payout not read", { ...beforePayout(1500), lastPayout: null }, "UNKNOWN", "lastPayout");
expect("last payout not at a multiple of the period", { lastPayout: 950401 }, "UNKNOWN", "not at the expected block");
expect("last payout one period old", { lastPayout: 864000 }, "UNKNOWN", "not at the expected block");
expect("not an active seat", { address: "x" }, "UNKNOWN", "not an active validator seat");
expect("slot outside the epoch", { slot: 5000 + 201 * 3600 }, "UNKNOWN", "does not match the current slot");
expect("finalized ahead of the latest block", { finalized: 1000101 }, "UNKNOWN", "ahead");
expect("blocks so slow that an unknown epoch is in reach", { blockSeconds: 13 }, "UNKNOWN", "too slow");

expect("a signing slot for a seat that is not a member", { committeeSlots: ["a", "b", SEAT] }, "UNKNOWN", "signing slots");
expect("signing slots in another order", { committeeSlots: ["b", "a"] }, "UNKNOWN", "signing slots");
check("OK comes with a note", /does not override what the FLOP team asks/.test(verdict(facts()).r.note));
check("WAIT has no note", verdict(facts({ producers: [SEAT] })).r.note === undefined);

// The latest block is some seconds old, at 1.3 s per block: 30 s = 24 blocks, 55 s = 43 blocks, all of them gone.
for (const [age, gone] of [[0, 0], [30, 24], [55, 43]]) {
  const left = (blocks) => ({ age, head: 1000799 - blocks, finalized: 1000799 - blocks }); // blocks left in the session
  const r = verdict(facts({ ...left(500) })).r;
  check(`age ${age}: every number of blocks is counted from now`, r.sessionBlocksLeft === 500 - gone && r.windowBlocks === 500 - gone
    && r.payoutIn === 1036800 - 1000299 - gone && r.producerBlocksLeft === Math.floor(2999 / 1.3) - gone && r.blockAge === age, JSON.stringify(r));
  expect(`age ${age}: session, last OK`, left(300 + gone), "OK");
  expect(`age ${age}: session, first WAIT`, left(299 + gone), "WAIT", "only 299 blocks left");
  const jail = (blocks) => ({ ...beforePayout(blocks), age, minJail: 3700 });
  expect(`age ${age}: payout, last OK`, jail(4000 + gone), "OK");
  expect(`age ${age}: payout, first WAIT`, jail(3999 + gone), "WAIT", "reward payout is 3999 blocks away");
  // The next epoch must be 500 estimated blocks away, because only 60% of them count.
  const slot = (slotsLeft) => ({ age, nextProducers: [SEAT], slot: 5000 + 201 * 3600 - 1 - slotsLeft });
  expect(`age ${age}: producing next, last OK`, slot(Math.ceil((500 + gone) * 1.3)), "OK");
  expect(`age ${age}: producing next, first WAIT`, slot(Math.ceil((500 + gone) * 1.3) - 1), "WAIT", "becomes a block producer in roughly 299 to 499");
}
expect("300 blocks left, but the block is 55 s old", { head: 1000499, finalized: 1000499, age: 55 }, "WAIT", "only 257 blocks left");
expect("the session has probably ended already", { head: 1000790, finalized: 1000790, age: 55 }, "WAIT", "only 0 blocks left");
expect("an old block and an unknown epoch in reach", { blockSeconds: 11.9, age: 40 }, "UNKNOWN", "too slow");
expect("a block over a minute old", { age: 61 }, "UNKNOWN", "age of the latest block");

const cosmetic = new Set(["minShare", "banDraws", "runtime"]); // only quoted in the text
for (const name of Object.keys(facts())) {
  if (cosmetic.has(name) || name === "previousCommittee") continue; // previousCommittee: see above
  for (const bad of [undefined, null, NaN, "", [], {}, -1, "12"]) {
    const got = verdict(facts({ [name]: bad }));
    check(`${name} = ${JSON.stringify(bad) ?? bad} is UNKNOWN`, got.v === "UNKNOWN", `got ${got.v}: ${got.why}`);
  }
}

// ---- part 2: a fake API ----
const num = (n) => ({ toNumber: () => { if (!Number.isSafeInteger(n)) throw new Error("bad number"); return n; }, toString: () => String(n) });
const some = (v) => ({ isSome: v !== null, unwrap: () => v });
const text = (s) => ({ toString: () => s, toHex: () => s });

// A finality proof as parseProof reads it: every slot unsigned.
function proofBytes(session, height, slots) {
  const u = new Uint8Array(77 + slots), view = new DataView(u.buffer);
  view.setBigUint64(0, BigInt(session), true); view.setUint32(8, height, true); u[76] = slots << 2;
  return `0x${Buffer.from(u).toString("hex")}`;
}

// f: the facts to serve. broken: { index, how } makes the index-th read fail. Every read is logged in calls.
function fakeApi(f, broken = {}) {
  const calls = [];
  const io = (name, value, empty) => { // how: "throw", "null" or "empty" (the default value of missing storage)
    const i = calls.push(name) - 1;
    if (i !== broken.index) return value;
    if (broken.how === "throw") throw new Error(`simulated RPC error in ${name}`);
    return broken.how === "null" ? null : empty;
  };
  const answer = async (name, value, empty) => io(name, value, empty);
  const heightOf = (hash) => Number.parseInt(hash, 16);
  const pairs = (accounts) => accounts.map((a) => [text(a), text(`key-${a}`)]);
  const authorities = (accounts) => accounts.map((a) => [text(`key-${a}`), num(1)]);
  const at = async (hash) => {
    const height = heightOf(hash);
    const members = (height < Math.floor(f.head / f.sessionBlocks) * f.sessionBlocks ? f.previousCommittee : f.committee) ?? [];
    const values = {
      "timestamp.now": [num(Math.round(Date.now() - (f.head - height) * f.blockSeconds * 1000)), num(0)],
      "validators.activeValidators": [f.active.map(text), []],
      "aleph.currentCommittee": [members.map(text), []],
      "aleph.lastFinalized": [some([num(f.finalized), text("0x")]), some(null)],
      "producerCommittee.producerCommittee": [some({ current: pairs(f.producers), next: pairs(f.nextProducers) }), some(null)],
      "producerCommittee.minProductionPermill": [num(500000), num(0)], "producerCommittee.banSessions": [num(2), num(0)],
      "babe.authorities": [authorities(f.producers), []], "babe.nextAuthorities": [authorities(f.nextProducers), []],
      "babe.genesisSlot": [num(f.genesisSlot), num(0)], "babe.currentSlot": [num(f.slot), num(0)], "babe.epochIndex": [num(f.epoch), num(0)],
      "babe.randomness": [{ toU8a: () => f.randomness }, { toU8a: () => new Uint8Array(0) }],
      "blockRewards.lastDistributionBlock": [num(f.lastPayout), num(0)],
    };
    const query = {}, consts = {};
    for (const name of new Set([...Object.keys(STORAGE), ...Object.keys(values)])) {
      const [pallet, item] = name.split(".");
      const entry = () => answer(name, ...values[name]);
      entry.creator = { meta: { type: { isPlain: true, asPlain: name } } };
      entry.multi = (all) => answer(name, all.map((a) => some(f.committeeSlots.includes(String(a)) || members !== f.committee ? a : null)), all.map(() => some(null)));
      (query[pallet] ??= {})[item] = entry;
    }
    for (const [name, value] of Object.entries({ "aleph.epochBlocks": f.sessionBlocks, "babe.epochDuration": f.epochSlots, "babe.expectedBlockTime": f.slotSeconds * 1000,
      "blockRewards.distributionPeriodBlocks": f.payoutPeriod, "validators.jailDowntimeBlocks": f.jailAfter, "validators.minJailBlocks": f.minJail })) {
      const [pallet, item] = name.split(".");
      Object.defineProperty(consts[pallet] ??= {}, item, { get: () => io(name, num(value), num(0)) });
    }
    const getTypeDef = (name) => ({ type: io(`type of ${name}`, STORAGE[name], "u8") });
    return io("state", { query, consts, registry: { lookup: { getTypeDef }, runtimeVersion: { specVersion: 1 } } }, {});
  };
  const hash = (n) => ({ isEmpty: false, toHex: () => `0x${n.toString(16)}`, n });
  const header = (n) => ({ number: num(n) });
  return { calls, at, runtimeVersion: { specVersion: 1 },
    createType: (_, raw) => raw.map(text),
    rpc: {
      system: { health: () => answer("health", { isSyncing: { isFalse: !(f.syncing > 0 && f.syncing--) } }, { isSyncing: { isFalse: false } }) },
      state: { call: (_m, _p, h) => { // the engine's own committee list
        const own = heightOf(h) < Math.floor(f.head / f.sessionBlocks) * f.sessionBlocks ? f.previousCommittee : f.committeeSlots;
        return answer("AlephApi_authorities", { toU8a: () => own }, { toU8a: () => [] });
      } },
      chain: {
        getBlockHash: (n) => answer("block hash", hash(n), { isEmpty: true, toHex: () => "0x00" }),
        getFinalizedHead: () => answer("finalized head", hash(f.finalized), hash(0)),
        getHeader: (h) => answer("header", header(h ? h.n : f.head), header(0)),
      } },
    _rpcCore: { provider: { send: (_m, [h]) => {
      const n = heightOf(h), s = Math.floor(n / f.sessionBlocks);
      const slots = (s < Math.floor(f.head / f.sessionBlocks) ? f.previousCommittee : f.committeeSlots).length;
      return answer("chain_getBlock", { justifications: [["FRNK", proofBytes(s, n, slots)]] }, { justifications: [] });
    } } } };
}

async function run(f, broken, o = {}) {
  const api = fakeApi(f, broken);
  try { const r = await evaluate(api, f.address, { syncPause: 1, ...o }); return { v: r.verdict, why: r.reasons.join("; "), api }; } catch (e) { return { v: kind(e), why: e.message, api }; }
}

(async () => {
  console.log("reading, one broken read at a time");
  // A seat that is free now, one whose previous session is not finalized yet, and one just before a payout.
  const payout = facts(beforePayout(1500));
  for (const [name, f, o, normal] of [["free seat", facts(), {}, "OK"], ["session just began", facts({ ...early, previousCommittee: ["a", "b"] }), {}, "OK"],
    ["past block", facts(), { atBlock: 1000100 }, "OK"], ["payout close", payout, {}, "WAIT"]]) {
    const whole = await run(f, {}, o);
    check(`${name}: ${normal} when everything is read`, whole.v === normal, `got ${whole.v}: ${whole.why}`);
    const calls = whole.api.calls;
    for (let index = 0; index < calls.length; index++) for (const how of ["throw", "null", "empty"]) {
      const got = await run(f, { index, how }, o);
      const read = calls[index];
      // Settings quoted in the text only, and a block without a proof (the block before it is used instead).
      const harmless = /minProductionPermill|banSessions/.test(read) || (read === "chain_getBlock" && how !== "throw")
        || (read === "health" && how === "empty") // "syncing" once: it is read again
        || (o.atBlock === undefined && read === "aleph.lastFinalized" && how !== "throw"); // only used with --at
      check(`${name}: read ${index} (${read}) ${how}`, (harmless ? got.v === normal : got.v === "UNKNOWN" || (got.v === "WAIT" && /blocks behind/.test(got.why))), `got ${got.v}: ${got.why}`);
    }
    console.log(`  ${name}: ${calls.length} reads, each broken in 3 ways`);
  }
  for (const [syncing, v] of [[1, "OK"], [2, "OK"], [3, "UNKNOWN"]]) { // how often the node says so before it says no
    const got = await run(facts({ syncing }));
    check(`"syncing" ${syncing} times: ${v}`, got.v === v && (v === "OK" || got.why === "the node is still syncing"), `got ${got.v}: ${got.why}`);
    check(`"syncing" ${syncing} times: number of reads`, got.api.calls.filter((c) => c === "health").length === Math.min(3, syncing + 1));
  }
  const late = facts();
  const now = Date.now;
  const slow = await (async () => { const api = fakeApi(late); const send = api._rpcCore.provider.send;
    api._rpcCore.provider.send = async (...a) => { Date.now = () => now() + 61000; return send(...a); };
    try { return (await evaluate(api, SEAT, {})).verdict; } catch (e) { return `${kind(e)}: ${e.message}`; } finally { Date.now = now; } })();
  check("reads that take over a minute are UNKNOWN", slow.startsWith("UNKNOWN: the latest block is"), slow);

  console.log("command line");
  const ALICE = "5GrwvaEF5zXb26Fz9rcQpDWS57CtERHpNehXCPcNoHGKutQY"; // public development address, not a seat
  const tool = path.join(__dirname, "..", "restart-window.cjs");
  const code = (...args) => spawnSync(process.execPath, [tool, ...args], { encoding: "utf8" });
  for (const args of [[], ["not-an-address"], [ALICE, "--need", "0"], [ALICE, "--rpc", "ws://["], ["--bad"]]) {
    check(`exit code 2 for ${JSON.stringify(args)}`, code(...args).status === 2);
  }
  check("a pasted seed is not echoed", !/c0ffee/.test(JSON.stringify(code(`0x${"c0ffee12".repeat(8)}`))
    .replace(/"spawnargs".*/, "")));

  console.log("a secret in the RPC address");
  for (const [rpc, secrets] of [["ws://h:1/?token=SECRETTOK", ["SECRETTOK"]], ["wss://SECRETTOK@h/", ["SECRETTOK"]], ["wss://me:p%40ssw0rd@h", ["p%40ssw0rd", "p@ssw0rd"]],
    ["wss://h/v2/0123456789abcdefSECRET?x=1", ["0123456789abcdefSECRET"]], ["wss://h/?SECRETTOK", ["SECRETTOK"]]]) {
    const out = hider(rpc)(`a ${rpc} b ${new URL(rpc).href}: 1006 c ${rpc.slice(0, -1)} ${secrets.join(" ")} d`);
    check(`hidden: ${rpc}`, !secrets.some((x) => out.includes(x.slice(0, -1))) && out.includes("//h") && out.endsWith(" d"), out);
  }
  check("an address without a secret stays", hider("wss://testnet.flop.network")("x wss://testnet.flop.network y") === "x wss://testnet.flop.network y");
  // Real connections that fail. The library logs the address by itself, so stdout and stderr are both searched.
  const listen = (server) => new Promise((resolve) => { server.listen(0, "127.0.0.1", () => resolve(server.address().port)); });
  const output = (...args) => new Promise((resolve) => { // ends after 12 s: a dropped connection is tried again for longer
    const child = spawn(process.execPath, [tool, ALICE, ...args]);
    let all = "";
    for (const stream of [child.stdout, child.stderr]) stream.on("data", (d) => { all += d; });
    const timer = setTimeout(() => child.kill(), 12000);
    child.on("close", () => { clearTimeout(timer); resolve(all); });
  });
  const closed = net.createServer(), drop = net.createServer((socket) => socket.destroy());
  const { WebSocketServer } = require("ws"); // comes with @polkadot/api
  const hangUp = new WebSocketServer({ port: 0, host: "127.0.0.1" });
  hangUp.on("connection", (socket) => socket.on("message", () => socket.close()));
  await new Promise((resolve) => { if (hangUp.address()) resolve(); else hangUp.on("listening", resolve); });
  const free = await listen(closed); await new Promise((resolve) => { closed.close(resolve); });
  const ports = { "a closed port": free, "a server that drops the connection": await listen(drop), "a server that hangs up later": hangUp.address().port };
  await Promise.all(Object.entries(ports).flatMap(([name, port]) => [[], ["--json"]].map(async (extra) => {
    const out = await output("--rpc", `ws://127.0.0.1:${port}/?token=SECRETTOK`, ...extra);
    check(`${name} ${extra}: something is printed, without the token`, out.length > 0 && !out.includes("SECRETTOK"), out);
    if (port === hangUp.address().port) check(`${name} ${extra}: the library did log the address`, out.includes(`ws://127.0.0.1:${port}/...`), out);
  })));

  console.log(`\n${pass} passed, ${fail} failed`);
  process.exit(fail ? 1 : 0);
})();
