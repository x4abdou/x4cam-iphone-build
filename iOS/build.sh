#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
rustup target add aarch64-apple-ios
cargo build --locked --manifest-path ../link/Cargo.toml --release --target aarch64-apple-ios --target-dir ../link/target
mkdir -p Lib
cp ../link/target/aarch64-apple-ios/release/libx4link.a Lib/
xcodebuild -project X4Cam.xcodeproj -scheme X4Cam -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
dir=$(mktemp -d)
mkdir "$dir/Payload"
ditto build/Build/Products/Release-iphoneos/X4Cam.app "$dir/Payload/X4Cam.app"
ditto -c -k --keepParent "$dir/Payload" "$PWD/X4Cam.ipa"
