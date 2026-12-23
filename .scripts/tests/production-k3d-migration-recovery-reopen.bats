#!/usr/bin/env bats

load production-k3d-setup
load production-k3d-backup-helpers
load production-k3d-migration-recovery-journey

@test "complete recovery can be reopened and interrupted closeout reconciled" {
  recovery_journey reopen
}
