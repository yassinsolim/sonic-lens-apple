#!/bin/bash
# Compiles the kernels with warnings as errors into one .metallib per Apple SDK.
# Usage: Scripts/build-metallib.sh [output directory]
set -euo pipefail

cd "$(dirname "$0")/.."
source=Sources/SonicLensShaders/Shaders/AudioDSP.metal
output=${1:-build/metallib}
mkdir -p "$output"

build() {
    local sdk=$1 target=$2
    xcrun -sdk "$sdk" metal -std=metal3.0 -target "$target" -Wall -Wextra -Werror -fno-fast-math \
        -c "$source" -o "$output/AudioDSP-$sdk.air"
    xcrun -sdk "$sdk" metallib "$output/AudioDSP-$sdk.air" -o "$output/SonicLens-$sdk.metallib"
    echo "Built $output/SonicLens-$sdk.metallib"
}

build macosx air64-apple-macos14.0
build iphoneos air64-apple-ios17.0
