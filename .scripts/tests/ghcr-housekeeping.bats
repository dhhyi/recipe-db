#!/usr/bin/env bats

@test "GHCR housekeeping retention tests pass" {
  run python3 .scripts/tests/ghcr-housekeeping.py
  [ "$status" -eq 0 ]
}

@test "workflow permits manual runs and schedules Berlin housekeeping with package write only" {
  local workflow=.github/workflows/ghcr-housekeeping.yaml

  run yq -r '.on.schedule[0].cron + "|" + .on.schedule[0].timezone' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "0 3 * * 0|Europe/Berlin" ]

  run yq -r '.permissions.contents + "|" + .jobs.clean-ghcr.permissions.packages' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "read|write" ]

  run yq -r '.jobs.clean-ghcr.permissions | keys | join(",")' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "contents,packages" ]

  run yq -r '.jobs.clean-ghcr.permissions.packages' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "write" ]

  run yq -r '.on | has("workflow_dispatch")' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "true" ]

  run yq -r '.jobs.clean-ghcr.if' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "github.event_name == 'workflow_dispatch' || github.ref == 'refs/heads/main'" ]

  run yq -r '.jobs.clean-ghcr.steps[] | select(.name == "clean up GHCR versions") | .env.GITHUB_TOKEN + "|" + .env.GHCR_INVENTORY_TOKEN' "$workflow"
  [ "$status" -eq 0 ]
  [ "$output" = "\${{ github.token }}|\${{ secrets.GHCR_INVENTORY_TOKEN }}" ]
}

@test "workflow invokes housekeeping without image builds or pulls" {
  run yq -r '.jobs.clean-ghcr.steps[] | select(.name == "clean up GHCR versions") | .run' \
    .github/workflows/ghcr-housekeeping.yaml
  [ "$status" -eq 0 ]
  [ "$output" = "python3 -u .scripts/ghcr-housekeeping.py" ]

  run grep -Eq 'docker (build|pull)|buildx|oras pull|--dry-run' \
    .github/workflows/ghcr-housekeeping.yaml .scripts/ghcr-housekeeping.py
  [ "$status" -eq 1 ]
}
