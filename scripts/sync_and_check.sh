#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHROMIUM_REPO="${CHROMIUM_REPO:-https://chromium.googlesource.com/chromium/src.git}"
GITILES_BASE="${GITILES_BASE:-${CHROMIUM_REPO%.git}}"
GITILES_BASE="${GITILES_BASE%/}"
TARGET_TAG="${1:-$(tr -d '[:space:]' < "$REPO_ROOT/chromium_version.txt")}"
FETCH_MODE="${FETCH_MODE:-gitiles}"
WORKDIR="${WORKDIR:-/tmp/chromium-sparse}"
WATCHED_HEADERS="$REPO_ROOT/config/common/watched_headers.txt"
SERIES_FILE="$REPO_ROOT/patches/series"
HEADER_HASH_OUT="${HEADER_HASH_OUT:-/tmp/watched_headers.sha256}"

if [ -z "$TARGET_TAG" ]; then
  echo "Version Chromium cible vide." >&2
  exit 1
fi

if [[ "$FETCH_MODE" != "gitiles" && "$FETCH_MODE" != "sparse" ]]; then
  echo "FETCH_MODE invalide : '$FETCH_MODE' (attendu : gitiles ou sparse)." >&2
  exit 1
fi

PATCH_FILES=()
if [ -f "$SERIES_FILE" ]; then
  mapfile -t PATCH_FILES < <(
    sed -e 's/\r$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$SERIES_FILE" \
      | grep -vE '^(#|$)' || true
  )
fi

HEADER_PATHS=()
if [ -f "$WATCHED_HEADERS" ]; then
  while IFS= read -r hdr || [ -n "$hdr" ]; do
    hdr="${hdr%$'\r'}"
    hdr="${hdr#"${hdr%%[![:space:]]*}"}"
    hdr="${hdr%"${hdr##*[![:space:]]}"}"
    [[ -z "$hdr" || "$hdr" =~ ^# ]] && continue
    hdr="${hdr#./}"
    hdr="${hdr#/}"
    if [[ "$hdr" =~ (^|/)\.\.(/|$) || "$hdr" == -* ]]; then
      echo "Chemin d'en-tête invalide : '$hdr'" >&2
      exit 1
    fi
    HEADER_PATHS+=("$hdr")
  done < "$WATCHED_HEADERS"
fi

TMP_DIR="$(mktemp -d)"
PATCH_ERR="$TMP_DIR/patch.err"
TMP_B64="$TMP_DIR/file.b64"
TMP_PATHS="$TMP_DIR/sparse_paths.txt"
trap 'rm -rf "$TMP_DIR"' EXIT

PATCH_OLD_PATHS=()
PATCH_NEW_PATHS=()
if [ "${#PATCH_FILES[@]}" -gt 0 ]; then
  for patch in "${PATCH_FILES[@]}"; do
    patch_file="$REPO_ROOT/patches/$patch"
    [ -f "$patch_file" ] || { echo "Patch manquant: patches/$patch" >&2; exit 1; }

    while IFS= read -r p || [ -n "$p" ]; do
      [ "$p" = "/dev/null" ] && continue
      p="${p#./}"
      p="${p#/}"
      if [[ "$p" =~ (^|/)\.\.(/|$) || "$p" == -* ]]; then
        echo "Chemin de patch invalide dans $patch : '$p'" >&2
        exit 1
      fi
      PATCH_OLD_PATHS+=("$p")
    done < <(
      sed 's/\r$//' "$patch_file" \
        | grep -E '^--- a/' \
        | sed -E 's/^--- a\///; s/\t.*$//' || true
    )

    while IFS= read -r p || [ -n "$p" ]; do
      [ "$p" = "/dev/null" ] && continue
      p="${p#./}"
      p="${p#/}"
      if [[ "$p" =~ (^|/)\.\.(/|$) || "$p" == -* ]]; then
        echo "Chemin de patch invalide dans $patch : '$p'" >&2
        exit 1
      fi
      PATCH_NEW_PATHS+=("$p")
    done < <(
      sed 's/\r$//' "$patch_file" \
        | grep -E '^\+\+\+ b/' \
        | sed -E 's/^\+\+\+ b\///; s/\t.*$//' || true
    )
  done
fi

declare -A IS_HEADER=()
declare -A IS_PATCH_OLD=()
declare -A ALL_PATHS_MAP=()

if [ "${#HEADER_PATHS[@]}" -gt 0 ]; then
  for p in "${HEADER_PATHS[@]}"; do
    IS_HEADER["$p"]=1
    ALL_PATHS_MAP["$p"]=1
  done
fi
if [ "${#PATCH_OLD_PATHS[@]}" -gt 0 ]; then
  for p in "${PATCH_OLD_PATHS[@]}"; do
    IS_PATCH_OLD["$p"]=1
    ALL_PATHS_MAP["$p"]=1
  done
fi
if [ "${#PATCH_NEW_PATHS[@]}" -gt 0 ]; then
  for p in "${PATCH_NEW_PATHS[@]}"; do
    ALL_PATHS_MAP["$p"]=1
  done
fi

if [ "${#ALL_PATHS_MAP[@]}" -eq 0 ]; then
  echo "Aucun patch ni en-tête surveillé défini pour le moment."
  exit 0
fi

mapfile -t UNIQUE_PATHS < <(printf '%s\n' "${!ALL_PATHS_MAP[@]}" | sort)

url_encode_path() {
  local raw="$1"
  if [[ "$raw" =~ ^[A-Za-z0-9._/-]+$ ]]; then
    printf '%s' "$raw"
  else
    python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe="/"), end="")' "$raw"
  fi
}

fetch_gitiles() {
  local gitiles_ref="$TARGET_TAG"
  if [[ "$gitiles_ref" != refs/* ]]; then
    gitiles_ref="refs/tags/$gitiles_ref"
  fi

  echo "==> Récupération Gitiles de Chromium $TARGET_TAG (${#UNIQUE_PATHS[@]} chemins)..."
  rm -rf "$WORKDIR"
  mkdir -p "$WORKDIR"
  git -C "$WORKDIR" init --quiet

  local rel encoded url http_code dest curl_rc
  for rel in "${UNIQUE_PATHS[@]}"; do
    encoded="$(url_encode_path "$rel")"
    url="${GITILES_BASE}/+/${gitiles_ref}/${encoded}?format=TEXT"

    set +e
    http_code="$(curl -sS -L --retry 3 --retry-delay 2 --retry-connrefused --max-time 30 \
      -w '%{http_code}' -o "$TMP_B64" "$url")"
    curl_rc=$?
    set -e

    if [ "$curl_rc" -ne 0 ]; then
      echo "[ERREUR]  Échec réseau (curl=$curl_rc) pour $rel ($url)" >&2
      exit 1
    fi

    case "$http_code" in
      200)
        dest="$WORKDIR/$rel"
        mkdir -p "$(dirname "$dest")"
        if ! base64 -d "$TMP_B64" > "$dest"; then
          echo "[ERREUR]  Décodage base64 impossible pour $rel" >&2
          exit 1
        fi
        ;;
      404)
        # Pour un fichier uniquement créé (+++ b/ sans --- a/ ni surveillance .h), 404 est attendu
        if [ -n "${IS_HEADER[$rel]:-}" ] || [ -n "${IS_PATCH_OLD[$rel]:-}" ]; then
          continue
        fi
        ;;
      *)
        echo "[ERREUR]  Réponse HTTP $http_code pour $rel ($url)" >&2
        exit 1
        ;;
    esac
  done
}

fetch_sparse() {
  echo "==> Récupération sparse de Chromium $TARGET_TAG (${#UNIQUE_PATHS[@]} chemins)..."
  printf '/%s\n' "${UNIQUE_PATHS[@]}" > "$TMP_PATHS"

  rm -rf "$WORKDIR"
  git clone --depth 1 --filter=blob:none --no-checkout \
    --branch "$TARGET_TAG" "$CHROMIUM_REPO" "$WORKDIR"

  git -C "$WORKDIR" sparse-checkout init --no-cone
  git -C "$WORKDIR" sparse-checkout set --stdin < "$TMP_PATHS"
  git -C "$WORKDIR" checkout --quiet "$TARGET_TAG"
}

if [ "$FETCH_MODE" = "gitiles" ]; then
  fetch_gitiles
else
  fetch_sparse
fi

FAILED=0

# Empreintes des en-têtes upstream AVANT application des patchs (évite les faux positifs)
if [ "${#HEADER_PATHS[@]}" -gt 0 ]; then
  : > "$HEADER_HASH_OUT"
  for hdr in "${HEADER_PATHS[@]}"; do
    if [ -f "$WORKDIR/$hdr" ]; then
      (cd "$WORKDIR" && sha256sum "$hdr") >> "$HEADER_HASH_OUT"
    else
      echo "[ABSENT]  $hdr  <-- fichier déplacé/supprimé (ou tag $TARGET_TAG inexistant) !"
      FAILED=1
    fi
  done
  echo "==> Empreintes des en-têtes upstream ($TARGET_TAG) :"
  cat "$HEADER_HASH_OUT"
else
  rm -f "$HEADER_HASH_OUT"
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
