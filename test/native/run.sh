#!/bin/sh
# Builds and runs the native tests, plain and under ThreadSanitizer.
set -e
dir=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
for sanitizer in "" -fsanitize=thread; do
    "${CXX:-c++}" -std=c++20 -Wall -Wextra -g -pthread -fno-exceptions -fno-rtti $sanitizer \
        "$dir/player_queue_test.cpp" -o "$out/player_queue_test"
    "$out/player_queue_test"
done
