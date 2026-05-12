#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
cmake -S . -B build -G Xcode
cmake --build build --config Debug
open build/Debug/MetalCMakeDemoSwift.app#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
cmake -S . -B build -G Xcode
cmake --build build --config Debug
open build/Debug/MetalCMakeDemoSwift.app