#!/bin/sh
set -eu
cd "$(dirname "$0")"
# Use this harness for both revisions; optionally pass a separate source checkout.
benchmark_sources=${1:-.}
benchmark_arch=$(uname -m)
benchmark_dir=$(mktemp -d "${TMPDIR:-/tmp}/quotabar-benchmark.XXXXXX")
trap 'rm -r "${benchmark_dir}"' EXIT
set --
for source in PrivateFile ClaudeProfile CodexHistoryCache TokenPricing TokenHistory ClaudeHistoryIndex ClaudeTokenHistory; do
    set -- "$@" "${benchmark_sources}/Sources/${source}.swift"
done
xcrun swiftc -O -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
    -module-cache-path "${benchmark_dir}/modules" -target "${benchmark_arch}-apple-macosx14.0" -parse-as-library \
    "$@" Tests/HistoryBenchmarks.swift -o "${benchmark_dir}/history-benchmark"
"${benchmark_dir}/history-benchmark"
