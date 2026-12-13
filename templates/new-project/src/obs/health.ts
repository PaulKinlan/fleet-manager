// src/obs/health.ts — the health/monitor contract, for EVERY artefact kind.
//
// `fleet-bopq`: a web service emits browser reporting headers; a non-web service and a library do not. What
// they all share is this: a health report that says what the system has seen, what it had to drop, and
// whether its own memory is keeping up. That shared contract is why this file exists separately from
// `service.ts` (which is web-only) — a worker calls `healthReport(store, kind)` and logs it, and the web
// service serves the same value from `/__health`.
//
// `degraded` is a specific claim, not a mood: the store evicted events it was configured to keep. Report
// rejections do NOT make it degraded — a public sink is meant to reject garbage, and a monitor that goes
// red every time a stranger posts junk is a monitor nobody reads
// (`roles/lessons.md`, "Triage noise is not output").

import type { ArtefactKind } from "./config.ts";
import type { Store } from "./store.ts";
import {
  type ClientInfo,
  type ReadinessCheck,
  type ServerInfo,
  type VersionInfo,
  versionProblems,
} from "./version.ts";

export interface HealthReport {
  readonly status: "ok" | "degraded";
  readonly kind: ArtefactKind;
  /**
   * WHY it is degraded, as stable tokens in the same vocabulary as `gaps` (a monitor has one list of reasons
   * to know, not two). Empty means healthy. Today: "store:evicted-oldest", "version:no-commit",
   * "version:stale" and "readiness:<check>".
   */
  readonly reasons: readonly string[];
  /** What is serving. `null` only for a caller that built a report without the runtime's own facts. */
  readonly version: VersionInfo | null;
  readonly server: ServerInfo | null;
  /**
   * The requester's own request information. Present on a document built to answer a request, absent on one
   * built for a log line - a worker has no client, and inventing one would be a lie in a machine-read field.
   */
  readonly client?: ClientInfo;
  /** Dependency state, so the route is not a bare 200 with no body (`fleet-rs5x`, Paul's directive). */
  readonly readiness: {
    readonly ready: boolean;
    readonly checks: readonly ReadinessCheck[];
  };
  readonly store: {
    readonly events: number;
    readonly bytes: number;
    readonly maxEvents: number;
  };
  readonly reports: {
    readonly accepted: number;
    readonly rejected: number;
    readonly byPayloadType: Readonly<Record<string, number>>;
  };
  readonly gaps: Readonly<Record<string, number>>;
}

export interface HealthInputs {
  readonly version?: VersionInfo;
  readonly server?: ServerInfo;
  readonly client?: ClientInfo;
  readonly readiness?: readonly ReadinessCheck[];
  /** How old a build may be before it is a finding. 0/undefined means age is not judged. */
  readonly commitMaxAgeMs?: number;
  /** Whether an absent commit is a finding. A deployment says yes; development and tests say no. */
  readonly requireCommit?: boolean;
}

export function healthReport(
  store: Store,
  kind: ArtefactKind,
  inputs: HealthInputs = {},
): HealthReport {
  const snap = store.snapshot();
  const c = snap.counters;
  const byPayloadType: Record<string, number> = {};
  for (const [key, value] of Object.entries(c)) {
    const prefix = "reports.accepted.";
    if (key.startsWith(prefix)) byPayloadType[key.slice(prefix.length)] = value;
  }
  const rejected = Object.entries(snap.gaps)
    .filter(([reason]) => reason.startsWith("report:"))
    .reduce((total, [, value]) => total + value, 0);
  const reasons: string[] = [];
  if ((snap.gaps["store:evicted-oldest"] ?? 0) > 0) {
    reasons.push("store:evicted-oldest");
  }
  if (inputs.version) {
    reasons.push(
      ...versionProblems(
        inputs.version,
        inputs.commitMaxAgeMs,
        inputs.requireCommit,
      ),
    );
  }
  for (const check of inputs.readiness ?? []) {
    if (!check.ok) reasons.push(`readiness:${check.name}`);
  }
  const checks = inputs.readiness ?? [];
  return {
    // The rule this replaces was "degraded means exactly one thing: the store evicted events". It is now
    // "degraded means the report listed a reason", which is the only form that can carry the deploy finding
    // (a stale or unidentifiable commit) without a second status field for consumers to learn.
    status: reasons.length > 0 ? "degraded" : "ok",
    kind,
    reasons,
    version: inputs.version ?? null,
    server: inputs.server ?? null,
    client: inputs.client,
    readiness: { ready: checks.every((check) => check.ok), checks },
    store: {
      events: snap.events.length,
      bytes: snap.bytes,
      maxEvents: snap.limits.maxEvents,
    },
    reports: {
      accepted: c["reports.accepted"] ?? 0,
      rejected,
      byPayloadType,
    },
    gaps: snap.gaps,
  };
}
