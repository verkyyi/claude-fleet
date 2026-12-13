#!/usr/bin/env python3
"""fleet-break-it-select.py — which parts of the main BREAK-IT selftest a change reaches.

  fleet-break-it-select.py --repo <dir> --base <rev> [--terms <file>] <changed file>...

`run-selftests.sh --changed <base> --by-drill` (the PR gate) asks this instead of
taking every part of bin/fleet-break-it-selftest.sh whenever its text names a
changed file: nearly every PR adds a drill, a BREAK-IT row or a durations row, and
the whole selftest is ~1400 s in 36 parts. Here a changed file reaches the DRILLS
that name it, and a drill reaches the one part (`<entry>#K`) that runs it:

  * a line of the main file that names a changed file (--terms: `fixed <basename>`,
    `path <name>` for an extensionless one, `word <function>` for a touched library
    function — what run-selftests.sh matched the whole file by) is owned by
      - a drill_<id>() body, or the comment block just above it      → that drill;
      - a helper function's body (or its comment block)              → every drill
        that calls it, through any chain of helpers; a helper top-level code calls
        (the trap, the main loop) or no drill calls                  → every part;
      - the header's drill table (`#   <id> [/ <id>…]   <files>`)  → those drills;
      - top-level code (a rig, a variable, a heredoc)                → every part;
      - any other comment, or a line marked `# break-it-select: lint` (the
        lockstep lint reads its siblings, runs none)                 → nothing;
  * the main file itself changed: each touched line (old side and new) by the same
    owners — a drill's body, its doc comment, its table entry: that drill;
  * docs/dev/BREAK-IT.md: the rows whose lines changed (either side) → those drills
    (the table's prose reaches the lint alone, which runs on every PR);
  * bin/break-it-durations.txt: the drills whose rows changed — the slices move,
    the drills do not.

The parts are the runtime's own: drills in BREAK-IT.md's order, kept to the main
file's drills, sliced by bin/fleet-break-it-part.py over break-it-durations.txt
into `# selftest-parts: N` — read from HEAD. Then the answer is CHECKED against the
main file's own list (`BREAK_LIST=1`: `<K> <id>` for every drill, the same code a
part runs): a drill this picked whose part the runtime puts elsewhere, or a
partition that differs at all, exits 3 — the planner goes red, never quietly
narrower (BREAK-IT `breakit-drill-unselected`).

Prints `<test id><TAB><why>` lines — `fleet-break-it-selftest.sh#K` for a part,
`fleet-break-it-selftest.sh` for the whole entry; nothing when the change reaches
no drill. Exit 0; 3 the check above; 2 anything it cannot read (the caller then
takes every part).
"""
import importlib.util
import os
import re
import subprocess
import sys

ENTRY = "fleet-break-it-selftest.sh"
MAIN = "bin/" + ENTRY
DOC = "docs/dev/BREAK-IT.md"
TABLE = "bin/break-it-durations.txt"
LINT_MARK = "# break-it-select: lint"

DEF_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\(\)\s*\{")
HEREDOC_RE = re.compile(r"(?<!<)<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
ID = r"[a-z0-9]+(?:-[a-z0-9]+)*"
HDR_RE = re.compile(r"^#   (" + ID + r"(?:\s*/\s*" + ID + r")*)(\s*/)?(?:\s{2,}(.*))?$")
ROW_ID_RE = re.compile(r"`([a-z0-9-]+)`")


def git(repo, *args):
    return subprocess.run(["git", "-C", repo] + list(args), capture_output=True,
                          text=True, check=False)


def show(repo, rev, path):
    r = git(repo, "show", "%s:%s" % (rev, path))
    return r.stdout if r.returncode == 0 else None


def hunks(repo, base, path):
    """touched line numbers of <path>: (old side, new side)."""
    r = git(repo, "diff", "-U0", "--no-renames", base, "HEAD", "--", path)
    old, new = set(), set()
    for line in r.stdout.splitlines():
        m = re.match(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", line)
        if not m:
            continue
        os_, ol = int(m.group(1)), int(m.group(2) or 1)
        ns, nl = int(m.group(3)), int(m.group(4) or 1)
        old.update(range(os_, os_ + ol))
        new.update(range(ns, ns + nl))
    return old, new


def row_ids(text):
    """the 演练 id of every BREAK-IT row, in order (main's own ROWS parse)."""
    out = []
    for line in text.splitlines():
        if not line.startswith("| ") or line.startswith("| 方式") or line.startswith("|---"):
            continue
        cells = [c.strip() for c in re.split(r"(?<!\\)\|", line.strip())[1:-1]]
        if len(cells) != 4:
            continue
        m = re.fullmatch(r"`([a-z0-9-]+)`", cells[3])
        if m:
            out.append(m.group(1))
    return out


def row_id_of(line):
    if not line.startswith("| ") or line.startswith("| 方式") or line.startswith("|---"):
        return None
    cells = [c.strip() for c in re.split(r"(?<!\\)\|", line.strip())[1:-1]]
    if len(cells) != 4:
        return None
    m = re.fullmatch(r"`([a-z0-9-]+)`", cells[3])
    return m.group(1) if m else None


class Script:
    """the main file cut into owners: every line is a function's body, the doc
    comment of the function below it, a header table entry, top-level code, or
    nothing (a comment, the lint)."""

    def __init__(self, text):
        self.lines = text.split("\n")
        self.owner = [None] * (len(self.lines) + 1)   # 1-based
        self.bodies = {}                                # function → [line numbers]
        self.drills = set()
        self._cut()

    @staticmethod
    def drill_id(fn):
        return fn[len("drill_"):].replace("_", "-") if fn.startswith("drill_") else None

    def _cut(self):
        L = self.lines
        n = len(L)
        # the header: the leading comment block
        i = 0
        while i < n and (L[i].startswith("#") or not L[i].strip()):
            i += 1
        header_end = i
        # drill names first (the table needs them)
        for line in L:
            m = DEF_RE.match(line)
            if m and m.group(1).startswith("drill_"):
                self.drills.add(self.drill_id(m.group(1)))
        cur, pend = None, []
        for k in range(header_end):
            line = L[k]
            m = HDR_RE.match(line)
            if m and m.group(1).split("/")[0].strip() in self.drills:
                ids = [x.strip() for x in m.group(1).split("/")]
                cur = pend + [x for x in ids if x in self.drills]
                pend = cur if (m.group(2) or not m.group(3)) else []
                self.owner[k + 1] = ("hdr", tuple(cur))
            elif cur and re.match(r"^#\s{6,}\S", line):
                self.owner[k + 1] = ("hdr", tuple(cur))
            else:
                cur, pend = None, []
                self.owner[k + 1] = ("skip",)
        # the rest: functions, their doc comments, top-level code
        fn = None
        cont = False           # the function is a `f() { … \` one-liner still continuing
        heredocs = []          # pending terminators, in order
        doc = []               # comment lines waiting for the function below
        for k in range(header_end, n):
            ln = k + 1
            line = L[k]
            if heredocs:
                term, strip = heredocs[0]
                if (line.lstrip("\t") if strip else line) == term:
                    heredocs.pop(0)
                self.owner[ln] = ("fn", fn) if fn else ("top",)
                if fn:
                    self.bodies[fn].append(ln)
                continue
            m = DEF_RE.match(line)
            if m:
                fn = m.group(1)
                self.bodies.setdefault(fn, [])
                for d in doc:
                    self.owner[d] = ("doc", fn)
                    self.bodies[fn].append(d)
                doc = []
                self.owner[ln] = ("fn", fn)
                self.bodies[fn].append(ln)
                rest = line[m.end():]
                self._heredocs(rest, heredocs)
                cont = line.rstrip().endswith("\\")
                if not heredocs and not cont and re.search(r"\}\s*(#.*)?$", rest) and rest.count("{") <= rest.count("}"):
                    fn = None   # a one-line function
                continue
            if fn:
                self.owner[ln] = ("fn", fn)
                self.bodies[fn].append(ln)
                if line.rstrip() == "}" or (cont and not line.rstrip().endswith("\\")
                                            and re.search(r"\}\s*(#.*)?$", line)):
                    fn = None   # the closing brace, or the end of a `f() { … \` one-liner
                else:
                    self._heredocs(line, heredocs)
                cont = cont and line.rstrip().endswith("\\")
                continue
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                if LINT_MARK in line:
                    self.owner[ln] = ("skip",)
                    continue
                self.owner[ln] = ("skip",)
                if stripped:
                    doc.append(ln)
                continue
            doc = []
            self.owner[ln] = ("skip",) if LINT_MARK in line else ("top",)
            self._heredocs(line, heredocs)

    @staticmethod
    def _heredocs(line, heredocs):
        for m in HEREDOC_RE.finditer(line):
            heredocs.append((m.group(3), m.group(1) == "-"))

    def reach(self, fn, memo):
        """the drills that run <fn>, or None when top-level code runs it (or nothing does)."""
        if fn in memo:
            return memo[fn]
        memo[fn] = set()        # a cycle adds nothing
        out = set()
        if fn.startswith("drill_"):
            out.add(self.drill_id(fn))
        word = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(fn) + r"(?![A-Za-z0-9_])")
        callers = set()
        for ln, line in enumerate(self.lines, 1):
            if not word.search(line):
                continue
            o = self.owner[ln]
            if o is None:
                continue
            if o[0] == "top":
                memo[fn] = None
                return None
            if o[0] in ("fn", "doc") and o[1] != fn:
                callers.add(o[1])
        for c in callers:
            r = self.reach(c, memo)
            if r is None:
                memo[fn] = None
                return None
            out |= r
        if not out:
            memo[fn] = None   # nothing names it: assume everything does
            return None
        memo[fn] = out
        return out

    def owners_drills(self, ln, memo):
        """what line <ln> reaches: a set of drill ids, or None for every part."""
        o = self.owner[ln] if ln < len(self.owner) else None
        if o is None or o[0] == "skip":
            return set()
        if o[0] == "top":
            return None
        if o[0] == "hdr":
            return set(o[1])
        return self.reach(o[1], memo)


def load_part(bindir):
    spec = importlib.util.spec_from_file_location("break_it_part", os.path.join(bindir, "fleet-break-it-part.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def partition(part_mod, table_text, ids, n):
    """{drill id: K} — fleet-break-it-part.py's own slices (its load + slices)."""
    table = {}
    for line in (table_text or "").splitlines():
        p = line.split()
        if len(p) == 2 and not line.startswith("#"):
            try:
                table[p[1]] = float(p[0])
            except ValueError:
                pass
    return part_mod.slices(table, ids, n)


def runtime_parts(bindir):
    """{drill id: K} as the main file itself slices them (BREAK_LIST=1), or None."""
    env = dict(os.environ, BREAK_LIST="1")
    env.pop("BREAK_ONLY", None)
    env.pop("BREAK_PART", None)
    try:
        r = subprocess.run(["bash", os.path.join(bindir, ENTRY)], env=env, capture_output=True,
                           text=True, timeout=120, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0:
        return None
    out = {}
    for line in r.stdout.splitlines():
        p = line.split()
        if len(p) == 3 and p[0] == "LIST" and p[1].isdigit():
            out[p[2]] = int(p[1])
    return out or None


def main(argv):
    repo = base = terms_file = None
    files = []
    i = 1
    while i < len(argv):
        a = argv[i]
        if a in ("--repo", "--base", "--terms") and i + 1 < len(argv):
            if a == "--repo":
                repo = argv[i + 1]
            elif a == "--base":
                base = argv[i + 1]
            else:
                terms_file = argv[i + 1]
            i += 2
            continue
        files.append(a)
        i += 1
    if not repo or not base:
        sys.stderr.write(__doc__.split("\n\n")[1] + "\n")
        return 2
    bindir = os.path.join(repo, "bin")

    head_text = show(repo, "HEAD", MAIN)
    doc_text = show(repo, "HEAD", DOC)
    if head_text is None or doc_text is None:
        sys.stderr.write("fleet-break-it-select: cannot read %s / %s at HEAD\n" % (MAIN, DOC))
        return 2
    head = Script(head_text)
    cut = {Script.drill_id(f) for f in head.bodies if f.startswith("drill_")}
    if cut != head.drills:
        # a heredoc this could not close (or a definition it misread) swallowed drills
        print("%s\tthe main file does not cut cleanly into drills (%d of %d) — every part"
              % (ENTRY, len(cut & head.drills), len(head.drills)))
        return 0
    m = re.search(r"^# selftest-parts: (\d+)", head_text, re.M)
    if not m:
        sys.stderr.write("fleet-break-it-select: %s declares no `# selftest-parts: N`\n" % MAIN)
        return 2
    n = int(m.group(1))
    order = [r for r in row_ids(doc_text) if r in head.drills]
    try:
        part_mod = load_part(bindir)
    except Exception as e:  # noqa: BLE001 — unreadable ⇒ the caller takes every part
        sys.stderr.write("fleet-break-it-select: fleet-break-it-part.py: %s\n" % e)
        return 2
    parts = partition(part_mod, show(repo, "HEAD", TABLE), order, n)

    want = {}       # drill → first reason
    whole = []      # reasons for every part

    def add(drills, why):
        if drills is None:
            whole.append(why)
            return
        for d in sorted(drills):
            if d in parts:
                want.setdefault(d, why)

    memo = {}
    # 1. the main file's own lines
    if MAIN in files:
        old_lines, new_lines = hunks(repo, base, MAIN)
        for ln in sorted(new_lines):
            got = head.owners_drills(ln, memo)
            add(got, "%s line %d (top-level code)" % (ENTRY, ln) if got is None else "drill changed (%s)" % ENTRY)
        base_text = show(repo, base, MAIN)
        if base_text is not None and old_lines:
            old = Script(base_text)
            omemo = {}
            for ln in sorted(old_lines):
                got = old.owners_drills(ln, omemo)
                add(got, "%s old line %d (top-level code)" % (ENTRY, ln) if got is None else "drill changed (%s)" % ENTRY)
    # 2. BREAK-IT.md rows
    if DOC in files:
        old_lines, new_lines = hunks(repo, base, DOC)
        dl = doc_text.split("\n")
        for ln in new_lines:
            if 0 < ln <= len(dl):
                r = row_id_of(dl[ln - 1])
                if r:
                    add({r}, "row changed (BREAK-IT.md)")
        bt = show(repo, base, DOC)
        if bt is not None:
            bl = bt.split("\n")
            for ln in old_lines:
                if 0 < ln <= len(bl):
                    r = row_id_of(bl[ln - 1])
                    if r:
                        add({r}, "row changed (BREAK-IT.md)")
    # 3. the durations rows
    if TABLE in files:
        for side, rev in (("new", "HEAD"), ("old", base)):
            t = show(repo, rev, TABLE)
            if t is None:
                continue
            o, nw = hunks(repo, base, TABLE)
            tl = t.split("\n")
            for ln in (nw if side == "new" else o):
                if 0 < ln <= len(tl):
                    p = tl[ln - 1].split()
                    if len(p) == 2 and not tl[ln - 1].startswith("#"):
                        add({p[1]}, "durations row changed")
    # 4. the files the whole entry was matched by
    terms = []
    if terms_file:
        try:
            for line in open(terms_file, encoding="utf-8"):
                p = line.rstrip("\n").split("\t")
                if len(p) == 3 and p[0] in ("fixed", "path", "word"):
                    terms.append(tuple(p))
        except OSError as e:
            sys.stderr.write("fleet-break-it-select: %s\n" % e)
            return 2
    for kind, term, f in terms:
        if f in (MAIN, DOC, TABLE):
            continue
        if kind == "fixed":
            hit = lambda s, t=term: t in s
        elif kind == "path":
            rx = re.compile("/" + re.escape(term) + r"([^A-Za-z0-9_./-]|$)")
            hit = rx.search
        else:
            rx = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(term) + r"(?![A-Za-z0-9_])")
            hit = rx.search
        label = term + ("()" if kind == "word" and not term[:1].isupper() else "")
        for ln, line in enumerate(head.lines, 1):
            if not hit(line):
                continue
            got = head.owners_drills(ln, memo)
            if got is None:
                add(None, "top-level code names %s (%s line %d)" % (label, ENTRY, ln))
            else:
                add(got, "drill names %s" % label)

    if whole:
        print("%s\t%s" % (ENTRY, whole[0]))
        return 0
    if not want:
        return 0
    # the check: the runtime's own slices, the same answer
    rt = runtime_parts(bindir)
    if rt is None:
        print("%s\tthe main file could not list its parts (BREAK_LIST=1) — every part" % ENTRY)
        return 0
    if rt != parts:
        diff = sorted(d for d in set(rt) | set(parts) if rt.get(d) != parts.get(d))
        sys.stderr.write(
            "fleet-break-it-select: the planner's slices differ from the runtime's (%d drill(s): %s) —"
            " a drill this change reaches could run in a part the gate never selects\n"
            % (len(diff), " ".join("%s planner #%s runtime #%s" % (d, parts.get(d, "-"), rt.get(d, "-")) for d in diff[:5])))
        return 3
    by_part = {}
    for d, why in want.items():
        by_part.setdefault(parts[d], []).append((d, why))
    for k in sorted(by_part):
        ds = sorted(by_part[k])
        names = " ".join(d for d, _ in ds[:3]) + (" +%d" % (len(ds) - 3) if len(ds) > 3 else "")
        print("%s#%d\tdrill %s ← %s" % (ENTRY, k, names, ds[0][1]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
