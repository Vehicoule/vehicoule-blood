#!/bin/sh
# Compatibility entry point for the former provider copy check.
exec sh "$(dirname "$0")/check_bridge_sync.sh" "$@"
