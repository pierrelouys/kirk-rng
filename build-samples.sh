#!/bin/bash
# Clean-builds both variants (PSPLink PRX and standalone EBOOT) into separate
# build trees, optionally copying usbhostfs_pc* next to the PSPLink build.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

USBHOSTFS=""
for f in "$SCRIPT_DIR"/usbhostfs_pc*; do
  if [ -f "$f" ]; then
    USBHOSTFS="$f"
    break
  fi
done

build_variant() {
  local NAME="$1" FLAG="$2"
  local BUILD_DIR="$SCRIPT_DIR/build-$NAME"

  echo ">>> $NAME"

  if [ -d "$BUILD_DIR" ]; then
    echo "  Removing $BUILD_DIR"
    rm -rf "$BUILD_DIR"
  fi

  mkdir -p "$BUILD_DIR"

  if [ "$NAME" = "psplink" ] && [ -n "$USBHOSTFS" ]; then
    echo "  Copying $(basename "$USBHOSTFS") to $BUILD_DIR"
    cp "$USBHOSTFS" "$BUILD_DIR/"
  fi

  cd "$BUILD_DIR" || return
  cmake "$FLAG" .. && make
  cd "$SCRIPT_DIR"

  echo ""
}

build_variant psplink    -DBUILD_PSPLINK=ON
build_variant standalone -DBUILD_STANDALONE=ON
