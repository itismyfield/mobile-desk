#!/bin/sh
set -eu
output=${1:-${BUILT_PRODUCTS_DIR:-}}
: "${output:?Set BUILT_PRODUCTS_DIR or pass an output directory}"
mkdir -p "$output"
output=$(cd "$output" && pwd)
cd "$(dirname "$0")"
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
target="arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET:-27.0}"
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1 GOWORK=off
CC=$(xcrun --sdk iphoneos --find clang)
export CC
export CGO_CFLAGS="-isysroot $sdk -target $target -fapplication-extension"
export CGO_LDFLAGS="-isysroot $sdk -target $target"
tags=ts_omit_debugeventbus,ts_omit_cliconndiag,ts_omit_hujsonconf,ts_omit_logtail,ts_omit_netlog
go build -mod=readonly -trimpath -buildvcs=false -tags="$tags" -buildmode=c-archive \
    -ldflags='-s -w' -o "$output/RouteEngine.a" ./cmd/archive
cp cmd/archive/bridge.h "$output/"
