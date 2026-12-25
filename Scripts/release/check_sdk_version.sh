#!/usr/bin/env bash
# Fails when ComfySDKInfo.version differs from the release tag given as $1.
set -euo pipefail

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "usage: $0 <tag>" >&2
  exit 2
fi

tag="$1"
file="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/Sources/ComfySwiftSDK/Internal/ComfySDKInfo.swift"
version="$(sed -n 's/^ *static let version = "\([^"]*\)".*/\1/p' "$file")"

if [ -z "$version" ]; then
  echo "error: could not read ComfySDKInfo.version from $file" >&2
  exit 2
fi

# SwiftPM accepts a leading "v" on version tags.
if [ "$version" != "${tag#v}" ]; then
  echo "error: ComfySDKInfo.version is \"$version\" but the tag is \"$tag\"" >&2
  exit 1
fi

echo "ComfySDKInfo.version matches tag $tag"
