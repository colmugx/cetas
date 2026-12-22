export type TurnPhase = "idle" | "running" | "retrying" | "cancelling";

export interface TurnFsmSnapshot {
  readonly phase: TurnPhase;
  readonly busy: boolean;
  readonly retrying: boolean;
  readonly cancelling: boolean;
  readonly statusMessage: string | undefined;
}

/**
 * Explicit finite state machine for a single session's active turn status in
 * cetas-js. Consolidates turn start, retry progress, cancellation, terminal
 * events, and authoritative app-state reconciliation so the UI/OSC 7501 status
 * can never remain stuck in "working" after wakeup or rate-limit resume turns.
 */
export class TurnStateMachine {
  private phase: TurnPhase = "idle";
  private statusMessage: string | undefined;

  snapshot(): TurnFsmSnapshot {
    return {
      phase: this.phase,
      busy: this.phase !== "idle",
      retrying: this.phase === "retrying",
      cancelling: this.phase === "cancelling",
      statusMessage: this.statusMessage,
    };
  }

  onTurnStarted(message = "working"): void {
    if (this.phase !== "cancelling") {
      this.phase = "running";
    }
    this.statusMessage = message;
  }

  onRetrying(detail: string): void {
    const trimmed = detail.trim();
    if (trimmed.length === 0) {
      if (this.phase === "retrying") {
        this.phase = "running";
        this.statusMessage = "working";
      }
      return;
    }
    if (this.phase !== "cancelling") {
      this.phase = "retrying";
      this.statusMessage = trimmed;
    }
  }

  onCompacting(detail: string): void {
    if (this.phase !== "cancelling") {
      this.phase = "running";
      this.statusMessage = detail.trim() || "compacting";
    }
  }

  onCancelRequested(): boolean {
    if (this.phase !== "running" && this.phase !== "retrying") {
      return false;
    }
    this.phase = "cancelling";
    this.statusMessage = "cancelling";
    return true;
  }

  onTurnSettled(): void {
    this.phase = "idle";
    this.statusMessage = undefined;
  }

  /**
   * Reconcile with the application's authoritative busy/state projection.
   * When the application is no longer running and no operation is busy, the
   * FSM unconditionally returns to `idle`.
   */
  reconcileAppState(appRunning: boolean, operationBusy: boolean): void {
    if (!appRunning && !operationBusy) {
      this.phase = "idle";
      this.statusMessage = undefined;
      return;
    }
    if (this.phase === "idle" && (appRunning || operationBusy)) {
      this.phase = "running";
      this.statusMessage = "starting";
    }
  }

  reset(): void {
    this.phase = "idle";
    this.statusMessage = undefined;
  }
}
