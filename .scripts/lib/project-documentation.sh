#!/usr/bin/env bash

is_project_documentation() {
  case "${1,,}" in
    */readme.md | */agents.md | */docs/*.md | browse/cache.md) return 0 ;;
    *) return 1 ;;
  esac
}
