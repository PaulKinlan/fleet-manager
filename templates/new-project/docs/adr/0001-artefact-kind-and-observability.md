# 0001 — The artefact kind decides whether this repo carries a browser reporting contract

- **Status:** accepted, {{SCAFFOLD_DATE}}
- **Deciders:** `fleet scaffold --kind`, from `fleet-bopq` (the fleet's decision bead) and `fleet-rs5x`
  (the observability overlay). Supersedes nothing.

## Context

The fleet's rule for new projects is that a web service must emit the whole reporting header set — a CSP, a
Reporting-Endpoints declaration, and the CSP `report-to`/`report-uri` directives — **wired to a reachable
collector**, because a CSP with no reporting sink is decoration. It must also provide logic tracing and a
private admin view: Paul, 2026-10-13 — *"I want observability throughout the system. Csp and report-uri
headers (all of them defined on mdn), including csp. I would expect admin dashboards too. I also want
comprehensive logic tracing so we can inspect the system as it runs."* (`fleet-sjaf`.)

Two facts made the unconditional version wrong, and both are recorded rather than assumed:

- **The rule does not apply to every artefact.** A library must ship no server, no collector, no dashboard and
  no HTTP headers, and must be inert unless its caller opts in; a worker/CLI has the trace/health contract but
  emits nothing browser-facing. That is `fleet-bopq`, and its instruction is that the founder records the
  artefact kind (web service, non-web service, library) **before scaffolding**.
- **The obvious header set does not work.** Measured on this fleet (Chrome 155, headless, 2026-10-13, method
  and raw results in `docs/observability.md`): a policy carrying **`report-uri` alone** delivered a violation
  report to a local sink immediately. The **same page** with `report-to` **added to the policy** delivered
  **nothing** — not within 70 s, not on navigating away, not on closing the target — because Chrome defers to
  the batched Reporting API and the report is dropped. So "emit both, it is best practice" is a header set that
  reads as working and collects nothing.

Before this decision, `templates/new-project/` contained no file mentioning reporting, a collector, an app
trace or an admin view, and nothing in a new repo recorded which kind it was.

## Decision

The scaffold records the artefact **kind** (`web-service`, `non-web-service`, `library`) in
`src/obs/config.ts` at creation time, and the kind decides what the repo carries:

- **Every kind** gets `src/obs/trace.ts`, `store.ts`, `redact.ts`, `ids.ts`, `reports.ts` and `health.ts`:
  correlation-id-per-unit-of-work tracing, a bounded and redacted event store, the two-payload report
  collector, and a health report that says what it dropped and why. A library gets it only through
  `createOptInRuntime`, so an uninstrumented library stays uninstrumented.
- **A web service** additionally gets `headers.ts`, `admin.ts` and `service.ts`: an enforced, app-specific,
  minimally restrictive CSP; `Reporting-Endpoints`; the CSP `report-to` directive (`reporting-api` mode) and
  the legacy `report-uri` directive; `CSP-Report-Only` as the rollout mode, never alongside the enforced one;
  NEL only when the sink is https; one collector route accepting both `application/reports+json` and
  `application/csp-report`; and a private admin view (health, report counts, gaps, recent traces) that is 503
  when no credential is configured and 401 with no data when it is.
- **`report-uri` is the default delivery**, because it is the only path measured to arrive. `reporting-api`
  and `both` are supported modes, and `both` is documented as measured-not-delivering in Chrome 155.
- **The browser tier is the FULL gate's**, run once per landing by `tools/browser-gate.sh`, and it drives the
  real browser: it asserts the inline script was blocked, that the browser's own violation report reached the
  sink, that both payload types are accepted, that an unauthenticated browser is denied, and that neither the
  credential in the document URL nor a credential-shaped value appears anywhere in what is served.

## Consequences

- A new project cannot be observability-blind by construction, and it cannot be given a browser contract it
  must not have: a non-web kind's full gate prints `SKIP kind=non-web-service has no browser contract` and
  exits 0, because a gate that fails for a reason outside the diff is a defect.
- The reporting URL exists in exactly one place. An app's own CSP map may not name `report-uri`/`report-to`
  (refused at config time), and a reporting directive is never emitted without a sink
  (`report-sink-missing`) — no pretend-working URL can be shipped.
- The store is bounded by events and by bytes, and it evicts the **oldest**, counting every eviction as a
  gap; `healthReport().status` is `degraded` only when the store lost data it was configured to keep.
  Report rejections are counted but do not degrade a healthy service: a public sink is meant to reject junk.
- **A normaliser that recognises only the fields it knows is a redaction bypass.** The first version of
  `reports.ts` projected each report onto its own field list, so an unfamiliar field never reached
  `redact()`; the redaction assertions passed because the field was gone. Deleted redaction entirely in a
  copy and the suite stayed green. Now an unrecognised field is preserved and redacted like any other value,
  the suite asserts the key survives AND its value is `[redacted]`, and the same mutation turns both the
  integration tier (11 failures) and the browser tier red. The same round bounded the body read (an anonymous
  500 MB body is refused without being held), made the admin prefix own every method under it (405/404 rather
  than a fall-through to the app), added server-side logout, and turned a missing browser from a silent skip
  into a failure the operator must opt out of explicitly.
- The browser tier costs about 1.2 s and one browser per landing (measured: the probe's full gate is 5.7 s
  total). It is not in the fast tier, and `Deno.test({ permissions })` cannot escalate — measured
  (`NotCapable: Can't escalate parent thread permissions`) — which is why `tools/browser-gate.sh` exists.
- The admin credential is a deploy-time secret (`OBS_ADMIN_TOKEN`), so the view is disabled until it is set.
  A running lane keeps the environment it started with: restarting after setting one is part of the procedure.
- Report bodies are attacker-authored, so redaction happens on WRITE and the admin view escapes everything it
  renders. Neither is a convention a later lane can forget: there is no `recordRaw` and no inline script or
  style in the admin view (so it is also a demonstration that the enforced CSP is livable-with).

## Alternatives considered

- **Emit the full header set unconditionally, for every scaffolded repo.** Rejected: it fails `fleet-bopq`
  (a library with a collector and a dashboard is a library with a surface nobody asked for), and on a
  non-browser artefact the headers would be dead weight that still has to be tested.
- **Emit `report-uri` AND `report-to` "for compatibility".** Rejected on the measurement above: in Chrome 155
  it is the configuration that collects nothing. Compatibility that breaks the working path is not
  compatibility.
- **Keep redaction at the render step** (redact when the admin page is built) instead of on write. Rejected:
  every future consumer of the store would have to remember, and the one that forgets leaks. Redacting on
  write means there is exactly one place to get wrong, and the suite asserts on the stored bytes.
- **Put the browser assertions in `tests/integration/**` and skip the browser.** Rejected: the integration
  tier proves the handler is correct and cannot prove Chrome accepts our header set — which is the single
  claim the overlay rests on (Paul, 2026-08-14: never accept "it serves" as evidence that it works).
- **A per-test `permissions` grant instead of a gate script.** Rejected: measured, it cannot escalate.

## Follow-up decision: the health route is at the root, and it names the revision

Paul's directive on `fleet-rs5x` ("we need to ensure that we always have a /health route on the root ... all the
version information, the client info and server information, commit version etc") extends this ADR rather than
replacing it, because it is the same surface the kind split already distinguishes:

* A **web service** serves `GET /health` at the ROOT, plus `/__health` as an alias. Both answer with ONE
  document, so there is not a second shape to learn; the root path is what a checker should not have to know
  this app's layout to find.
* A **library** and a **non-web service** serve no route at all - the same facts come from the observability
  hook (`healthReport`), which is the only surface the kind split gives them.
* The revision is resolved from the DEPLOYMENT, in a declared order, and an unresolvable one is reported as
  `commitSource: "unknown"` with an empty `commit` - never invented, because it is the field a deploy check
  trusts. `status: "degraded"` is now derived from a `reasons` list rather than from a single condition, so the
  document can carry "this deployment cannot identify itself" and "the store lost events" in one vocabulary.
* Two narrowings were deliberate and are asserted in the unit tier: an absent commit is a finding only when the
  environment says this is a deployment (`OBS_ENV=production`), and staleness is judged only against a bound
  somebody configured. Without the first, every fresh scaffold would be unhealthy; without the second, a project
  that never asked the question would be answered anyway.

The acceptance is a test against the REAL route: `tests/integration/obs-service.integration.test.ts` fetches
`/health` and fails when the commit is absent in a deployment, when it is stale against a configured bound, and
when the served commit is not the one that was deployed; `tests/browser/obs-browser.test.ts` repeats the
deployment check over real HTTP from a real browser.

