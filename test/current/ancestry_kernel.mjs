import { frame, concat, natural, field } from "../../src/embedding/wire.mjs";

const pair = { artifact: "aa".repeat(32), compiler: "bb".repeat(32), code: "cc".repeat(32) };

export const control = {
  fenceThrows: false, discardThrows: false, fences: 0, nextState: 0, stateSize: 8,
  repeat: 0.2, requestRate: 0.4, random: Math.random, equalPrints: false,
};

function stateBytes(id) {
  const payload = new Uint8Array(control.stateSize);
  new DataView(payload.buffer).setBigUint64(0, BigInt(id), true);
  return frame("ABL_PST3", payload);
}

export class Kernel {
  #sessions = new Map();
  #print = 0n;
  static async create() { return new Kernel(); }
  setLimits() { this.#print = 0n; }
  attachOwner() { this.#print = 0n; }
  metered() { return null; }
  refusal() { return ""; }
  usage() { return {}; }
  fingerprint() { return this.#print; }
  prepareRuntime() { this.#print = 0n; return { kind: "prepared" }; }
  releasePrepared() { this.#print = 0n; }
  #published(result, state) {
    this.#print = control.equalPrints ? 1n : BigInt.asUintN(64, BigInt(state) + 1n) || 1n;
    return result;
  }
  #session(state) {
    const token = { kind: "session" };
    this.#sessions.set(token, { state, live: true, armed: null });
    return token;
  }
  #live(token) {
    this.#print = 0n;
    const session = this.#sessions.get(token);
    if (!session || !session.live) throw new Error("dead session");
    return session;
  }
  start() { this.#print = 0n; return this.#session(control.nextState++); }
  restore(token, bytes) {
    this.#print = 0n;
    const id = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getBigUint64(20, true);
    return this.#published(this.#session(id), id);
  }
  runtimeInfo(token) {
    this.#live(token);
    return { executor: "compiled", fenced: false, pair };
  }
  arm(token, key) { this.#live(token).armed = key; }
  evidence(token, key) {
    const session = this.#live(token);
    return session.armed && session.armed.sequence === key.sequence ? Uint8Array.of(1) : null;
  }
  drive(token, { checkpoint = false } = {}) {
    const session = this.#live(token);
    session.state = control.random() < control.repeat ? session.state : control.nextState++;
    const optional = checkpoint ? concat(Uint8Array.of(1), field(stateBytes(session.state))) : Uint8Array.of(0);
    const requested = control.random() < control.requestRate;
    const outcome = requested
      ? frame("ABL_PKO3", concat(natural(1), optional, field(frame("ABL_ERQ3", new Uint8Array(1)))))
      : frame("ABL_PKO3", concat(natural(0), optional));
    return checkpoint ? this.#published(outcome, session.state) : outcome;
  }
  checkpoint(token, { transfer = false } = {}) {
    const session = this.#live(token);
    if (transfer) session.live = false;
    return this.#published(stateBytes(session.state), session.state);
  }
  close(token) { this.#live(token).live = false; }
  discard(token) {
    const session = this.#live(token);
    if (control.discardThrows) throw new Error("discard unavailable");
    session.live = false;
  }
  fence() {
    this.#print = 0n;
    if (control.fenceThrows) throw new Error("fence unavailable");
    control.fences += 1;
  }
}
