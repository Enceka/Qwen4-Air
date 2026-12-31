#!/usr/bin/env bash
set -euo pipefail

# Builds the 16 GB-optimized Splash engine (elastic on-demand vision weights +
# PrefillArena/ExpertStore time-sharing + compact reserves) from the
# metal-16gb-opt branch using only Apple Command Line Tools (no full Xcode
# Metal compiler required; reuses Homebrew Splash's matching metallib).

SPLASH_REPO="${SPLASH_REPO:-https://github.com/Enceka/splash.git}"
SPLASH_BRANCH="${SPLASH_BRANCH:-metal-16gb-opt}"
SPLASH_BREW_PREFIX="${SPLASH_BREW_PREFIX:-/opt/homebrew/opt/splash}"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Library/Application Support/Qwen4-Air/engine}"
WORK_DIR="${WORK_DIR:-$HOME/Library/Caches/Qwen4-Air/splash-src}"

if [ ! -f "$SPLASH_BREW_PREFIX/libexec/engine/splash.metallib" ]; then
  echo "Error: Homebrew Splash runtime not found at $SPLASH_BREW_PREFIX" >&2
  echo "Install it first with: brew install incoai/tap/splash" >&2
  exit 1
fi

mkdir -p "$(dirname "$WORK_DIR")" "$INSTALL_DIR"

if [ -d "$WORK_DIR/.git" ]; then
  echo "Updating Splash source ($SPLASH_BRANCH)..."
  git -C "$WORK_DIR" fetch --depth 1 origin "$SPLASH_BRANCH"
  git -C "$WORK_DIR" checkout -B "$SPLASH_BRANCH" FETCH_HEAD
else
  echo "Cloning Splash ($SPLASH_BRANCH)..."
  git clone --depth 1 --branch "$SPLASH_BRANCH" "$SPLASH_REPO" "$WORK_DIR"
fi

echo "Building optimized splash C++ engine..."
NCPU="$(sysctl -n hw.ncpu)"
(
  cd "$WORK_DIR"
  make -j"$NCPU" build/engine/main.o build/engine/libsplash.a
  xcrun -sdk macosx clang++ -std=c++20 -O3 -mmacosx-version-min=26.4 \
    build/engine/main.o build/engine/libsplash.a \
    -framework Foundation -framework Metal -framework IOKit -framework IOSurface \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo \
    -o build/splash
)

cp -f "$WORK_DIR/build/splash" "$INSTALL_DIR/splash"
chmod +x "$INSTALL_DIR/splash"
ln -sf "$SPLASH_BREW_PREFIX/libexec/engine/splash.metallib" "$INSTALL_DIR/splash.metallib"
ln -sf "$SPLASH_BREW_PREFIX/libexec/engine/host-step.metallib" "$INSTALL_DIR/host-step.metallib"

echo ""
echo "Installed optimized Splash engine to:"
echo "  $INSTALL_DIR/splash"
echo "Qwen4 Air will automatically detect and use this engine on next launch."
