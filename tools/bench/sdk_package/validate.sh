#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
dart analyze sdk/lib
for suite in wire client ended_queue_mode enqueue_many_bookmark_layout paging shell_path owner_validation; do
    dart "probes/bridge/${suite}_test.dart"
done
dart sdk/provider_shapes_test.dart
dart sdk/vehicoule_blood_sdk_validation_test.dart
sh sdk/check_bridge_sync_test.sh
