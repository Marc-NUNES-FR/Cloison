#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERIES_FILE="$REPO_ROOT/patches/series"
SUBST_SCRIPT="$REPO_ROOT/scripts/substitute_domains.py"
SUBST_RULES="$REPO_ROOT/config/common/domain_substitution.list"
SUBST_SCOPE="$REPO_ROOT/config/common/domain_scope.txt"
REQUIRE_SUBSTITUTION="${REQUIRE_SUBSTITUTION:-0}"
SKIP_IF_APPLIED=0
CHROMIUM_SRC=""

for arg in "$@"; do
  case "$arg" in
    --skip-if-applied) SKIP_IF_APPLIED=1 ;;
    -h|--help)
      echo "Usage: $0 [--skip-if-applied] /chemin/vers/chromium/src"
      exit 0
      ;;
    *)
      if [ -n "$CHROMIUM_SRC" ]; then
        echo "Erreur: argument inattendu '$arg'." >&2
        exit 1
      fi
      CHROMIUM_SRC="$arg"
      ;;
  esac
done

if [ -z "$CHROMIUM_SRC" ] || [ ! -d "$CHROMIUM_SRC" ]; then
  echo "Usage: $0 [--skip-if-applied] /chemin/vers/chromium/src" >&2
  exit 1
fi

if [ ! -f "$CHROMIUM_SRC/DEPS" ] || [ ! -d "$CHROMIUM_SRC/.git" ]; then
  echo "Erreur: '$CHROMIUM_SRC' ne ressemble pas à un checkout Chromium src/ valide." >&2
  exit 1
fi

STAMP_FILE="$CHROMIUM_SRC/.cloison_applied"
if [ -f "$STAMP_FILE" ]; then
  if [ "$SKIP_IF_APPLIED" -eq 1 ]; then
    echo "==> Patchs Cloison déjà appliqués ($(cat "$STAMP_FILE")), étape ignorée."
    exit 0
  fi
  echo "Erreur: patchs déjà appliqués ($STAMP_FILE présent)." >&2
  echo "Pour réinitialiser sans supprimer out/ :" >&2
  echo "  git -C \"$CHROMIUM_SRC\" checkout -- . && rm -f \"$STAMP_FILE\"" >&2
  exit 1
fi

if ! git -C "$CHROMIUM_SRC" diff --quiet || ! git -C "$CHROMIUM_SRC" diff --cached --quiet; then
  echo "Erreur: '$CHROMIUM_SRC' contient des modifications locales non commitées." >&2
  exit 1
fi

# 1. Appliquer patches/series EN PREMIER
APPLIED_COUNT=0
if [ -f "$SERIES_FILE" ]; then
  mapfile -t PATCH_FILES < <(sed 's/\r$//' "$SERIES_FILE" | grep -vE '^\s*(#|$)' || true)
  for patch in "${PATCH_FILES[@]}"; do
    PATCH_PATH="$REPO_ROOT/patches/$patch"
    if [ ! -f "$PATCH_PATH" ]; then
      echo "Erreur: patch introuvable '$PATCH_PATH'." >&2
      exit 1
    fi
    echo "==> [patch] $patch"
    git -C "$CHROMIUM_SRC" apply --whitespace=nowarn "$PATCH_PATH"
    APPLIED_COUNT=$((APPLIED_COUNT + 1))
  done
else
  echo "==> [patch] Aucun fichier patches/series trouvé (0 patch appliqué)."
fi

# 2. Exécuter la substitution .invalid EN SECOND
SUBST_DONE=0
if [ -f "$SUBST_SCRIPT" ] && [ -f "$SUBST_RULES" ] && [ -f "$SUBST_SCOPE" ]; then
  echo "==> [domains] Substitution ciblée vers .invalid..."
  python3 "$SUBST_SCRIPT" \
    --src "$CHROMIUM_SRC" \
    --rules "$SUBST_RULES" \
    --scope "$SUBST_SCOPE"
  SUBST_DONE=1
elif [ "$REQUIRE_SUBSTITUTION" -eq 1 ]; then
  echo "Erreur: substitute_domains.py ou ses fichiers de config sont manquants." >&2
  exit 1
else
  echo "==> [domains] Script/config de substitution absents, étape ignorée."
fi

TARGET_TAG="unknown"
[ -f "$REPO_ROOT/chromium_version.txt" ] && TARGET_TAG="$(tr -d '[:space:]' < "$REPO_ROOT/chromium_version.txt")"

printf 'version=%s patches=%d substitution=%d date=%s\n' \
  "$TARGET_TAG" "$APPLIED_COUNT" "$SUBST_DONE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  > "$STAMP_FILE"

echo "==> Terminé ($APPLIED_COUNT patchs appliqués, substitution=$SUBST_DONE)."
