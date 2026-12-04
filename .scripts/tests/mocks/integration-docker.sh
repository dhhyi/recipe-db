#!/usr/bin/env bash
set -euo pipefail

printf 'docker %s\n' "$*" >> "$MOCK_LOG"
if [[ "$1 $2" == "image inspect" ]]; then
  [[ ${MISSING_IMAGE:-} != "$3" ]]
  exit
fi
if [[ "$1" == inspect ]]; then
  [[ "$3" == '{{.State.ExitCode}}' && "$4" == graphql-mock ]] || exit 99
  printf '%s' "${GRAPHQL_MOCK_EXIT_CODE:-0}"
  exit "${INSPECT_STATUS:-0}"
fi
[[ "$1 $2 $3" == "compose --profile test" ]] || exit 99
shift 3
case "$1" in
  config)
    if [[ ${ASSERT_HOST_IDENTITY:-false} == true ]]; then
      [[ ${HOST_UID:-} == "$(id -u)" && ${HOST_GID:-} == "$(id -g)" ]] || exit 97
    fi
    cat "$COMPOSE_CONFIG"
    ;;
  build) exit "${BUILD_STATUS:-0}" ;;
  ps)
    [[ ${RUNNING_FIXTURES:-} == fixtures ]] && printf '%s\n' fixtures
    [[ ${RUNNING_GRAPHQL_MOCK:-} == graphql-mock ]] && printf '%s\n' graphql-mock
    exit "${PS_STATUS:-0}"
    ;;
  up)
    if [[ " $* " == *" graphql-mock "* ]]; then
      cp .generated/graphql-mock-routing/graphql-mock.yml "$MOCK_LOG.graphql-mock-route.yml"
      exit "${UP_GRAPHQL_MOCK_STATUS:-0}"
    fi
    exit "${UP_STATUS:-0}"
    ;;
  stop) exit "${STOP_STATUS:-0}" ;;
  run)
    shift
    integration_service=false
    while (($#)); do
      case "$1" in
        --rm) shift ;;
        --pull) shift 2 ;;
        -e | --entrypoint) shift 2 ;;
        *)
          project=$1
          integration_service=true
          break
          ;;
      esac
    done
    printf '%s\n' "test stdout: $project"
    printf '%s\n' "test stderr: $project" >&2
    if [[ $integration_service == true ]]; then
      shift
      while (($#)) && [[ $1 != -c ]]; do shift; done
      [[ $# -ge 2 ]] || exit 98
      printf '%s: %s\n' "$project" "$2" >> "$INTEGRATION_LOG"
    fi
    exit "${RUN_STATUS:-0}"
    ;;
  *)
    echo "Unexpected Compose invocation: $*" >&2
    exit 99
    ;;
esac
