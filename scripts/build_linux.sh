#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${OUT_DIR:-out/Default}"
AUDIT_FILE="${AUDIT_FILE:-/tmp/gn_audit.txt}"
USE_CC_WRAPPER="${USE_CC_WRAPPER:-auto}"   # auto | none | sccache | ccache
GEN_ONLY=0
SKIP_PATCHES=0
CHROMIUM_SRC=""

for arg in "$@"; do
  case "$arg" in
    --gen-only) GEN_ONLY=1 ;;
    --skip-patches) SKIP_PATCHES=1 ;;
    -h|--help)
      echo "Usage: $0 [--gen-only] [--skip-patches] /chemin/vers/chromium/src"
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
  echo "Usage: $0 [--gen-only] [--skip-patches] /chemin/vers/chromium/src" >&2
  exit 1
fi

command -v gn >/dev/null 2>&1 || { echo "Erreur: 'gn' introuvable (ajoute depot_tools au PATH)." >&2; exit 1; }
if [ "$GEN_ONLY" -eq 0 ]; then
  command -v autoninja >/dev/null 2>&1 || { echo "Erreur: 'autoninja' introuvable (ajoute depot_tools au PATH)." >&2; exit 1; }
fi

BASE_GN="$REPO_ROOT/config/common/args.base.gn"
LINUX_GN="$REPO_ROOT/config/linux/args.gn"
[ -f "$BASE_GN" ] || { echo "Erreur: '$BASE_GN' manquant." >&2; exit 1; }
[ -f "$LINUX_GN" ] || { echo "Erreur: '$LINUX_GN' manquant." >&2; exit 1; }

# 1. Appliquer patchs + substitution .invalid (idempotent si déjà fait)
if [ "$SKIP_PATCHES" -eq 0 ]; then
  "$REPO_ROOT/scripts/apply_patches.sh" --skip-if-applied "$CHROMIUM_SRC"
fi

# 2. Fusionner args.base.gn + linux/args.gn (sans import("//cloison/..."))
mkdir -p "$CHROMIUM_SRC/$OUT_DIR"
DEST_GN="$CHROMIUM_SRC/$OUT_DIR/args.gn"
{
  echo "# Généré automatiquement par scripts/build_linux.sh — ne pas éditer ici."
  echo ""
  echo "# --- config/common/args.base.gn ---"
  cat "$BASE_GN"
  echo ""
  echo "# --- config/linux/args.gn ---"
  cat "$LINUX_GN"
} > "$DEST_GN"

# 3. Cache compilateur optionnel
case "$USE_CC_WRAPPER" in
  auto)
    if command -v sccache >/dev/null 2>&1; then
      printf '\ncc_wrapper = "sccache"\n' >> "$DEST_GN"
    elif command -v ccache >/dev/null 2>&1; then
      printf '\ncc_wrapper = "ccache"\n' >> "$DEST_GN"
    fi
    ;;
  sccache|ccache)
    command -v "$USE_CC_WRAPPER" >/dev/null 2>&1 || { echo "Erreur: '$USE_CC_WRAPPER' introuvable." >&2; exit 1; }
    printf '\ncc_wrapper = "%s"\n' "$USE_CC_WRAPPER" >> "$DEST_GN"
    ;;
  none) ;;
  *)
    echo "Erreur: USE_CC_WRAPPER invalide ('$USE_CC_WRAPPER')." >&2
    exit 1
    ;;
esac

# 4. Générer Ninja en refusant tout drapeau GN obsolète ou inconnu
echo "==> gn gen $OUT_DIR --fail-on-unused-args"
(cd "$CHROMIUM_SRC" && gn gen "$OUT_DIR" --fail-on-unused-args)

# 5. Exporter la liste réelle des drapeaux sensibles du tag Chromium courant
(cd "$CHROMIUM_SRC" && gn args "$OUT_DIR" --list --short \
  | grep -iE 'google|safe_browsing|reporting|optim|privacy|sandbox|variation|mdns|widevine|extension' \
  > "$AUDIT_FILE" || true)
echo "==> Audit GN exporté : $AUDIT_FILE ($(wc -l < "$AUDIT_FILE") lignes)"

if [ "$GEN_ONLY" -eq 1 ]; then
  echo "==> Mode --gen-only terminé."
  exit 0
fi

echo "==> Compilation de la cible 'chrome'..."
(cd "$CHROMIUM_SRC" && autoninja -C "$OUT_DIR" chrome)
