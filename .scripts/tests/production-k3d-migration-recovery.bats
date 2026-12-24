#!/usr/bin/env bats

load production-k3d-setup
load production-k3d-backup-helpers
load production-k3d-migration-recovery-journey

@test "failed migration recovery preflight rejects unsafe inputs and workloads" {
  recovery_journey preflight
}
