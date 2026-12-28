#!/usr/bin/env bash
# Download the official Ubuntu 22.04 (jammy) amd64 cloud image and verify SHA256.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMG_DIR="$ROOT_DIR/images"
IMG_NAME="jammy-server-cloudimg-amd64.img"
BASE_URL="https://cloud-images.ubuntu.com/jammy/current"
IMG_PATH="$IMG_DIR/$IMG_NAME"

mkdir -p "$IMG_DIR"

if [ -f "$IMG_PATH" ]; then
    echo "[download] Base image already exists: $IMG_PATH"
    exit 0
fi

echo "[download] Fetching SHA256SUMS ..."
curl -fL --retry 3 "$BASE_URL/SHA256SUMS" -o "$IMG_DIR/SHA256SUMS"

echo "[download] Downloading $IMG_NAME (~700 MB) ..."
curl -fL --retry 3 -C - "$BASE_URL/$IMG_NAME" -o "$IMG_PATH.part"
mv "$IMG_PATH.part" "$IMG_PATH"

echo "[download] Verifying SHA256 ..."
(cd "$IMG_DIR" && grep " \*\?$IMG_NAME\$" SHA256SUMS | sha256sum -c -)

echo "[download] Done: $IMG_PATH"
