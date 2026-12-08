import { describe, expect, it } from "bun:test";
import { TurnStateMachine } from "./turn-fsm.ts";

describe("TurnStateMachine", () => {
  it("transitions cleanly through autonomous turn start and settlement", () => {
    const fsm = new TurnStateMachine();
    expect(fsm.snapshot().phase).toBe("idle");
    expect(fsm.snapshot().busy).toBe(false);

    fsm.onTurnStarted("working");
    expect(fsm.snapshot().phase).toBe("running");
    expect(fsm.snapshot().busy).toBe(true);

    fsm.onTurnSettled();
    expect(fsm.snapshot().phase).toBe("idle");
    expect(fsm.snapshot().busy).toBe(false);
    expect(fsm.snapshot().statusMessage).toBeUndefined();
  });

  it("tracks retry progress and returns to idle when app settles", () => {
    const fsm = new TurnStateMachine();
    fsm.onTurnStarted("working");
    fsm.onRetrying("retrying 1/3 (503) in 2s");
    expect(fsm.snapshot().phase).toBe("retrying");
    expect(fsm.snapshot().statusMessage).toBe("retrying 1/3 (503) in 2s");

    fsm.reconcileAppState(false, false);
    expect(fsm.snapshot().phase).toBe("idle");
    expect(fsm.snapshot().busy).toBe(false);
    expect(fsm.snapshot().statusMessage).toBeUndefined();
  });

  it("deduplicates cancel requests and settles to idle", () => {
    const fsm = new TurnStateMachine();
    fsm.onTurnStarted("working");
    expect(fsm.onCancelRequested()).toBe(true);
    expect(fsm.onCancelRequested()).toBe(false);
    expect(fsm.snapshot().cancelling).toBe(true);

    fsm.onTurnSettled();
    expect(fsm.snapshot().phase).toBe("idle");
    expect(fsm.snapshot().cancelling).toBe(false);
  });
});
