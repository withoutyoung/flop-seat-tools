#!/usr/bin/env node
// Is now a good moment to restart the node of a FLOP testnet validator seat?
//
// Read-only: needs a seat address, no key, and never builds or sends a transaction. It answers OK only
// when every value it decides with was read and has the expected shape. The committee, the producer lists and
// the payout block must also agree with a second source or rule. Anything else is WAIT (a known reason) or
// UNKNOWN (cannot tell). No failed read may ever lead to OK.
//
// Exit codes: 0 = OK, 10 = WAIT, 20 = UNKNOWN, 2 = error.
"use strict";
const { parseArgs } = require("node:util");
const { ApiPromise, WsProvider } = require("@polkadot/api");
const { hexToU8a, u8aConcat } = require("@polkadot/util");
const { blake2AsU8a, decodeAddress, encodeAddress } = require("@polkadot/util-crypto");

const PUBLIC_RPC = "wss://testnet.flop.network";
const SPEC = "flop-testnet";
const GENESIS = "0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800";
const SS58 = 42;
const NEED = 300; // blocks; the FLOP team's advice for moving an archive validator to a pruned one
const MAX_LAG = 60; // unfinalized blocks; the lag is normally around 0 to 12
const MAX_AGE = 60; // seconds; an older latest block means the node is behind (or the clock is off)
const SYNC_READS = 3; // the public RPC sometimes says "syncing" while it is at the latest block
const SYNC_PAUSE = 2500; // ms between those reads
const EPOCH_MARGIN = 0.6; // epochs end by time, not by block count; see epochBlocksSafe
const WATCH_HOURS = 6;
const WATCH_MAX_SLEEP = 300; // seconds
const OK_NOTE = "OK means nothing is scheduled for this seat in that window. It does not override what the FLOP team asks operators to do.";
const EXIT = { OK: 0, WAIT: 10, UNKNOWN: 20 };
const USAGE = `Usage:
  node restart-window.cjs <seat address> [--rpc <ws url>] [--need <blocks>] [--json] [--watch]

--need   blocks you need for the restart, default ${NEED}
--watch  check again until the answer is OK, for at most ${WATCH_HOURS} hours
--rpc    defaults to ${PUBLIC_RPC}
Exit codes: 0 = OK, 10 = WAIT, 20 = UNKNOWN, 2 = error`;

// Storage this tool reads, with the types it was written for (flop-testnet/1014058).
// A different type after a runtime upgrade makes the answer UNKNOWN.
const PRODUCERS = '"Vec<(AccountId32,SpConsensusBabeAppPublic)>"';
const STORAGE = {
  "timestamp.now": "u64",
  "validators.activeValidators": "Vec<AccountId32>",
  "aleph.currentCommittee": "Vec<AccountId32>",
  "aleph.authorityKeys": "[u8;32]",
  "aleph.lastFinalized": "(u32,H256)",
  "producerCommittee.producerCommittee": `{"current":${PRODUCERS},"next":${PRODUCERS}}`,
  "babe.authorities": "Vec<(SpConsensusBabeAppPublic,u64)>",
  "babe.nextAuthorities": "Vec<(SpConsensusBabeAppPublic,u64)>",
  "babe.genesisSlot": "u64",
  "babe.currentSlot": "u64",
  "babe.epochIndex": "u64",
  "babe.randomness": "[u8;32]",
  "blockRewards.lastDistributionBlock": "u32",
};

class Unknown extends Error {} // the answer cannot be determined
class Fatal extends Error {} // wrong input or wrong chain: retrying does not help
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const must = (ok, why) => { if (!ok) throw new Unknown(why); };

function within(promise, seconds, error) {
  let timer;
  const timeout = new Promise((_, reject) => { timer = setTimeout(() => reject(error), seconds * 1000); });
  return Promise.race([promise, timeout]).finally(() => clearTimeout(timer));
}

// Returns a function that takes the secret parts of the RPC address out of a text: user name, password, query and
// long path parts. The library prints the whole address when a connection drops.
function hider(rpc) {
  const u = new URL(rpc);
  const shown = `${u.protocol}//${u.host}${u.href.length > `${u.protocol}//${u.host}/`.length ? "/..." : ""}`;
  const parts = new Set();
  for (const url of [rpc, u.href]) {
    const [, user = "", path, rest = ""] = /^[a-z]+:\/\/(?:([^/?#]*)@)?([^?#]*)(.*)$/is.exec(url);
    const pieces = [user, rest, ...`${user}&${rest}`.split(/[:?#&=]+/), ...path.split("/").slice(1).filter((x) => x.length >= 16)];
    for (const x of pieces.filter((y) => y.length >= 8)) {
      parts.add(x);
      try { parts.add(decodeURIComponent(x)); } catch { /* not percent-encoded */ }
    }
  }
  const longest = [...parts].sort((a, b) => b.length - a.length);
  return (text) => {
    let t = text.replaceAll(rpc, shown).replaceAll(u.href, shown).replace(/wss?:\/\/[^\s"'`]+/gi, shown);
    for (const x of longest) t = t.replaceAll(x, "<redacted>");
    return t;
  };
}

// Everything this process prints goes through hide(), including what the library logs and uncaught errors.
let hide = (text) => text;
function guardOutput(rpc) {
  hide = hider(rpc);
  for (const stream of [process.stdout, process.stderr]) {
    const write = stream.write.bind(stream);
    stream.write = (chunk, ...rest) => write(hide(typeof chunk === "string" ? chunk : Buffer.from(chunk).toString()), ...rest);
  }
}

async function connect(rpc) {
  const provider = new WsProvider(rpc);
  let api;
  try {
    const ready = ApiPromise.create({ provider, noInitWarn: true, throwOnConnect: true })
      .catch(() => { throw new Error("could not connect to the RPC"); });
    api = await within(ready, 45, new Error("could not connect to the RPC within 45 s"));
    const spec = api.runtimeVersion.specName.toString();
    if (spec !== SPEC) throw new Fatal(`refusing to run on runtime "${spec.replace(/[^\w.-]/g, "?").slice(0, 40)}"`);
    if (api.genesisHash.toHex() !== GENESIS) throw new Fatal("this is not the FLOP testnet (different genesis block)");
    return api;
  } catch (e) {
    await provider.disconnect().catch(() => {});
    throw e;
  }
}

// Storage and constants at one block, after checking that every item still has the expected type.
async function open(api, hash) {
  const at = await api.at(hash);
  for (const [name, expected] of Object.entries(STORAGE)) {
    const [pallet, item] = name.split(".");
    const type = at.query[pallet]?.[item]?.creator.meta.type;
    const id = type && (type.isPlain ? type.asPlain : type.asMap.value);
    must(id && at.registry.lookup.getTypeDef(id).type === expected,
      `storage ${name} is missing or has changed; look for a newer version of this tool`);
  }
  return at;
}

function constant(at, pallet, name) {
  const v = Number(at.consts[pallet]?.[name]?.toString());
  must(Number.isSafeInteger(v) && v > 0, `constant ${pallet}.${name} is missing or has changed`);
  return v;
}

// A setting that is only quoted in the text of a WAIT and never decides anything. null if it cannot be read.
async function note(read) {
  try {
    const v = Number((await read())?.toString());
    return Number.isSafeInteger(v) && v > 0 ? v : null;
  } catch { return null; }
}

// Finality proof ("FRNK" justification) stored with a block: session u64, height u32, block hash,
// parent hash, then one optional 64-byte signature per committee slot. null if the block has none.
function parseProof(block) {
  for (const [engine, data] of block?.justifications ?? []) {
    const id = Array.isArray(engine) ? String.fromCharCode(...engine) : engine;
    if (id !== "FRNK" && id !== "0x46524e4b") continue;
    const u = Array.isArray(data) ? Uint8Array.from(data) : hexToU8a(data);
    must(u.length > 78, "the finality proof format has changed");
    const view = new DataView(u.buffer, u.byteOffset, u.length);
    const wide = u[76] & 3; // SCALE compact length: one byte or two
    must(wide < 2, "the finality proof format has changed");
    const slots = wide ? view.getUint16(76, true) >> 2 : u[76] >> 2;
    const signers = [];
    let o = wide ? 78 : 77;
    for (let i = 0; i < slots; i++) {
      must(u[o] === 0 || u[o] === 1, "the finality proof format has changed");
      if (u[o++]) { signers.push(i); o += 64; }
    }
    must(o === u.length, "the finality proof format has changed");
    return { session: Number(view.getBigUint64(0, true)), height: view.getUint32(8, true), slots, signers };
  }
  return null;
}

// The committee of a session, read at the session's first block. Members without a session key there have
// no signing slot; keys that appear later in the session do not change that. The runtime call
// AlephApi.authorities is the list the finality engine itself uses, so the two must agree.
async function committeeAt(api, at, hash) {
  const all = (await at.query.aleph.currentCommittee()).map(String);
  const [keys, raw] = await Promise.all([
    at.query.aleph.authorityKeys.multi(all), api.rpc.state.call("AlephApi_authorities", "0x", hash)]);
  must(keys.length === all.length, "the session keys of the finality committee are incomplete");
  const slots = all.filter((_, i) => keys[i].isSome);
  must(slots.length > 0, "the finality committee is empty");
  const engine = api.createType("Vec<AccountId32>", raw.toU8a(true)).map(String);
  must(engine.join() === slots.join(), "two sources disagree about the finality committee");
  return { all, slots };
}

// Slot owner rule of BABE's secondary slots. A few blocks are won by lottery instead.
function slotOwner(randomness, slot, count) {
  const le = new Uint8Array(8);
  new DataView(le.buffer).setBigUint64(0, BigInt(slot), true);
  let r = 0;
  for (const byte of blake2AsU8a(u8aConcat(randomness, le), 256)) r = (r * 256 + byte) % count;
  return r;
}

const about = (seconds) => seconds < 90 ? `${Math.round(seconds)} s`
  : seconds < 5400 ? `${Math.round(seconds / 60)} min` : `${(seconds / 3600).toFixed(1)} h`;

// Reads everything at one block. Throws if anything the decision needs cannot be read or does not agree.
// atBlock is for checking the logic against past blocks.
async function read(api, address, { need = NEED, atBlock, syncPause = SYNC_PAUSE } = {}) {
  const hashOf = async (n) => {
    const h = await api.rpc.chain.getBlockHash(n);
    must(!h.isEmpty, `block ${n} is not available on this node`);
    return h.toHex();
  };
  const live = atBlock === undefined;
  // The age of the latest block, checked below, is what really catches a node that is behind.
  for (let i = 1; live && !(await api.rpc.system.health()).isSyncing.isFalse; i++) {
    must(i < SYNC_READS, "the node is still syncing");
    await sleep(syncPause);
  }
  // Finalized head first, so that it can never be ahead of the block everything else is read at.
  let finalized = null;
  if (live) {
    const tip = await api.rpc.chain.getFinalizedHead();
    must(tip && !tip.isEmpty, "the finalized head could not be read"); // without a hash, getHeader returns the latest block
    finalized = (await api.rpc.chain.getHeader(tip)).number.toNumber();
  }
  const head = live ? (await api.rpc.chain.getHeader()).number.toNumber() : atBlock;
  const hash = await hashOf(head);
  const at = await open(api, hash);
  const q = at.query;

  const sessionBlocks = constant(at, "aleph", "epochBlocks");
  const epochSlots = constant(at, "babe", "epochDuration");
  const slotSeconds = constant(at, "babe", "expectedBlockTime") / 1000;
  const payoutPeriod = constant(at, "blockRewards", "distributionPeriodBlocks");
  const jailAfter = constant(at, "validators", "jailDowntimeBlocks");
  const minJail = constant(at, "validators", "minJailBlocks");
  if (need >= sessionBlocks) throw new Fatal(`--need must be below the session length (${sessionBlocks} blocks)`);
  must(head > sessionBlocks, "the chain is too short");

  const back = 200; // small enough for nodes that only keep recent state
  const [now, before, active, producerOpt, babeNow, babeNext, genesisSlot, slot, epoch, randomness, onchainFinal, lastPayout,
    minShare, banDraws] = await Promise.all([
    q.timestamp.now(), api.at(await hashOf(head - back)).then((a) => a.query.timestamp.now()),
    q.validators.activeValidators(), q.producerCommittee.producerCommittee(), q.babe.authorities(), q.babe.nextAuthorities(),
    q.babe.genesisSlot(), q.babe.currentSlot(), q.babe.epochIndex(), q.babe.randomness(),
    q.aleph.lastFinalized(), q.blockRewards.lastDistributionBlock(),
    note(() => q.producerCommittee.minProductionPermill()), note(() => q.producerCommittee.banSessions())]);
  const blockSeconds = (now.toNumber() - before.toNumber()) / 1000 / back;
  if (!live) { must(onchainFinal.isSome, "no finalized block recorded"); finalized = onchainFinal.unwrap()[0].toNumber(); }
  // Servers behind one address can be a few blocks apart; more than that is a contradiction.
  must(finalized <= head + 5, "the finalized block is ahead of the latest block");
  finalized = Math.min(finalized, head);

  // Finality committee: fixed for sessionBlocks blocks, session number = block / sessionBlocks.
  const sessionOf = (n) => Math.floor(n / sessionBlocks);
  const session = sessionOf(head);
  const committeeOf = async (s) => {
    const h = await hashOf(s * sessionBlocks);
    return committeeAt(api, await open(api, h), h);
  };
  const [committee, listNow] = await Promise.all([committeeOf(session), q.aleph.currentCommittee()]);
  must(committee.all.join() === listNow.map(String).join(), "the finality committee changed within the session");
  // Compare with the newest finality proof: same session numbering, one slot per keyed member.
  let proof = null, proofBlock = finalized;
  for (; !proof && proofBlock > finalized - 40; proofBlock--) {
    const h = await hashOf(proofBlock);
    proof = parseProof(await api._rpcCore.provider.send("chain_getBlock", [h]));
    if (!proof) continue;
    const seen = sessionOf(proofBlock) === session ? committee : await committeeOf(sessionOf(proofBlock));
    must(proof.height === proofBlock && proof.session === sessionOf(proofBlock) && proof.slots === seen.slots.length,
      "the newest finality proof does not match the committee read from storage");
  }
  must(proof, "no recent finality proof on this node to check the committee against");
  // The previous committee keeps signing until its last block is finalized.
  const oldest = sessionOf(finalized + 1);
  const previousCommittee = oldest < session ? (await committeeOf(oldest)).all : null;

  // Block producers: drawn per epoch of epochSlots slots. The next epoch's list is already on chain.
  must(producerOpt.isSome, "the producer list is not set");
  const producers = producerOpt.unwrap();
  const sameKeys = (list, authorities) => list.length > 0 && list.map((p) => p[1].toHex()).join() === authorities.map((a) => a[0].toHex()).join();
  must(sameKeys(producers.current, babeNow) && sameKeys(producers.next, babeNext), "two sources disagree about the block producers");

  // Last, so that slow reads cannot make an old block look current.
  let age = 0;
  if (live) {
    age = Date.now() / 1000 - now.toNumber() / 1000;
    must(Math.abs(age) <= MAX_AGE, `the latest block is ${Math.round(age)} s old by this machine's clock`);
  }
  return {
    address, need, runtime: `${SPEC}/${at.registry.runtimeVersion?.specVersion ?? api.runtimeVersion.specVersion}`,
    head, age: Math.max(0, age), finalized, blockSeconds, active: active.map(String),
    sessionBlocks, committee: committee.all, committeeSlots: committee.slots, previousCommittee,
    epochSlots, slotSeconds, epoch: epoch.toNumber(), genesisSlot: genesisSlot.toNumber(), slot: slot.toNumber(),
    randomness: randomness.toU8a(), producers: producers.current.map((p) => p[0].toString()), nextProducers: producers.next.map((p) => p[0].toString()),
    payoutPeriod, lastPayout: lastPayout.toNumber(), jailAfter, minJail, minShare, banDraws,
  };
}

// The decision, from what read() returned. It checks every value again, because a missing one would
// otherwise compare as "not a problem": undefined < 300 is false.
function decide(f) {
  const whole = (names, min) => names.forEach((n) => must(Number.isSafeInteger(f[n]) && f[n] >= min, `${n} could not be read`));
  const list = (v, what) => must(Array.isArray(v) && v.length > 0 && [...v].every((a) => typeof a === "string" && a), `${what} could not be read`);
  whole(["need", "head", "sessionBlocks", "epochSlots", "slot", "payoutPeriod", "jailAfter", "minJail"], 1);
  whole(["finalized", "epoch", "genesisSlot", "lastPayout"], 0);
  must(typeof f.slotSeconds === "number" && f.slotSeconds > 0 && f.slotSeconds < 60, "slotSeconds could not be read");
  must(typeof f.blockSeconds === "number" && f.blockSeconds > 0 && f.blockSeconds < 60, "cannot estimate the block time");
  must(typeof f.age === "number" && f.age >= 0 && f.age <= MAX_AGE, "the age of the latest block could not be read");
  must(typeof f.address === "string" && f.address, "no seat address");
  must(f.finalized <= f.head, "the finalized block is ahead of the latest block");
  list(f.active, "the active set");
  list(f.committee, "the finality committee");
  list(f.committeeSlots, "the finality committee");
  must(f.committee.filter((a) => f.committeeSlots.includes(a)).join() === f.committeeSlots.join(),
    "the signing slots do not match the members of the finality committee");
  list(f.producers, "the producer list");
  list(f.nextProducers, "the next producer list");
  must(f.randomness instanceof Uint8Array && f.randomness.length === 32, "the producer randomness could not be read");
  const { address, need, head, age, blockSeconds, sessionBlocks, epochSlots, slotSeconds, jailAfter, minJail } = f;
  must(f.active.includes(address), "this address is not an active validator seat (check the address)");

  // The chain has moved on since the latest block we saw. Every "blocks left" below is counted from now.
  const passed = Math.ceil(age / blockSeconds);
  const fromNow = (blocks) => Math.max(0, blocks - passed);

  // 1. Finality committee.
  const session = Math.floor(head / sessionBlocks);
  const blocksLeft = fromNow((session + 1) * sessionBlocks - 1 - head);
  const onCommittee = f.committee.includes(address);
  const slotIndex = f.committeeSlots.indexOf(address);
  let previousPending = false;
  if (Math.floor((f.finalized + 1) / sessionBlocks) < session) {
    list(f.previousCommittee, "the previous finality committee");
    previousPending = f.previousCommittee.includes(address);
  }
  const lag = head - f.finalized;

  // 2. Block producers.
  const epochEnd = f.genesisSlot + (f.epoch + 1) * epochSlots; // first slot of the next epoch
  const slotsLeft = epochEnd - 1 - f.slot;
  must(slotsLeft >= 0 && slotsLeft < epochSlots, "the producer epoch does not match the current slot");
  // The producers of the epoch after the next are not known yet, so the restart must end before it.
  must(need * blockSeconds + age < epochSlots * slotSeconds, "blocks are too slow to tell whether the restart fits in the known producer epochs");
  const epochBlocksLeft = fromNow(Math.floor(slotsLeft * slotSeconds / blockSeconds));
  // The block rate varies: the estimate was too long in some past cases, so only 60% of it is counted.
  const epochBlocksSafe = Math.floor(epochBlocksLeft * EPOCH_MARGIN);
  const index = f.producers.indexOf(address);
  const producing = index >= 0;
  const producingNext = f.nextProducers.includes(address);
  const slotsPassed = Math.floor(age / slotSeconds);
  let nextSlotIn = null;
  for (let s = 1 + slotsPassed; producing && nextSlotIn === null && s <= slotsLeft; s++) {
    if (slotOwner(f.randomness, f.slot + s, f.producers.length) === index) nextSlotIn = s - slotsPassed;
  }

  // 3. Reward payout: shared among the seats in the active set just before the payout block. A short stop does
  // not remove a seat from that set. Being jailed would, so leave room for a jail term before the payout.
  // Payouts happen at multiples of the period; the next one is only known if the last one did too.
  must(f.lastPayout === Math.floor(head / f.payoutPeriod) * f.payoutPeriod, "the last reward payout was not at the expected block, so the next one is not known");
  const payoutBlock = f.lastPayout + f.payoutPeriod;
  const payoutIn = fromNow(payoutBlock - head);

  // Verdict. Each reason carries the number of blocks after which it is worth asking again.
  const reasons = [];
  const wait = (text, blocks) => reasons.push({ text, blocks });
  if (onCommittee) wait("the seat is on the finality committee of this session", blocksLeft + 1);
  if (previousPending) wait("the previous session, where the seat was on the committee, is not finalized yet", lag + 5);
  const rule = f.minShare && f.banDraws
    ? ` (chain setting: a producer that authors less than ${f.minShare / 10000}% of its expected blocks can be left out of ${f.banDraws} later draws)` : "";
  if (producing) wait(`the seat is a block producer in this epoch${rule}`, epochBlocksLeft + 1);
  if (lag > MAX_LAG) wait(`finality is ${lag} blocks behind the latest block`, 60);
  if (!onCommittee && blocksLeft < need) wait(`only ${blocksLeft} blocks left before a new committee is drawn`, blocksLeft + 1);
  if (!producing && producingNext && epochBlocksSafe < need) wait(`the seat becomes a block producer in roughly ${epochBlocksSafe} to ${epochBlocksLeft} blocks`,
    epochBlocksLeft + 1 + Math.ceil(epochSlots * slotSeconds / blockSeconds));
  if (payoutIn < need + minJail) {
    wait(`a reward payout is ${payoutIn} blocks away; by the chain's constants, downtime over ${jailAfter} blocks can jail a seat for at least `
      + `${minJail} blocks, and a jailed seat would not be in the active set at the payout (no actual case confirmed)`, payoutIn + 1);
  }
  const verdict = reasons.length ? "WAIT" : "OK";
  const r = {
    verdict, address, runtime: f.runtime,
    block: head, blockAge: Math.round(age), blockSeconds: Number(blockSeconds.toFixed(2)), finalityLag: lag, need,
    session, sessionBlocks, sessionBlocksLeft: blocksLeft, onCommittee,
    committeeSlot: slotIndex >= 0 ? slotIndex : null,
    previousCommitteePending: previousPending, onNextCommittee: null, // not worked out by this tool
    producerEpoch: f.epoch, producerSlotsLeft: Math.max(0, slotsLeft - slotsPassed), producerBlocksLeft: epochBlocksLeft,
    isProducer: producing, nextOwnSlotIn: nextSlotIn, isNextProducer: producingNext,
    payoutBlock, payoutIn, onPayoutCommittee: (session + 1) * sessionBlocks === payoutBlock ? onCommittee : null,
    reasons: reasons.map((x) => x.text),
  };
  if (verdict === "WAIT") r.checkAgainIn = Math.max(...reasons.map((x) => x.blocks));
  else {
    r.windowBlocks = Math.min(blocksLeft, payoutIn, producingNext ? epochBlocksSafe : Infinity);
    r.note = OK_NOTE;
  }
  return r;
}

const evaluate = async (api, address, o) => decide(await read(api, address, o));

const runtimeOf = (api) => `${SPEC}/${api.runtimeVersion.specVersion.toNumber()}`;

// One check on a fresh connection. Failed reads become UNKNOWN; connection and input errors are thrown.
async function check(o) {
  let api;
  for (let i = 0; !api; i++) { // the public RPC sometimes refuses a connection
    try { api = await connect(o.rpc); } catch (e) {
      if (e instanceof Fatal || i === 2) throw e;
      await sleep(3000);
    }
  }
  try {
    return await within(evaluate(api, o.address, o), 90, new Unknown("the RPC did not answer in time"));
  } catch (e) {
    if (e instanceof Fatal) throw e;
    // The library quotes the RPC address in some errors; it may contain an access token.
    const text = hide(String(e?.message ?? e)).replace(/wss?:\/\/\S+/g, "the RPC").slice(0, 200);
    const reason = e instanceof Unknown ? text : `could not read the chain (${text})`;
    return { verdict: "UNKNOWN", address: o.address, runtime: runtimeOf(api), reasons: [reason] };
  } finally {
    await within(api.disconnect(), 5, new Error()).catch(() => {});
  }
}

function conclusion(r) {
  if (r.verdict === "UNKNOWN") return `UNKNOWN: ${r.reasons.join("; ")}`;
  const t = (blocks) => about(blocks * r.blockSeconds);
  if (r.verdict === "OK") return `OK to restart now: nothing scheduled for this seat in the next ${r.windowBlocks} blocks (about ${t(r.windowBlocks)})`;
  return `WAIT: ${r.reasons.join("; ")}. Check again in ${r.checkAgainIn} blocks (about ${t(r.checkAgainIn)})`;
}

function print(r, json) {
  if (json) return console.log(JSON.stringify(r));
  const row = (k, v) => console.log(`${k.padEnd(18)} ${v}`);
  row("seat", r.address);
  row("runtime", r.runtime);
  if (r.verdict !== "UNKNOWN") {
    const t = (blocks) => about(blocks * r.blockSeconds);
    row("block", `${r.block} (${r.blockAge} s old, ${r.finalityLag} not finalized yet, ${r.blockSeconds} s per block)`);
    row("session", `${r.session}: ${r.sessionBlocksLeft} of ${r.sessionBlocks} blocks left (about ${t(r.sessionBlocksLeft)})`);
    row("committee now", !r.onCommittee ? "no" : r.committeeSlot === null ? "yes, but without a session key" : `yes (slot ${r.committeeSlot})`);
    row("committee next", "not shown by this tool");
    row("producer now", !r.isProducer ? "no"
      : `yes, epoch ${r.producerEpoch}${r.nextOwnSlotIn === null ? ", no own slot left" : `, next own slot in ${r.nextOwnSlotIn} slots`}`);
    row("producer next", `${r.isNextProducer ? "yes" : "no"} (next epoch starts in about ${r.producerBlocksLeft} blocks, ${t(r.producerBlocksLeft)})`);
    row("reward payout", `block ${r.payoutBlock}, in ${r.payoutIn} blocks (about ${t(r.payoutIn)})`);
    if (r.onPayoutCommittee) row("", "the seat is on the committee of the session that ends at this payout");
  }
  console.log(`\n${conclusion(r)}`);
  if (r.note) console.log(r.note);
}

async function watch(o) {
  const end = Date.now() + WATCH_HOURS * 3600e3;
  for (;;) {
    let r;
    try { r = await check(o); } catch (e) {
      if (e instanceof Fatal) throw e;
      r = { verdict: "UNKNOWN", address: o.address, runtime: "not read", reasons: [e.message] };
    }
    const seconds = r.verdict === "WAIT" ? Math.min(WATCH_MAX_SLEEP, Math.max(15, r.checkAgainIn * r.blockSeconds)) : 60;
    if (r.verdict === "OK" || Date.now() + seconds * 1000 > end) return r;
    console.error(`${new Date().toISOString()} ${conclusion(r)}`);
    await sleep(seconds * 1000);
  }
}

function options() {
  let args;
  try {
    args = parseArgs({ allowPositionals: true, options: {
      rpc: { type: "string", default: PUBLIC_RPC }, need: { type: "string", default: String(NEED) },
      at: { type: "string" }, json: { type: "boolean", default: false },
      watch: { type: "boolean", default: false }, help: { type: "boolean", default: false },
    } });
  } catch { throw new Fatal("bad arguments, run with --help for usage"); } // not echoed, in case a secret was pasted
  const { values: v, positionals } = args;
  if (v.help) { console.log(USAGE); process.exit(0); }
  const number = /^[1-9]\d{0,9}$/;
  if (positionals.length !== 1 || !number.test(v.need) || (v.at !== undefined && (!number.test(v.at) || v.watch))) {
    throw new Fatal("bad arguments, run with --help for usage");
  }
  if (!/^wss?:\/\/[^\s]+$/.test(v.rpc) || !URL.canParse(v.rpc)) throw new Fatal("--rpc must be a ws:// or wss:// address"); // not echoed
  // SS58 text only: decodeAddress would also take raw hex, and a pasted seed must not be looked up or echoed.
  let address;
  try {
    if (!/^[1-9A-HJ-NP-Za-km-z]{46,49}$/.test(positionals[0])) throw new Error();
    address = encodeAddress(decodeAddress(positionals[0]), SS58);
  } catch { throw new Fatal("not a valid SS58 address"); }
  return { address, rpc: v.rpc, need: Number(v.need), atBlock: v.at && Number(v.at), json: v.json, watch: v.watch };
}

async function main() {
  const o = options();
  guardOutput(o.rpc);
  const r = await (o.watch ? watch(o) : check(o));
  print(r, o.json);
  if (o.watch && r.verdict === "OK" && process.stderr.isTTY) process.stderr.write("\x07");
  return EXIT[r.verdict] ?? EXIT.UNKNOWN;
}

if (require.main === module) {
  process.exitCode = EXIT.UNKNOWN; // if the process ever ends without an answer, that must not read as OK (0)
  const failed = (e) => {
    const error = hide(String(e?.message ?? e)).slice(0, 300);
    if (process.argv.includes("--json")) console.log(JSON.stringify({ verdict: "ERROR", error }));
    else console.error(`error: ${error}`);
    process.exit(2);
  };
  process.on("uncaughtException", failed); // Node would print these without going through hide()
  main().then((code) => process.exit(code), failed);
}

module.exports = { SPEC, STORAGE, connect, decide, evaluate, hider, parseProof, read, slotOwner };
