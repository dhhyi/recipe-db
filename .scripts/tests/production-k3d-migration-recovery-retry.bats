#!/usr/bin/env bats

load production-k3d-setup
load production-k3d-backup-helpers
load production-k3d-migration-recovery-journey

@test "failed recovery retains diagnostics and requires a fresh retry approval" {
  recovery_journey retry
}
