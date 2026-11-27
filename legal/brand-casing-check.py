#!/usr/bin/env python3
"""Check a repo's tracked text for the framework name in the wrong casing.

Standard library only, Python 3.11+. Report only: it reads tracked files and never
edits anything. Rule: natabula docs/PUBLIC-COPY-STANDARD.md §2 "Names" and its
casing coverage, the same rule as flaitron's own brand_casing drift check. The
business is FLAITRON (all capitals) and the framework is flaitron (lowercase); any
other casing of the standalone name is a hit. A name joined to other word characters
is an identifier, not a hit. A line marked `brand-casing: fixture` (a test input) is
exempt; a backticked mention of the marker is prose naming it, not a mark.

Params: legal/brand-casing.json, {"schema": 1, "visitor": [...]}, lists the paths
that hold visitor copy: a file, a directory (everything under it) or a glob, where *
also crosses /, relative to the repo root; one that matches no tracked file, or that
names the root itself (".", "./"), every file ("*", "**") or an absolute path, is an
error. Every tracked text file is read except under .flaitron/; build output is not,
so visitor text is checked at its source. Each hit prints as CLASS repo:path:line:
text, where CLASS is
  visitor  in a visitor path and not a comment: fails unless --report-only
  comment  in a visitor path, inside a comment of the file's type (// and /* */ in
           JS, TS and CSS; # in Python, shell, YAML and TOML; <!-- --> in HTML and
           Markdown; both kinds in Astro, Vue and Svelte); other file types have none.
           An opener inside a quoted string is text, not a comment: '...' and "..."
           in every type but HTML and Markdown, `...` too in the JS-like ones. A
           quote opens a string only after a non-word character, and a string ends
           at its line, so a later line never depends on an earlier quote
  other    anywhere else (docs, agent files, tests, config): listed, never failed

Exit 0 on PASS (and on any result under --report-only), 1 on a visitor hit, 2 on a
usage, params or git error.
"""

import argparse
import fnmatch
import json
import posixpath
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

ALLOWED = frozenset({"flaitron", "FLAITRON"})
STANDALONE = re.compile(r"(?<![A-Za-z0-9_])flaitron(?![A-Za-z0-9_])", re.IGNORECASE)
FIXTURE = re.compile(r"(?:^|[^`])brand-casing: fixture")
# Comment syntax by file type. A file type not named here (.txt, .json) has none, so
# every hit in it is text; Markdown has only <!-- -->, since # and * are headings there.
SLASH = (".js", ".jsx", ".mjs", ".cjs", ".ts", ".tsx", ".mts", ".cts", ".css", ".scss", ".less")
HASH = (".py", ".sh", ".bash", ".zsh", ".yml", ".yaml", ".toml", ".rb", ".pl")
HTML = (".html", ".htm", ".xml", ".svg", ".md", ".mdx", ".markdown")
MIXED = (".astro", ".vue", ".svelte")  # markup with script blocks
HASH_NAMES = frozenset({"Makefile", "justfile", "Dockerfile"})
BLOCKS = {"/*": "*/", "<!--": "-->"}
# A quote opens a string only where no word character sits before it, so an
# apostrophe in prose (Don't) is text. A string ends at its line, so one stray quote
# can never change how a later line reads.
JS_QUOTE = re.compile(r"(?<!\w)['\"`]")
HASH_QUOTE = re.compile(r"(?<!\w)['\"]")
LINE_SLASH = re.compile(r"(?<![:\w])//")  # not the // of a URL
LINE_HASH = re.compile(r"(?:^|(?<=\s))#")
SKIPPED = (".flaitron/",)
CLASSES = ("visitor", "comment", "other")
SHOWN = 160  # characters of a hit's line printed


class ParamsError(Exception):
    """The params file, the repo or an argument cannot be checked."""


@dataclass(frozen=True)
class Hit:
    kind: str
    path: str
    line: int
    text: str


def load_params(path: Path) -> tuple[str, ...]:
    """The visitor patterns, normalized (a leading ./ dropped)."""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise ParamsError(f"{path}: not found") from None
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ParamsError(f"{path}: unreadable ({exc})") from None
    if not isinstance(data, dict):
        raise ParamsError(f"{path}: must be a JSON object")
    if data.get("schema") != 1 or isinstance(data.get("schema"), bool):
        raise ParamsError(f"{path}: schema must be 1")
    visitor = data.get("visitor")
    if not isinstance(visitor, list) or not all(isinstance(p, str) and p for p in visitor):
        raise ParamsError(f"{path}: visitor must be a list of paths")
    if not visitor:
        raise ParamsError(f"{path}: visitor is empty; name the paths that hold visitor copy")
    patterns = tuple(posixpath.normpath(p) for p in visitor)
    for raw, pattern in zip(visitor, patterns, strict=True):
        if pattern.startswith("/") or not pattern.strip("*/."):
            raise ParamsError(
                f"{path}: visitor path {raw!r} is the repo root, every file or an"
                " absolute path; name the files, directories or globs that hold"
                " visitor copy, relative to the repo root"
            )
    return patterns


def is_visitor(path: str, patterns: tuple[str, ...]) -> bool:
    return any(
        path == p or path.startswith(p.rstrip("/") + "/") or fnmatch.fnmatchcase(path, p)
        for p in patterns
    )


def hits(line: str) -> list[str]:
    """Each standalone name on the line in a casing other than the two allowed."""
    return [m.group(0) for m in STANDALONE.finditer(line) if m.group(0) not in ALLOWED]


@dataclass(frozen=True)
class Syntax:
    """A file type's block-comment openers, line-comment and string-quote patterns,
    and the quotes in which a backslash escapes nothing (shell and YAML '...')."""

    opens: tuple[str, ...] = ()
    comment: re.Pattern[str] | None = None
    quote: re.Pattern[str] | None = None
    raw: str = ""


def syntax(path: str) -> Syntax:
    name = Path(path).name
    suffix = Path(path).suffix.lower()
    if suffix in SLASH:
        return Syntax(("/*",), LINE_SLASH, JS_QUOTE)
    if suffix in MIXED:
        return Syntax(("/*", "<!--"), LINE_SLASH, JS_QUOTE)
    if suffix in HTML:
        return Syntax(("<!--",))
    if suffix in HASH or name in HASH_NAMES or (name.startswith(".") and name.endswith("ignore")):
        return Syntax(comment=LINE_HASH, quote=HASH_QUOTE, raw="'")
    return Syntax()


def _closing(line: str, quote: str, i: int, escaped: bool) -> int:
    """The index just past the string's closing `quote` at or after i, else the line end."""
    while (at := line.find(quote, i)) >= 0:
        escapes = len(line[i:at]) - len(line[i:at].rstrip("\\"))
        if not escaped or escapes % 2 == 0:
            return at + 1
        i = at + 1
    return len(line)


def visible(line: str, lang: Syntax, open_: str | None):
    """The line with its comments blanked, and the block comment still open after it.

    Text inside a quoted string is kept, so a comment opener there is not one.
    """
    out, i = [], 0
    while i < len(line):
        if open_:
            end = line.find(BLOCKS[open_], i)
            if end < 0:
                return "".join(out), open_
            out.append(" ")
            i, open_ = end + len(BLOCKS[open_]), None
            continue
        starts = [(at, o) for o in lang.opens if (at := line.find(o, i)) >= 0]
        if lang.comment and (m := lang.comment.search(line, i)):
            starts.append((m.start(), "line"))
        if lang.quote and (m := lang.quote.search(line, i)):
            starts.append((m.start(), "quote"))
        if not starts:
            out.append(line[i:])
            break
        at, opener = min(starts)
        if opener == "quote":
            end = _closing(line, line[at], at + 1, line[at] not in lang.raw)
            out.append(line[i:end])
            i = end
            continue
        out.append(line[i:at])
        if opener == "line":
            break
        i, open_ = at + len(opener), opener
    return "".join(out), open_


def _git(repo: Path, *args: str) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    except OSError:
        raise ParamsError("git is not available") from None


def tracked_files(repo: Path, visitor: tuple[str, ...]) -> list[str]:
    """Tracked text files that name flaitron in any casing, relative to the repo root.

    A visitor pattern that matches no tracked file is an error, so a typo never
    passes silently.
    """
    top = _git(repo, "rev-parse", "--show-toplevel")
    if top.returncode or Path(top.stdout.strip()).resolve() != repo.resolve():
        raise ParamsError(f"{repo}: not a git repository root")
    listed = _git(repo, "ls-files", "-z")
    if listed.returncode:
        raise ParamsError(f"git ls-files failed: {listed.stderr.strip()}")
    every = [p for p in listed.stdout.split("\0") if p]
    for pattern in visitor:
        if not any(is_visitor(p, (pattern,)) for p in every):
            raise ParamsError(f"visitor path {pattern!r} matches no tracked file")
    found = _git(repo, "grep", "-lIiz", "-e", "flaitron")
    if found.returncode not in (0, 1):
        raise ParamsError(f"git grep failed: {found.stderr.strip()}")
    paths = [p for p in found.stdout.split("\0") if p]
    return sorted(p for p in paths if not p.startswith(SKIPPED))


def scan(repo: Path, visitor: tuple[str, ...]) -> list[Hit]:
    found = []
    for path in tracked_files(repo, visitor):
        try:
            text = (repo / path).read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            raise ParamsError(f"{path}: unreadable ({exc.strerror or exc})") from None
        in_visitor = is_visitor(path, visitor)
        lang = syntax(path)
        open_ = None
        for number, line in enumerate(text.split("\n"), start=1):
            code, open_ = visible(line, lang, open_)
            if not hits(line) or FIXTURE.search(line):
                continue
            kind = "other" if not in_visitor else "visitor" if hits(code) else "comment"
            found.append(Hit(kind, path, number, line.strip()[:SHOWN]))
    return sorted(found, key=lambda h: (CLASSES.index(h.kind), h.path, h.line))


def parse_args(argv: list[str] | None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Check tracked text for the framework name in the wrong casing."
    )
    parser.add_argument("--repo", type=Path, default=Path(), help="repo root (default: .)")
    parser.add_argument("--params", type=Path, help="default: REPO/legal/brand-casing.json")
    parser.add_argument(
        "--report-only", action="store_true", help="list visitor hits but exit 0 (first wave)"
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    repo: Path = args.repo
    params = args.params or repo / "legal" / "brand-casing.json"
    try:
        found = scan(repo, load_params(params))
    except ParamsError as exc:
        print(f"brand-casing-check: {exc}", file=sys.stderr)
        return 2
    name = repo.resolve().name
    print(f"brand-casing-check: {name} against {params}")
    for hit in found:
        print(f"{hit.kind:<8} {name}:{hit.path}:{hit.line}: {hit.text}")
    counts = {kind: sum(h.kind == kind for h in found) for kind in CLASSES}
    print(", ".join(f"{count} {kind}" for kind, count in counts.items()))
    failing = counts["visitor"] > 0
    only = " (report only: exit 0)" if failing and args.report_only else ""
    print(f"RESULT {'FAIL' if failing else 'PASS'}{only}")
    return 1 if failing and not args.report_only else 0


if __name__ == "__main__":
    sys.exit(main())
