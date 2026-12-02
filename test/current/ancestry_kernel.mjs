import { frame, concat, natural, field } from "../../src/embedding/wire.mjs";

const pair = { artifact: "aa".repeat(32), compiler: "bb".repeat(32), code: "cc".repeat(32) };

export const control = {
  fenceThrows: false, discardThrows: false, fences: 0, nextState: 0, stateSize: 8,
  repeat: 0.2, requestRate: 0.4, random: Math.random,
};

function stateBytes(id) {
  const payload = new Uint8Array(control.stateSize);
  new DataView(payload.buffer).setBigUint64(0, BigInt(id), true);
  return frame("ABL_PST3", payload);
}

export class Kernel {
  #sessions = new Map();
  static async create() { return new Kernel(); }
  setLimits() {}
  attachOwner() {}
  metered() { return null; }
  refusal() { return ""; }
  usage() { return {}; }
  prepareRuntime() { return { kind: "prepared" }; }
  releasePrepared() {}
  #session(state) {
    const token = { kind: "session" };
    this.#sessions.set(token, { state, live: true, armed: null });
    return token;
  }
  #live(token) {
    const session = this.#sessions.get(token);
    if (!session || !session.live) throw new Error("dead session");
    return session;
  }
  start() { return this.#session(control.nextState++); }
  restore(token, bytes) {
    return this.#session(Number(new DataView(bytes.buffer, bytes.byteOffset).getBigUint64(20, true)));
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
  drive(token) {
    const session = this.#live(token);
    session.state = control.random() < control.repeat ? session.state : control.nextState++;
    const state = stateBytes(session.state);
    if (control.random() < control.requestRate) {
      const request = frame("ABL_ERQ3", new Uint8Array(1));
      return frame("ABL_PKO3", concat(natural(1), Uint8Array.of(1), field(state), field(request)));
    }
    return frame("ABL_PKO3", concat(natural(0), Uint8Array.of(1), field(state)));
  }
  checkpoint(token, { transfer = false } = {}) {
    const session = this.#live(token);
    if (transfer) session.live = false;
    return stateBytes(session.state);
  }
  close(token) { this.#live(token).live = false; }
  discard(token) {
    if (control.discardThrows) throw new Error("discard unavailable");
    this.#live(token).live = false;
  }
  fence() {
    if (control.fenceThrows) throw new Error("fence unavailable");
    control.fences += 1;
  }
}
