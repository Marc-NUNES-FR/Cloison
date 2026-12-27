#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROMIUM_REPO="${CHROMIUM_REPO:-https://chromium.googlesource.com/chromium/src.git}"
TARGET_TAG="${1:-$(tr -d '[:space:]' < "$REPO_ROOT/chromium_version.txt")}"
WORKDIR="${WORKDIR:-/tmp/chromium-sparse}"
WATCHED_HEADERS="$REPO_ROOT/config/common/watched_headers.txt"
SERIES_FILE="$REPO_ROOT/patches/series"
HEADER_HASH_OUT="${HEADER_HASH_OUT:-/tmp/watched_headers.sha256}"

PATCH_FILES=()
if [ -f "$SERIES_FILE" ]; then
  mapfile -t PATCH_FILES < <(sed 's/\r$//' "$SERIES_FILE" | grep -vE '^\s*(#|$)' || true)
fi

TMP_PATHS="$(mktemp)"
PATCH_ERR="$(mktemp)"
trap 'rm -f "$TMP_PATHS" "$PATCH_ERR"' EXIT

if [ "${#PATCH_FILES[@]}" -gt 0 ]; then
  for patch in "${PATCH_FILES[@]}"; do
    [ -f "$REPO_ROOT/patches/$patch" ] || { echo "Patch manquant: patches/$patch" >&2; exit 1; }
    sed 's/\r$//' "$REPO_ROOT/patches/$patch" \
      | grep -E '^(---|\+\+\+) [ab]/' \
      | sed -E 's/^(---|\+\+\+) [ab]\///; s/\t.*$//' \
      | grep -v '^/dev/null$' \
      | sed -E 's|^/?|/|' >> "$TMP_PATHS" || true
  done
fi

if [ -f "$WATCHED_HEADERS" ]; then
  sed 's/\r$//' "$WATCHED_HEADERS" \
    | grep -vE '^\s*(#|$)' \
    | sed -E 's|^\./||; s|^/?|/|' >> "$TMP_PATHS" || true
fi

sort -u "$TMP_PATHS" -o "$TMP_PATHS"

if [ ! -s "$TMP_PATHS" ]; then
  echo "Aucun patch ni en-tête surveillé défini pour le moment."
  exit 0
fi

echo "==> Récupération sparse de Chromium $TARGET_TAG ($(wc -l < "$TMP_PATHS") chemins)..."
rm -rf "$WORKDIR"
git clone --depth 1 --filter=blob:none --no-checkout \
  --branch "$TARGET_TAG" "$CHROMIUM_REPO" "$WORKDIR"

git -C "$WORKDIR" sparse-checkout init --no-cone
git -C "$WORKDIR" sparse-checkout set --stdin < "$TMP_PATHS"
git -C "$WORKDIR" checkout --quiet "$TARGET_TAG"

FAILED=0

# Empreintes des en-têtes upstream AVANT application des patchs (évite les faux positifs)
if [ -f "$WATCHED_HEADERS" ]; then
  : > "$HEADER_HASH_OUT"
  HEADER_COUNT=0
  while IFS= read -r hdr || [ -n "$hdr" ]; do
    hdr="${hdr%$'\r'}"
    [[ -z "$hdr" || "$hdr" =~ ^# ]] && continue
    hdr="${hdr#./}"
    hdr="${hdr#/}"
    HEADER_COUNT=$((HEADER_COUNT + 1))
    if [ -f "$WORKDIR/$hdr" ]; then
      (cd "$WORKDIR" && sha256sum "$hdr") >> "$HEADER_HASH_OUT"
    else
      echo "[ABSENT]  $hdr  <-- fichier déplacé ou supprimé !"
      FAILED=1
    fi
  done < "$WATCHED_HEADERS"
  if [ "$HEADER_COUNT" -gt 0 ]; then
    echo "==> Empreintes des en-têtes upstream ($TARGET_TAG) :"
    cat "$HEADER_HASH_OUT"
  else
    rm -f "$HEADER_HASH_OUT"
  fi
fi

# Application séquentielle (évite les faux conflits entre patchs dépendants)
if [ "${#PATCH_FILES[@]}" -gt 0 ]; then
  for patch in "${PATCH_FILES[@]}"; do
    if git -C "$WORKDIR" apply "$REPO_ROOT/patches/$patch" 2>"$PATCH_ERR"; then
      echo "[OK]      $patch"
    else
      echo "[CONFLIT] $patch"
      cat "$PATCH_ERR"
      FAILED=1
    fi
  done
fi

exit "$FAILED"
