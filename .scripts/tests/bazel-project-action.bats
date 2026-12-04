#!/usr/bin/env bats

load test_helper

setup() {
  setup_fixture bazel-project-action.sh
  setup_mock_bin
  mkdir -p bazel-out
  cat > bin/mise << 'EOF'
#!/bin/sh
printf '%s\n' 'task stdout'
printf '%s\n' 'task stderr' >&2
exit "${ACTION_STATUS:-0}"
EOF
  chmod +x bin/mise
}

@test "project checks suppress successful task output and preserve failures" {
  run --separate-stderr env ACTION_STATUS=0 \
    sh .scripts/bazel-project-action.sh example check bazel-out/example.ok

  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
  [ -f bazel-out/example.ok ]

  rm bazel-out/example.ok
  run --separate-stderr env ACTION_STATUS=23 \
    sh .scripts/bazel-project-action.sh example check bazel-out/example.ok

  [ "$status" -eq 23 ]
  [ "$output" = "task stdout" ]
  [ "$stderr" = "task stderr" ]
  [ ! -e bazel-out/example.ok ]
}
