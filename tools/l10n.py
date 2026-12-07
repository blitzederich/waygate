#!/usr/bin/env python3
"""
Type-safe localization generator and validator for Waygate.

Source of truth (default language): Resources/en.lproj/Localizable.strings
Translations:                       Resources/<lang>.lproj/Localizable.strings
Generated Swift accessors:          Sources/Waygate/Strings.generated.swift

Usage:
  python3 tools/l10n.py           # validate catalogs and regenerate Swift file
  python3 tools/l10n.py --check   # validate catalogs and fail if Swift file is stale
"""

from __future__ import annotations

import argparse
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
RESOURCES_DIR = ROOT / "Resources"
DEFAULT_LANG = "en"
OUTPUT_SWIFT = ROOT / "Sources" / "Waygate" / "Strings.generated.swift"

TRIVIA_RE = re.compile(r"(?:\s+|//[^\n]*|/\*[\s\S]*?\*/)*")
ENTRY_RE = re.compile(r'("(?:[^"\\]|\\[\s\S])*")\s*=\s*("(?:[^"\\]|\\[\s\S])*")\s*;')
ESCAPE_RE = re.compile(r"\\(?:U[\da-fA-F]{4}|u\{[\da-fA-F]+\}|[\s\S])")
PARAMS_ANNOTATION_RE = re.compile(r"\bl10n-params:[ \t]*([^\n*]+)")
PLACEHOLDER_RE = re.compile(r"%%|%(?:(\d+)\$)?(lld|ld|d|f|@)|%[^\s%]*|%")
IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")

SWIFT_KEYWORDS = frozenset(
    """
    Any Self Type Protocol actor as associatedtype async await break case catch class continue
    convenience default defer deinit didSet do dynamic else enum extension fallthrough false
    fileprivate final for func get guard if import in indirect infix init inout internal is
    isolated lazy let mutating nil nonisolated nonmutating open operator optional override
    package postfix precedencegroup prefix private protocol public repeat required rethrows
    return self set some static struct subscript super switch throws throw true try typealias
    unowned var weak where while willSet
    """.split()
)

SWIFT_ESCAPES = {
    "\\": "\\\\",
    '"': '\\"',
    "\n": "\\n",
    "\r": "\\r",
    "\t": "\\t",
}


class L10nError(ValueError):
    pass


@dataclass(frozen=True)
class Param:
    spec: str          # "@", "d", "ld", "lld", "f"
    swift_type: str    # "String", "Int", "Double"
    label: str | None  # optional argument label from l10n-params


@dataclass(frozen=True)
class Entry:
    key: str
    value: str
    line: int
    params: tuple[Param, ...]


def decode_strings_literal(raw: str, path: Path, line: int) -> str:
    def repl(match: re.Match[str]) -> str:
        seq = match.group(0)[1:]
        if seq == "n":
            return "\n"
        if seq == "r":
            return "\r"
        if seq == "t":
            return "\t"
        if seq in ('"', "\\", "'"):
            return seq
        if seq.startswith("U") and len(seq) == 5:
            return chr(int(seq[1:], 16))
        if seq.startswith("u{") and seq.endswith("}"):
            return chr(int(seq[2:-1], 16))
        raise L10nError(f"{path}:{line}: unsupported escape sequence \\{seq}")

    return ESCAPE_RE.sub(repl, raw)


def parse_placeholders(value: str, path: Path, line: int, key: str) -> list[str]:
    """
    Returns ordered list of specifier types by 1-based parameter index:
    e.g. ["@", "d"] for "%1$@ (%2$d)" or "%@ (%d)".
    """
    positional: dict[int, str] = {}
    implicit: list[str] = []
    for match in PLACEHOLDER_RE.finditer(value):
        token = match.group(0)
        if token == "%%":
            continue
        pos_str, spec = match.group(1), match.group(2)
        if spec is None:
            raise L10nError(f"{path}:{line}: unsupported format specifier {token!r} in key {key!r}")
        if pos_str is not None:
            pos = int(pos_str)
            if pos < 1:
                raise L10nError(f"{path}:{line}: invalid positional placeholder {token!r} in key {key!r}")
            if pos in positional and positional[pos] != spec:
                raise L10nError(
                    f"{path}:{line}: conflicting types for positional argument {pos} in key {key!r}"
                )
            positional[pos] = spec
        else:
            implicit.append(spec)

    if positional and implicit:
        raise L10nError(
            f"{path}:{line}: do not mix positional (%1$@) and non-positional (%@) placeholders in key {key!r}"
        )

    if positional:
        max_pos = max(positional)
        result: list[str] = []
        for idx in range(1, max_pos + 1):
            if idx not in positional:
                raise L10nError(
                    f"{path}:{line}: missing positional placeholder %{idx}$ in key {key!r}"
                )
            result.append(positional[idx])
        return result
    return implicit


def spec_to_swift_type(spec: str) -> str:
    if spec == "@":
        return "String"
    if spec in ("d", "ld", "lld"):
        return "Int"
    if spec == "f":
        return "Double"
    raise L10nError(f"unsupported specifier: {spec}")


def parse_catalog(path: Path) -> dict[str, Entry]:
    try:
        text = path.read_text(encoding="utf-8")
    except UnicodeDecodeError as exc:
        raise L10nError(f"{path}:1: expected UTF-8 .strings file") from exc

    if text.startswith("\ufeff"):
        text = text[1:]

    entries: dict[str, Entry] = {}
    offset = 0
    line = 1
    while offset < len(text):
        trivia = TRIVIA_RE.match(text, offset)
        assert trivia is not None
        trivia_text = trivia.group(0)
        line += trivia_text.count("\n")
        offset = trivia.end()
        if offset == len(text):
            break
        match = ENTRY_RE.match(text, offset)
        if match is None:
            snippet = text[offset : offset + 40].splitlines()[0]
            raise L10nError(f"{path}:{line}: syntax error near {snippet!r}")

        key = decode_strings_literal(match.group(1)[1:-1], path, line)
        value = decode_strings_literal(match.group(2)[1:-1], path, line)
        if key in entries:
            raise L10nError(f"{path}:{line}: duplicate key {key!r} (previously at line {entries[key].line})")

        specs = parse_placeholders(value, path, line, key)
        # Only inspect comments directly attached to this entry (not separated by a blank line).
        attached_trivia = re.split(r"\n[ \t]*\n", trivia_text)[-1]
        ann_matches = PARAMS_ANNOTATION_RE.findall(attached_trivia)
        labels: list[str | None] = [None] * len(specs)
        if ann_matches:
            raw_labels = [part.strip() for part in ann_matches[-1].split(",") if part.strip()]
            if len(raw_labels) != len(specs):
                raise L10nError(
                    f"{path}:{line}: l10n-params has {len(raw_labels)} label(s), "
                    f"but key {key!r} has {len(specs)} placeholder(s)"
                )
            for idx, lbl in enumerate(raw_labels):
                if lbl == "_":
                    labels[idx] = None
                else:
                    if not IDENT_RE.match(lbl):
                        raise L10nError(f"{path}:{line}: invalid l10n-params label {lbl!r} for key {key!r}")
                    labels[idx] = lbl

        params = tuple(Param(spec=s, swift_type=spec_to_swift_type(s), label=l) for s, l in zip(specs, labels))
        entries[key] = Entry(key=key, value=value, line=line, params=params)
        line += match.group(0).count("\n")
        offset = match.end()

    return entries


def camel_part(segment: str, *, capitalize_first: bool) -> str:
    if not segment:
        return ""
    if capitalize_first:
        return segment[0].upper() + segment[1:]
    return segment[0].lower() + segment[1:]


def split_key(key: str, path: Path, line: int) -> tuple[str, str]:
    parts = key.split(".")
    if len(parts) < 2 or any(not p for p in parts):
        raise L10nError(f"{path}:{line}: key {key!r} must use dot notation '<namespace>.<name>'")
    namespace = camel_part(parts[0], capitalize_first=False)
    member = camel_part(parts[1], capitalize_first=False) + "".join(
        camel_part(p, capitalize_first=True) for p in parts[2:]
    )
    if not IDENT_RE.match(namespace) or not IDENT_RE.match(member):
        raise L10nError(f"{path}:{line}: key {key!r} produces invalid Swift identifier '{namespace}.{member}'")
    return namespace, member


def escape_swift_ident(ident: str) -> str:
    return f"`{ident}`" if ident in SWIFT_KEYWORDS else ident


def swift_string_literal(value: str) -> str:
    out = []
    for ch in value:
        if ch in SWIFT_ESCAPES:
            out.append(SWIFT_ESCAPES[ch])
        elif ord(ch) < 32:
            out.append(f"\\u{{{ord(ch):x}}}")
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


def render_arg_pass(index: int, param: Param) -> str:
    local = f"p{index}"
    if param.spec == "d":
        return f"Int32(clamping: {local})"
    if param.spec in ("ld", "lld"):
        return f"Int64({local})"
    return local


def render_swift(base_entries: dict[str, Entry], base_path: Path) -> str:
    grouped: dict[str, list[tuple[str, Entry]]] = defaultdict(list)
    seen_ids: dict[tuple[str, str], str] = {}

    for key in sorted(base_entries):
        entry = base_entries[key]
        ns, member = split_key(key, base_path, entry.line)
        if (ns, member) in seen_ids:
            raise L10nError(
                f"{base_path}:{entry.line}: key {key!r} collides with {seen_ids[(ns, member)]!r} "
                f"on Swift identifier L.{ns}.{member}"
            )
        seen_ids[(ns, member)] = key
        grouped[ns].append((member, entry))

    lines: list[str] = [
        "// Generated by tools/l10n.py from Resources/en.lproj/Localizable.strings.",
        "// Do not edit manually; run `python3 tools/l10n.py` after changing .strings files.",
        "",
        "import Foundation",
        "",
        "enum L {",
    ]

    for ns_idx, ns in enumerate(sorted(grouped)):
        if ns_idx > 0:
            lines.append("")
        lines.append(f"    enum {escape_swift_ident(ns)} {{")
        for member, entry in sorted(grouped[ns], key=lambda item: item[0]):
            ident = escape_swift_ident(member)
            key_lit = swift_string_literal(entry.key)
            val_lit = swift_string_literal(entry.value)
            if not entry.params:
                lines.append(
                    f"        static var {ident}: String {{ "
                    f"LocalizationRuntime.string({key_lit}, default: {val_lit}) }}"
                )
            else:
                sig_parts = []
                arg_parts = []
                for idx, param in enumerate(entry.params, start=1):
                    label = escape_swift_ident(param.label) if param.label else "_"
                    sig_parts.append(f"{label} p{idx}: {param.swift_type}")
                    arg_parts.append(render_arg_pass(idx, param))
                sig = ", ".join(sig_parts)
                args = ", ".join(arg_parts)
                lines.append(
                    f"        static func {ident}({sig}) -> String {{ "
                    f"LocalizationRuntime.format({key_lit}, default: {val_lit}, {args}) }}"
                )
        lines.append("    }")

    lines.append("}")
    lines.append("")
    return "\n".join(lines)


def validate_translations(base_entries: dict[str, Entry]) -> list[str]:
    errors: list[str] = []
    lproj_dirs = sorted(RESOURCES_DIR.glob("*.lproj"))
    for lproj in lproj_dirs:
        lang = lproj.name.removesuffix(".lproj")
        if lang == DEFAULT_LANG:
            continue
        catalog_path = lproj / "Localizable.strings"
        if not catalog_path.is_file():
            errors.append(f"missing {catalog_path.relative_to(ROOT)}")
            continue
        try:
            trans = parse_catalog(catalog_path)
        except L10nError as exc:
            errors.append(str(exc))
            continue

        missing = sorted(set(base_entries) - set(trans))
        extra = sorted(set(trans) - set(base_entries))
        if missing:
            sample = ", ".join(missing[:10])
            suffix = f" (+{len(missing) - 10} more)" if len(missing) > 10 else ""
            errors.append(f"{catalog_path.relative_to(ROOT)}: missing {len(missing)} key(s): {sample}{suffix}")
        if extra:
            sample = ", ".join(extra[:10])
            suffix = f" (+{len(extra) - 10} more)" if len(extra) > 10 else ""
            errors.append(f"{catalog_path.relative_to(ROOT)}: unknown {len(extra)} key(s): {sample}{suffix}")

        for key in sorted(set(base_entries) & set(trans)):
            base_specs = [p.spec for p in base_entries[key].params]
            trans_specs = [p.spec for p in trans[key].params]
            if base_specs != trans_specs:
                errors.append(
                    f"{catalog_path.relative_to(ROOT)}:{trans[key].line}: placeholder mismatch for {key!r}: "
                    f"expected {base_specs}, got {trans_specs}"
                )
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate and validate Waygate localizations.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Validate catalogs and fail if Sources/Waygate/Strings.generated.swift is out of date.",
    )
    args = parser.parse_args()

    base_path = RESOURCES_DIR / f"{DEFAULT_LANG}.lproj" / "Localizable.strings"
    if not base_path.is_file():
        print(f"error: base catalog not found: {base_path.relative_to(ROOT)}", file=sys.stderr)
        return 1

    try:
        base_entries = parse_catalog(base_path)
    except L10nError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    errors = validate_translations(base_entries)
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    try:
        rendered = render_swift(base_entries, base_path)
    except L10nError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.check:
        if not OUTPUT_SWIFT.is_file() or OUTPUT_SWIFT.read_text(encoding="utf-8") != rendered:
            print(
                f"error: {OUTPUT_SWIFT.relative_to(ROOT)} is out of date. Run `python3 tools/l10n.py`.",
                file=sys.stderr,
            )
            return 1
        print(f"l10n: ok ({len(base_entries)} keys verified)")
        return 0

    existing = OUTPUT_SWIFT.read_text(encoding="utf-8") if OUTPUT_SWIFT.is_file() else None
    if existing != rendered:
        OUTPUT_SWIFT.write_text(rendered, encoding="utf-8")
        print(f"l10n: generated {OUTPUT_SWIFT.relative_to(ROOT)} ({len(base_entries)} keys)")
    else:
        print(f"l10n: up to date ({len(base_entries)} keys)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
