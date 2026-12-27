#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Substitution déterministe d'endpoints réseau Chromium vers *.cloison.invalid."""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

ALLOWED_EXTENSIONS = {
    ".c",
    ".cc",
    ".cpp",
    ".gn",
    ".gni",
    ".grd",
    ".grdp",
    ".h",
    ".hh",
    ".idl",
    ".java",
    ".js",
    ".json",
    ".kt",
    ".m",
    ".mm",
    ".mojom",
    ".ts",
    ".xml",
}

ALWAYS_SKIP_DIRS = {".git", "__pycache__"}
MAX_FILE_BYTES = 5 * 1024 * 1024
INVALID_HOST_RE = re.compile(r"^[a-z0-9-]+(?:\.[a-z0-9-]+)*\.invalid$")


def load_scope(scope_path: Path) -> tuple[list[str], list[re.Pattern[str]]]:
    includes: list[str] = []
    excludes: list[re.Pattern[str]] = []

    for lineno, raw in enumerate(scope_path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("exclude:"):
            expr = line[len("exclude:") :].strip()
            try:
                excludes.append(re.compile(expr))
            except re.error as exc:
                raise ValueError(f"{scope_path}:{lineno}: regex exclude invalide: {exc}") from exc
        else:
            if line.startswith("include:"):
                line = line[len("include:") :].strip()
            rel = line.lstrip("./").lstrip("/").rstrip("/")
            if not rel or ".." in Path(rel).parts:
                raise ValueError(f"{scope_path}:{lineno}: chemin include invalide: '{line}'")
            includes.append(rel)

    return includes, excludes


def load_rules(rules_path: Path) -> list[tuple[str, re.Pattern[str], str]]:
    rules: list[tuple[str, re.Pattern[str], str]] = []

    for lineno, raw in enumerate(rules_path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "=>" not in line:
            raise ValueError(f"{rules_path}:{lineno}: séparateur '=>' manquant.")
        raw_pat, raw_repl = (part.strip() for part in line.split("=>", 1))
        if not raw_pat or not raw_repl:
            raise ValueError(f"{rules_path}:{lineno}: motif ou remplacement vide.")
        if not INVALID_HOST_RE.match(raw_repl):
            raise ValueError(
                f"{rules_path}:{lineno}: cible '{raw_repl}' refusée "
                "(doit être un nom d'hôte en minuscules terminant par '.invalid')."
            )
        try:
            compiled = re.compile(raw_pat)
        except re.error as exc:
            raise ValueError(f"{rules_path}:{lineno}: regex invalide: {exc}") from exc
        rules.append((raw_pat, compiled, raw_repl))

    # Interdire les substitutions chaînées (une cible ne doit correspondre à aucune règle)
    for _, _, repl in rules:
        for raw_pat, pat, _ in rules:
            if pat.search(repl):
                raise ValueError(
                    f"Règle dangereuse : la cible '{repl}' correspond au motif '{raw_pat}'."
                )

    return rules


def is_excluded(rel_posix: str, excludes: list[re.Pattern[str]]) -> bool:
    return any(pat.search(rel_posix) for pat in excludes)


def iter_candidate_files(
    src_root: Path, includes: list[str], excludes: list[re.Pattern[str]]
) -> list[Path]:
    seen: set[Path] = set()
    files: list[Path] = []

    for inc in includes:
        base_dir = src_root / inc
        if not base_dir.exists() or base_dir.is_symlink():
            print(f"[AVERT] Portée ignorée (absente ou symlink) : {inc}", file=sys.stderr)
            continue

        for root, dirnames, filenames in os.walk(base_dir, followlinks=False):
            root_path = Path(root)
            rel_dir = root_path.relative_to(src_root).as_posix()

            kept_dirs: list[str] = []
            for d in sorted(dirnames):
                if d in ALWAYS_SKIP_DIRS:
                    continue
                child_rel = d if rel_dir == "." else f"{rel_dir}/{d}"
                if child_rel == "out" or child_rel.startswith("out/"):
                    continue
                if (root_path / d).is_symlink():
                    continue
                if is_excluded(child_rel + "/", excludes):
                    continue
                kept_dirs.append(d)
            dirnames[:] = kept_dirs

            for fname in sorted(filenames):
                fpath = root_path / fname
                if fpath.is_symlink() or fpath.suffix.lower() not in ALLOWED_EXTENSIONS:
                    continue
                rel_posix = fpath.relative_to(src_root).as_posix()
                if is_excluded(rel_posix, excludes):
                    continue
                if fpath in seen:
                    continue
                seen.add(fpath)
                files.append(fpath)

    return files


def process_file(
    fpath: Path,
    rel_posix: str,
    rules: list[tuple[str, re.Pattern[str], str]],
    dry_run: bool,
    rule_hits: dict[str, int],
    findings: list[str],
) -> tuple[bool, bool]:
    """Retourne (fichier_modifié, ignoré_non_texte)."""
    try:
        if fpath.stat().st_size > MAX_FILE_BYTES:
            return False, True
        raw_bytes = fpath.read_bytes()
    except OSError as exc:
        print(f"[AVERT] Lecture impossible ({rel_posix}) : {exc}", file=sys.stderr)
        return False, True

    if b"\x00" in raw_bytes:
        return False, True

    try:
        text = raw_bytes.decode("utf-8")
    except UnicodeDecodeError:
        return False, True

    modified = False
    new_lines: list[str] = []

    for lineno, line in enumerate(text.splitlines(keepends=True), 1):
        updated = line
        for raw_pat, pat, repl in rules:
            updated, count = pat.subn(repl, updated)
            if count:
                rule_hits[raw_pat] += count
                modified = True
                snippet = line.strip()
                if len(snippet) > 160:
                    snippet = snippet[:157] + "..."
                findings.append(f"{rel_posix}:{lineno}: [{count}x] -> {repl} | {snippet}")
        new_lines.append(updated)

    if modified and not dry_run:
        fpath.write_bytes("".join(new_lines).encode("utf-8"))

    return modified, False


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Remplace les endpoints listés par des domaines *.cloison.invalid."
    )
    parser.add_argument("--src", required=True, type=Path, help="Chemin vers Chromium src/")
    parser.add_argument("--rules", required=True, type=Path, help="Fichier domain_substitution.list")
    parser.add_argument("--scope", required=True, type=Path, help="Fichier domain_scope.txt")
    parser.add_argument("--dry-run", action="store_true", help="N'écrit aucune modification")
    parser.add_argument("--report", type=Path, help="Écrit le détail des remplacements dans un fichier")
    parser.add_argument(
        "--strict-rules",
        action="store_true",
        help="Échoue si une règle ne produit aucune occurrence",
    )
    args = parser.parse_args()

    src_root = args.src.resolve()
    if not src_root.is_dir():
        print(f"Erreur: dossier Chromium introuvable: {src_root}", file=sys.stderr)
        return 1

    try:
        includes, excludes = load_scope(args.scope)
        rules = load_rules(args.rules)
    except (OSError, ValueError) as exc:
        print(f"Erreur de configuration: {exc}", file=sys.stderr)
        return 1

    if not includes or not rules:
        print("==> [domains] Portée ou liste de règles vide, aucune substitution effectuée.")
        return 0

    files = iter_candidate_files(src_root, includes, excludes)
    rule_hits = {raw_pat: 0 for raw_pat, _, _ in rules}
    findings: list[str] = []
    changed_files = 0
    skipped_files = 0

    for fpath in files:
        rel_posix = fpath.relative_to(src_root).as_posix()
        changed, skipped = process_file(
            fpath, rel_posix, rules, args.dry_run, rule_hits, findings
        )
        if changed:
            changed_files += 1
        if skipped:
            skipped_files += 1

    total_hits = sum(rule_hits.values())
    mode_label = "DRY-RUN" if args.dry_run else "APPLIQUÉ"
    print(
        f"==> [domains:{mode_label}] {len(files)} fichiers analysés, "
        f"{changed_files} fichiers modifiés, {total_hits} occurrences, "
        f"{skipped_files} ignorés (binaires/taille/encodage)."
    )

    zero_rules = [pat for pat, hits in rule_hits.items() if hits == 0]
    for pat in zero_rules:
        print(f"[AVERT] 0 occurrence pour la règle : {pat}", file=sys.stderr)

    if args.report:
        args.report.write_text("\n".join(findings) + ("\n" if findings else ""), encoding="utf-8")
        print(f"==> [domains] Rapport écrit : {args.report}")
    elif args.dry_run and findings:
        for entry in findings[:40]:
            print("  " + entry)
        if len(findings) > 40:
            print(f"  ... ({len(findings) - 40} lignes supplémentaires ; utilise --report)")

    if args.strict_rules and zero_rules:
        return 2

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
