#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
artifact_dir=$(mktemp -d "${TMPDIR:-/tmp}/sakamoto-icloud-check.XXXXXX")
swiftc ios/Sources/SakamotoKit/ICloudSync{Filesystem,Vocabulary,Store}.swift ios/Scenarios/ICloud/Review.swift -o "$artifact_dir/scenario"
"$artifact_dir/scenario" "$artifact_dir" | tee "$artifact_dir/result.txt"
printf 'Scenario artifacts: %s\n' "$artifact_dir"
