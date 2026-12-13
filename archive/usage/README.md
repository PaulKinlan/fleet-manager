# Usage archive

Optional token-count snapshots of VMs that have been deleted.

## Why this exists

Each project VM maintains its own `~/.fleet/usage-rollup.json` (built from its pi session and sub-agent
transcripts) and serves it at `/usage/rollup`. When a VM is removed with `fleet rm`, its local rollup is
deleted with the VM unless captured here beforehand.

## File format

Snapshots are JSON files in `/api/usage-agg` row shape:

```json
[bucketMs, vm, lane, "provider/model", requests, input, output, cacheRead, cacheWrite, cost]
```

## Usage

`dashboard/usage-archive.mjs` loads and deduplicates any `*.json` snapshots placed in this directory
(for the same hour/lane/model across snapshots, the larger cumulative capture wins). `dashboard/server.mjs`
folds rows for VMs not currently in `fleet ls` into `/api/usage-agg` and `/api/state`, marked with `⧗`.
Live VMs always use their own live rollup.

To archive a dashboard cache snapshot:

```bash
node dashboard/usage-archive.mjs add <snapshot.json>
```

The `archive/` directory is excluded from the per-VM sync bundle (`bundle()` in `bin/fleet`) and only read
by the hub dashboard. Keep your personal usage snapshots local or in a private backup rather than committing
them to a public repository.
