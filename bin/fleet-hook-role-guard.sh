#!/bin/sh
# Sourced by fleet-provisioned Git hooks before any project or Beads write path.
# The role comes from the same FLEET_ROLE environment variable as the bd shim.
# Exit terminates the hook, not the caller's Git command. Writers fall through unchanged.
if [ "${FLEET_ROLE:-}" = reviewer ]; then
  exit 0
fi
