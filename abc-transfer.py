#!/usr/bin/env python3
"""abc-transfer.py - turn a source tree into comment-only .py files, and back.

Some transfer processes accept only .py text files. This tool makes a tree
pass such a process without changing a single byte of the content:

  encode   every file  X  becomes  X.py  in which EVERY line is a comment
           ("# " + the original line). The encoded files contain no executable
           Python at all; encode verifies that by parsing each one.
  decode   reverses it exactly: strips the ".py" and the "# " prefixes,
           restores the executable bit, and checks every file against the
           SHA-256 recorded at encode time.
  check    verifies an encoded tree (hashes, line counts, manifest, no live
           code) without writing anything. Run it on both sides of the transfer.
  selftest round-trips a tree of awkward files and compares the bytes.

Usage
  python3 abc-transfer.py encode SRC_DIR OUT_DIR [--exclude NAME ...] [--skip-unsupported]
  python3 abc-transfer.py check  ENCODED_DIR
  python3 abc-transfer.py decode ENCODED_DIR OUT_DIR [--force]
  python3 abc-transfer.py selftest

Scope and limits
  * Text files only (valid UTF-8, no NUL bytes, no bare carriage returns). Anything
    else is reported and encode stops, so nothing is silently left out. Use
    --skip-unsupported to leave such files out on purpose. Binary data
    (git bundles, archives) is not handled; send the sources and rebuild the
    repos on the other side (see README.md).
  * Skipped by default: .git _build _install build .ccache .abc-artifacts
    .gitlab-ci-local __pycache__ node_modules  (add more with --exclude NAME).
  * Symlinks are not followed and are reported as unsupported.
  * Works with Python 3.6+ and only the standard library.
  * The encoded files are plain readable text: a reviewer sees exactly the
    original content, one "# " away.

Getting this tool itself across: it is a .py file already, so send it as is. If
you would rather send it encoded too, run `encode` on it and, on the other side,
turn it back with plain shell (no Python needed):

  sed -n '/^# ---/,$p' abc-transfer.py.py | tail -n +2 | sed 's/^# \\{0,1\\}//' > abc-transfer.py

File format (all of it is comments)
  # ABC-TRANSFER v1
  # sha256: <hex of the original bytes>
  # size: <original size in bytes>
  # mode: 755 | 644
  # eof-newline: 1 | 0
  # lines: <number of original lines>
  # --- original file follows ...
  # <original line 1>
  # <original line 2>
"""

import argparse
import ast
import hashlib
import os
import re
import shutil
import sys
import tempfile

MAGIC = "ABC-TRANSFER v1"
MANIFEST = "ABC-TRANSFER-MANIFEST.py"
SEPARATOR = b"# --- original file follows, one '# '-prefixed line per original line ---"
DEFAULT_EXCLUDES = {
    ".git", "_build", "_install", "build", ".ccache", ".abc-artifacts",
    ".gitlab-ci-local", "__pycache__", "node_modules",
}


class TransferError(Exception):
    pass


# ---------------------------------------------------------------------------
# Single-file codec
# ---------------------------------------------------------------------------
def unsupported_reason(data):
    """Why this content can't be carried as comment lines, or None if it can."""
    if b"\x00" in data:
        return "contains NUL bytes (binary)"
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        return "is not valid UTF-8 (binary or other encoding)"
    if re.search(b"\r(?!\n)", data):
        return "contains a bare carriage return (would end a Python comment)"
    return None


def encode_bytes(data, mode):
    lines = data.split(b"\n")
    eof_newline = data.endswith(b"\n")
    if eof_newline:
        lines.pop()
    if data == b"":
        lines = []
    head = [
        "# " + MAGIC,
        "# sha256: " + hashlib.sha256(data).hexdigest(),
        "# size: %d" % len(data),
        "# mode: %s" % ("755" if mode & 0o111 else "644"),
        "# eof-newline: %d" % (1 if eof_newline else 0),
        "# lines: %d" % len(lines),
    ]
    out = ("\n".join(head) + "\n").encode("utf-8") + SEPARATOR + b"\n"
    out += b"".join(b"# " + line + b"\n" for line in lines)
    return out


def decode_bytes(blob, name="<file>"):
    """Returns (original bytes, mode string). Raises TransferError on any problem."""
    lines = blob.split(b"\n")
    if lines and lines[-1] == b"":
        lines.pop()
    # A transfer step that rewrote LF as CRLF leaves a \r on our header line.
    # Our own files never have one there, so it is safe to undo.
    if lines and lines[0].endswith(b"\r"):
        lines = [ln[:-1] if ln.endswith(b"\r") else ln for ln in lines]
    if not lines or lines[0].decode("utf-8", "replace").strip() != "# " + MAGIC:
        raise TransferError("%s: not an %s file" % (name, MAGIC))
    meta = {}
    idx = 1
    while idx < len(lines) and lines[idx] != SEPARATOR:
        m = re.match(rb"^# ([a-z0-9-]+): (.*)$", lines[idx])
        if not m:
            raise TransferError("%s: malformed header line %d" % (name, idx + 1))
        meta[m.group(1).decode()] = m.group(2).decode()
        idx += 1
    if idx >= len(lines):
        raise TransferError("%s: header separator missing (file truncated?)" % name)
    body = lines[idx + 1:]
    for key in ("sha256", "size", "mode", "eof-newline", "lines"):
        if key not in meta:
            raise TransferError("%s: header field '%s' missing" % (name, key))
    if len(body) != int(meta["lines"]):
        raise TransferError("%s: expected %s lines, found %d (file truncated or edited)"
                            % (name, meta["lines"], len(body)))
    original = []
    for n, line in enumerate(body, 1):
        if line.startswith(b"# "):
            original.append(line[2:])
        elif line == b"#":          # tolerate trailing-whitespace stripping on empty lines
            original.append(b"")
        else:
            raise TransferError("%s: body line %d is not a '# ' comment line" % (name, n))
    data = b"\n".join(original)
    if meta["eof-newline"] == "1":
        data += b"\n"
    if hashlib.sha256(data).hexdigest() != meta["sha256"] or len(data) != int(meta["size"]):
        raise TransferError(
            "%s: content does not match the recorded SHA-256. The file was modified in transit "
            "(trailing whitespace stripped, line endings or encoding changed?)" % name)
    return data, meta["mode"]


def only_comments(blob):
    """True if the encoded file parses as Python with no statements at all."""
    try:
        tree = ast.parse(blob.decode("utf-8"))
    except (SyntaxError, ValueError):
        return False
    return len(tree.body) == 0


# ---------------------------------------------------------------------------
# Tree operations
# ---------------------------------------------------------------------------
def iter_files(src, excludes):
    """Yield (relpath, abspath, problem) for everything that would be encoded."""
    for dirpath, dirnames, filenames in os.walk(src, followlinks=False):
        keep = []
        for d in sorted(dirnames):
            full = os.path.join(dirpath, d)
            if d in excludes:
                continue
            if os.path.islink(full):
                yield os.path.relpath(full, src), full, "is a symbolic link"
                continue
            keep.append(d)
        dirnames[:] = keep
        for f in sorted(filenames):
            full = os.path.join(dirpath, f)
            rel = os.path.relpath(full, src)
            if f in excludes:
                continue
            if os.path.islink(full):
                yield rel, full, "is a symbolic link"
            elif not os.path.isfile(full):
                yield rel, full, "is not a regular file"
            else:
                yield rel, full, None


def to_posix(rel):
    return rel.replace(os.sep, "/")


def cmd_encode(args):
    src = os.path.abspath(args.src)
    out = os.path.abspath(args.out)
    if not os.path.isdir(src):
        raise TransferError("%s is not a directory" % src)
    if out == src or out.startswith(src + os.sep) or src.startswith(out + os.sep):
        raise TransferError("OUT_DIR must be separate from SRC_DIR")
    if os.path.exists(out) and os.listdir(out):
        raise TransferError("%s already exists and is not empty" % out)
    excludes = set(DEFAULT_EXCLUDES) | set(args.exclude or [])

    entries, problems = [], []
    for rel, full, problem in iter_files(src, excludes):
        if problem is None:
            with open(full, "rb") as fh:
                data = fh.read()
            problem = unsupported_reason(data)
            if problem is None:
                if "\n" in rel:
                    problem = "has a newline in its name"
                elif to_posix(rel) == MANIFEST:
                    problem = "collides with the manifest file name"
        if problem:
            problems.append((rel, problem))
        else:
            entries.append((rel, full, data, os.stat(full).st_mode))

    if problems and not args.skip_unsupported:
        sys.stderr.write("Cannot encode %d file(s):\n" % len(problems))
        for rel, why in problems:
            sys.stderr.write("  %s  %s\n" % (rel, why))
        sys.stderr.write("Nothing was written. Re-run with --skip-unsupported to leave these out,\n"
                         "or --exclude NAME to exclude files or folders by name.\n")
        return 2

    os.makedirs(out, exist_ok=True)
    manifest = []
    for rel, full, data, mode in entries:
        blob = encode_bytes(data, mode)
        if not only_comments(blob):      # belt and braces: must never happen
            raise TransferError("internal error: encoded %s still contains code" % rel)
        dest = os.path.join(out, rel + ".py")
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as fh:
            fh.write(blob)
        manifest.append("%s %d %s %s" % (hashlib.sha256(data).hexdigest(), len(data),
                                          "755" if mode & 0o111 else "644", to_posix(rel)))
    head = ["# " + MAGIC + " manifest", "# files: %d" % len(manifest),
            "# format: sha256 size mode path"]
    with open(os.path.join(out, MANIFEST), "w") as fh:
        fh.write("\n".join(head + ["# " + m for m in manifest]) + "\n")

    print("encoded %d file(s) into %s" % (len(entries), out))
    for rel, why in problems:
        print("  skipped %s  (%s)" % (rel, why))
    return 0


def read_manifest(enc):
    path = os.path.join(enc, MANIFEST)
    if not os.path.isfile(path):
        raise TransferError("%s not found: this is not an encoded tree" % MANIFEST)
    entries = {}
    with open(path, "rb") as fh:
        text = fh.read().replace(b"\r\n", b"\n").decode("utf-8")
    for line in text.split("\n"):
        if not line.startswith("# ") or line.startswith("# " + MAGIC) or \
                line.startswith("# files:") or line.startswith("# format:"):
            continue
        m = re.match(r"^# ([0-9a-f]{64}) (\d+) (\d+) (.+)$", line)
        if not m:
            raise TransferError("manifest line not understood: %r" % line)
        entries[m.group(4)] = (m.group(1), int(m.group(2)), m.group(3))
    return entries


def verify_tree(enc):
    """Check an encoded tree. Returns {relpath: (data, mode)} for every file."""
    enc = os.path.abspath(enc)
    manifest = read_manifest(enc)
    found = {}
    for dirpath, _dirs, files in os.walk(enc):
        for f in files:
            full = os.path.join(dirpath, f)
            rel = to_posix(os.path.relpath(full, enc))
            if rel == MANIFEST:
                continue
            found[rel] = full
    problems = []
    for rel in sorted(set(found) - {m + ".py" for m in manifest}):
        problems.append("%s is not listed in the manifest" % rel)
    result = {}
    for rel in sorted(manifest):
        full = found.get(rel + ".py")
        if full is None:
            problems.append("%s.py is missing" % rel)
            continue
        with open(full, "rb") as fh:
            blob = fh.read()
        try:
            if not only_comments(blob):
                raise TransferError("%s.py contains something other than comments" % rel)
            data, mode = decode_bytes(blob, rel + ".py")
            sha, size, want_mode = manifest[rel][0], manifest[rel][1], manifest[rel][2]
            if hashlib.sha256(data).hexdigest() != sha or len(data) != size:
                raise TransferError("%s.py does not match the manifest" % rel)
            result[rel] = (data, mode)
        except TransferError as exc:
            problems.append(str(exc))
    if problems:
        raise TransferError("verification failed:\n  " + "\n  ".join(problems))
    return result


def cmd_check(args):
    files = verify_tree(args.enc)
    print("OK: %d file(s) verified (hashes, line counts, manifest, comment-only)" % len(files))
    return 0


def cmd_decode(args):
    files = verify_tree(args.enc)           # nothing is written unless everything verifies
    out = os.path.abspath(args.out)
    if os.path.exists(out) and os.listdir(out) and not args.force:
        raise TransferError("%s already exists and is not empty (use --force)" % out)
    for rel, (data, mode) in sorted(files.items()):
        parts = rel.split("/")
        if rel.startswith("/") or ".." in parts:
            raise TransferError("refusing unsafe path %r" % rel)
        dest = os.path.join(out, *parts)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, "wb") as fh:
            fh.write(data)
        if mode == "755":
            os.chmod(dest, 0o755)
    print("decoded %d file(s) into %s" % (len(files), out))
    return 0


# ---------------------------------------------------------------------------
# Self test
# ---------------------------------------------------------------------------
def cmd_selftest(_args):
    root = tempfile.mkdtemp(prefix="abc-transfer-test.")
    try:
        src = os.path.join(root, "src")
        cases = {
            "plain.cpp": b"#include <x>\nint main() { return 0; }\n",
            "no_newline_at_end.txt": b"last line has no newline",
            "empty.txt": b"",
            "just_newline.txt": b"\n",
            "blank_lines.txt": b"a\n\n\nb\n\n",
            "trailing spaces.txt": b"keep   \n  indented\t\n\t\n",
            "crlf.bat": b"@echo off\r\necho hi\r\n",
            "unicode.md": "café → 日本語   ﻿bom\n".encode("utf-8"),
            "hashes.sh": b"#!/bin/sh\n# comment\n#\n#no space\n# \n",
            "code.py": b"import os\nprint(os.getcwd())\n",
            "has coding.py": b"# -*- coding: latin-1 -*-\nx = 1\n",
            "formfeed.txt": b"a\x0cb\n",
            "sub/dir/nested.cmake": b"project(x)\n",
            ".hidden": b"secret-ish\n",
            "tool.sh": b"#!/bin/sh\necho run\n",
            "tool.sh.py": b"print('a file that already ends in .py.py after encoding')\n",
        }
        for rel, data in cases.items():
            p = os.path.join(src, *rel.split("/"))
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "wb") as fh:
                fh.write(data)
        os.chmod(os.path.join(src, "tool.sh"), 0o755)
        # content that must be rejected
        with open(os.path.join(src, "binary.bin"), "wb") as fh:
            fh.write(b"\x00\x01\x02")
        with open(os.path.join(src, "oldmac.txt"), "wb") as fh:
            fh.write(b"a\rb\r")
        os.makedirs(os.path.join(src, ".git"))
        with open(os.path.join(src, ".git", "config"), "w") as fh:
            fh.write("ignored\n")

        enc, dec = os.path.join(root, "enc"), os.path.join(root, "dec")
        ns = argparse.Namespace
        print("selftest: the next message is EXPECTED (a binary file and a bare-CR file must be rejected)")
        if cmd_encode(ns(src=src, out=enc, exclude=[], skip_unsupported=False)) != 2:
            raise TransferError("selftest: unsupported files were not rejected")
        if os.path.exists(enc):
            raise TransferError("selftest: a rejected encode must write nothing")
        cmd_encode(ns(src=src, out=enc, exclude=["binary.bin", "oldmac.txt"], skip_unsupported=False))
        cmd_check(ns(enc=enc))
        cmd_decode(ns(enc=enc, out=dec, force=False))
        for rel, data in cases.items():
            with open(os.path.join(dec, *rel.split("/")), "rb") as fh:
                if fh.read() != data:
                    raise TransferError("selftest: %s differs after round trip" % rel)
        if not os.access(os.path.join(dec, "tool.sh"), os.X_OK):
            raise TransferError("selftest: executable bit lost")
        if os.path.exists(os.path.join(dec, ".git")):
            raise TransferError("selftest: .git should have been excluded")

        # the shell bootstrap from the docstring must also work
        boot = os.path.join(root, "boot.py")
        if shutil.which("sed"):
            os.system("sed -n '/^# ---/,$p' '%s' | tail -n +2 | sed 's/^# \\{0,1\\}//' > '%s'"
                      % (os.path.join(enc, "code.py.py"), boot))
            with open(boot, "rb") as fh:
                if fh.read() != cases["code.py"]:
                    raise TransferError("selftest: sed bootstrap decode differs")

        # damage must be caught
        victim = os.path.join(enc, "plain.cpp.py")
        with open(victim, "rb") as fh:
            good = fh.read()
        for label, bad in (
            ("edited content", good.replace(b"return 0", b"return 1")),
            ("lost last line", b"\n".join(good.split(b"\n")[:-2]) + b"\n"),
            ("uncommented line", good + b"print('x')\n"),
        ):
            with open(victim, "wb") as fh:
                fh.write(bad)
            try:
                cmd_check(ns(enc=enc))
            except TransferError:
                pass
            else:
                raise TransferError("selftest: damage not detected (%s)" % label)
        # LF -> CRLF conversion in transit is tolerated
        with open(victim, "wb") as fh:
            fh.write(good.replace(b"\n", b"\r\n"))
        cmd_check(ns(enc=enc))
        print("selftest passed")
        return 0
    finally:
        shutil.rmtree(root, ignore_errors=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description="Convert a source tree to comment-only .py files and back.")
    sub = ap.add_subparsers(dest="cmd")
    e = sub.add_parser("encode", help="SRC_DIR -> OUT_DIR of comment-only .py files")
    e.add_argument("src")
    e.add_argument("out")
    e.add_argument("--exclude", action="append", metavar="NAME",
                   help="file or folder name to skip (repeatable)")
    e.add_argument("--skip-unsupported", action="store_true",
                   help="leave out binary/unsupported files instead of stopping")
    c = sub.add_parser("check", help="verify an encoded tree without writing anything")
    c.add_argument("enc")
    d = sub.add_parser("decode", help="ENCODED_DIR -> OUT_DIR, original files byte for byte")
    d.add_argument("enc")
    d.add_argument("out")
    d.add_argument("--force", action="store_true", help="allow a non-empty OUT_DIR")
    sub.add_parser("selftest", help="round-trip test on awkward files")
    args = ap.parse_args(argv)
    handlers = {"encode": cmd_encode, "check": cmd_check, "decode": cmd_decode, "selftest": cmd_selftest}
    if args.cmd not in handlers:
        ap.print_help()
        return 2
    try:
        return handlers[args.cmd](args)
    except TransferError as exc:
        sys.stderr.write("error: %s\n" % exc)
        return 1


if __name__ == "__main__":
    sys.exit(main())
