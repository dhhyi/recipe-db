#!/usr/bin/env bash
set -euo pipefail

printf 'docker %s\n' "$*" >> "$MOCK_LOG"
case "$1" in
  ps)
    if [[ ${PS_STATUS:-0} != 0 ]]; then
      echo "Docker discovery failed" >&2
      exit "$PS_STATUS"
    fi
    if [[ $* == *recipe-db.operator-invocation=* ]]; then
      printf '%s' "${ORPHAN_CONTAINER:-}"
    elif [[ $* == *recipe-db.session=operator* ]]; then
      printf '%s' "${OPERATOR_CONTAINERS:-}"
    elif [[ $* == *recipe-db.session=development* && ${2:-} == -a ]]; then
      printf '%s' "${STOPPED_CONTAINER:-}"
    elif [[ $* == *recipe-db.session=development* ]]; then
      printf '%s' "${RUNNING_CONTAINER:-}"
    else
      printf '%s' "${OPERATOR_CONTAINERS:-}"
    fi
    ;;
  stop | rm) exit "${CLEANUP_STATUS:-0}" ;;
  inspect)
    if [[ ${INSPECT_STATUS:-0} != 0 ]]; then
      exit "$INSPECT_STATUS"
    fi
    labels=${CONTAINER_LABELS:-}
    [ -n "$labels" ] || labels='{}'
    printf '[{"Mounts":%s,"Config":{"Labels":%s}}]\n' "${CONTAINER_MOUNTS:-[]}" "$labels"
    ;;
  *)
    echo "Unexpected docker invocation: $*" >&2
    exit 99
    ;;
esac
