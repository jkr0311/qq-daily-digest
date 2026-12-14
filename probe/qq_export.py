"""qq_export.py - export QQ NT group chats from a local nt_msg.db snapshot.

Adapted from NS9927/QQ-chat-history-skill qq_query.py (40800 protobuf
parsing, 1024-byte header strip, WAL replay) combined with the rowid-chunked,
per-row-skip loop from QQBackup/nt_msg_db_util 1.decrypt.py (as validated in
validation/skip_test.py), with the three stock-script bugs fixed:

  1. catch sqlcipher3.dbapi2.DatabaseError (NOT stdlib sqlite3.DatabaseError)
     so the retry/skip paths actually run;
  2. no global ORDER BY "40050" - chunk by rowid and sort by timestamp after
     collecting, so one bad data page costs only its own rows, not the
     whole export;
  3. no unprotected SELECT count(*) before the paged loop.

Usage:
    python qq_export.py --db <snapshot dir | nt_msg.db file> \
        --key-file key.txt --out-dir out/ \
        [--groups 123456789,987654321] [--include-c2c] \
        [--retries 3] [--batch 5000] \
        [--collect-files-root auto|<dir> ...] [--collect-max-mb 512]

Group files: file elements (45002 type 3) in whitelisted
groups are listed in out/files-manifest.jsonl with file name (45402),
size (45405), MD5 (45406) and the local download-path hint (45804) when
the message carries them. With --collect-files-root, files that are
already downloaded locally are copied to out/files/<group>/ -- ONLY files
named in the manifest, matched by hint path, MD5, or unique name+size.
Nothing is ever downloaded from QQ servers, and no file that cannot be
attributed to a whitelisted-group message is copied.

The source snapshot is never modified: the 1024-byte NTQQ header is stripped
into a temp copy (with -wal/-shm when present) that is deleted on exit.
The key is read from key.txt and never printed, logged, or written anywhere.
Exit 0 when at least one table was read (even with skipped rows - partial
success is the point); exit non-zero only when nothing could be read at all.
"""
import argparse
import datetime as dt
import glob
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile

from sqlcipher3 import dbapi2 as sqlcipher

HEADER = 1024
TEXT_TYPES = {1, 6, 8, 14}          # plain, face, gray tip, markdown
MEDIA_TYPES = {2: "image", 3: "file", 4: "voice", 5: "video", 9: "redbag",
               10: "ark", 11: "marketface", 21: "call"}
TZ8 = dt.timezone(dt.timedelta(hours=8))

# No built-in whitelist: pass --groups or --config (see config.example.json).
DEFAULT_GROUPS = []

COLS = '"40001","40013","40020","40033","40030","40027","40050","40090","40093","40800"'

# Error text meaning "a page is unreadable" (corrupt/torn), as opposed to a
# query error (no such table/column) that skipping can never fix. Skipping
# is only attempted for the former; anything else raises immediately so the
# loop can never spin forever skipping rowids of a table that does not exist.
PAGE_ERRORS = ("malformed", "not a database", "disk image")

MAX_SKIPPED = 5_000_000  # safety cap; a real group table is far smaller


# ---- 40800 protobuf parsing (from NS9927 qq_query.py, unchanged) ----

def read_varint(buf, i):
    shift = 0
    val = 0
    while True:
        b = buf[i]
        i += 1
        val |= (b & 0x7F) << shift
        if not (b & 0x80):
            return val, i
        shift += 7


def iter_fields(buf):
    i = 0
    n = len(buf)
    while i < n:
        key, i = read_varint(buf, i)
        field, wire = key >> 3, key & 7
        if wire == 0:
            val, i = read_varint(buf, i)
            yield field, wire, val
        elif wire == 2:
            ln, i = read_varint(buf, i)
            yield field, wire, buf[i:i + ln]
            i += ln
        elif wire == 5:
            yield field, wire, buf[i:i + 4]
            i += 4
        elif wire == 1:
            yield field, wire, buf[i:i + 8]
            i += 8
        else:
            return


def parse_body(blob):
    """MsgBody{repeated MsgContent content=40800} -> list of segments."""
    segs = []
    for field, wire, val in iter_fields(blob or b""):
        if field != 40800 or wire != 2:
            continue
        seg = {"type": None, "text": "", "extra": {}}
        for f2, w2, v2 in iter_fields(val):
            if f2 == 45002 and w2 == 0:
                seg["type"] = v2
            elif f2 == 45001 and w2 == 0:
                seg["extra"]["elem_id"] = v2
            elif f2 == 45101 and w2 == 2:
                seg["text"] = v2.decode("utf-8", "replace")
            elif f2 == 47602 and w2 == 2:
                seg["text"] = seg["text"] or v2.decode("utf-8", "replace")
            elif f2 == 80900 and w2 == 2:
                seg["text"] = seg["text"] or v2.decode("utf-8", "replace")
            elif f2 == 45402 and w2 == 2:
                # file/image element file name
                seg["extra"]["file_name"] = v2.decode("utf-8", "replace")
            elif f2 == 45405 and w2 == 0:
                seg["extra"]["file_size"] = v2
            elif f2 == 45406 and w2 == 2:
                # MD5: 16 raw bytes, or a 32-char hex string
                if len(v2) == 16:
                    seg["extra"]["md5"] = v2.hex()
                else:
                    s = v2.decode("utf-8", "replace").strip().lower()
                    if re.fullmatch(r"[0-9a-f]{32}", s):
                        seg["extra"]["md5"] = s
            elif f2 == 45804 and w2 == 2:
                # local download path hint recorded by the client
                seg["extra"]["local_path"] = v2.decode("utf-8", "replace")
            elif f2 == 45815 and w2 == 2:
                seg["extra"]["display"] = v2.decode("utf-8", "replace")
        seg["kind"] = "text" if seg["type"] in TEXT_TYPES else MEDIA_TYPES.get(seg["type"], "other")
        segs.append(seg)
    return segs


# ---- snapshot + connect (from NS9927 qq_query.py, unchanged) ----

def snapshot(src, dst):
    """Strip the NTQQ 1024-byte header into dst; returns True when a header was removed."""
    with open(src, "rb") as fin:
        head = fin.read(HEADER)
        stripped = not head[:16].startswith(b"SQLite format 3")
        if not stripped:
            fin.seek(0)
            with open(dst, "wb") as fout:
                shutil.copyfileobj(fin, fout, 8 << 20)
            return False
        with open(dst, "wb") as fout:
            shutil.copyfileobj(fin, fout, 8 << 20)
    for suffix in ("-wal", "-shm"):
        side = src + suffix
        if os.path.exists(side):
            try:
                shutil.copyfile(side, dst + suffix)
            except OSError:
                pass
    return True


def connect(path, key):
    con = sqlcipher.connect(path)
    cur = con.cursor()
    # order matters: page size before key
    cur.execute("PRAGMA cipher_page_size = 4096")
    cur.execute("PRAGMA key = '%s'" % key.replace("'", "''"))
    cur.execute("PRAGMA kdf_iter = 4000")
    cur.execute("PRAGMA cipher_hmac_algorithm = HMAC_SHA1")
    cur.execute("PRAGMA cipher_kdf_algorithm = PBKDF2_HMAC_SHA512")
    cur.execute("SELECT count(*) FROM sqlite_master")
    return con


# ---- inputs ----

def _usage_fail(msg):
    print(msg, file=sys.stderr)
    sys.exit(2)


def read_key(path):
    """Read the 16-char key from key.txt. The key is never printed or logged."""
    try:
        with open(path, "r", encoding="utf-8") as f:
            key = f.readline().strip()
    except OSError as exc:
        _usage_fail("cannot read key file %s: %s" % (path, exc))
    if len(key) != 16:
        _usage_fail("key file %s does not contain a 16-character key" % path)
    return key


def resolve_db(db_arg):
    if os.path.isdir(db_arg):
        path = os.path.join(db_arg, "nt_msg.db")
    else:
        path = db_arg
    if not os.path.isfile(path):
        _usage_fail("database not found: %s" % path)
    return path


def _is_page_error(exc):
    msg = str(exc).lower()
    return any(t in msg for t in PAGE_ERRORS)


# ---- row formatting ----

def format_row(table, row):
    """row = (rowid, 40001..40800). Returns (record, parse_failed)."""
    _rowid, mid, direction, uid, sender, peer, session, ts, card, nick, body = row
    try:
        segs = parse_body(body)
        parse_failed = False
    except Exception:
        # A damaged blob must not kill the export; keep the row with no text.
        segs = []
        parse_failed = True
    text = "".join(s["text"] for s in segs if s["kind"] == "text")
    record = {
        "ts": dt.datetime.fromtimestamp(ts, TZ8).strftime("%Y-%m-%d %H:%M:%S"),
        "unix": ts,
        "table": table,
        "msg_id": mid,
        "direction": direction,
        "sender": sender,
        "uid": uid,
        "peer": peer,
        "session": session,
        "card": card,
        "nick": nick,
        "text": text,
        "segments": [dict({"kind": s["kind"], "type": s["type"], "text": s["text"]},
                          **({"extra": s["extra"]} if s["extra"] else {}))
                     for s in segs],
    }
    return record, parse_failed


# ---- chunked scan with per-row skip ----

class TableScan:
    """Scan one table by rowid chunks. On a bad page: reconnect, shrink the
    batch (//4) to 1, then skip that single rowid and continue. Only
    page-corruption errors trigger skipping; any other error raises."""

    def __init__(self, stripped, key, table, batch=5000):
        self.stripped = stripped
        self.key = key
        self.table = table
        self.batch = batch

    def run(self):
        con = connect(self.stripped, self.key)
        last = 0
        batch = self.batch
        rows = []            # (rowid, record) pairs; rowid kept for stable sort
        skipped = []         # {"rowid": n, "after_group"/"after_peer": last good peer}
        parse_failures = 0
        last_peer = None     # peer of the last successfully read row (context for skips)
        ctx_key = "after_group" if self.table == "group_msg_table" else "after_peer"
        try:
            while True:
                try:
                    fetched = con.execute(
                        'SELECT rowid, %s FROM "%s" WHERE rowid > ? ORDER BY rowid LIMIT ?'
                        % (COLS, self.table), (last, batch)).fetchall()
                except sqlcipher.DatabaseError as exc:
                    if not _is_page_error(exc):
                        raise
                    con.close()
                    con = connect(self.stripped, self.key)
                    if batch == 1:
                        last += 1
                        skipped.append({"rowid": last, ctx_key: last_peer})
                        if len(skipped) > MAX_SKIPPED:
                            raise RuntimeError(
                                "too many skipped rows (>%d); aborting" % MAX_SKIPPED)
                        batch = min(5000, 100)
                    else:
                        batch = max(1, batch // 4)
                    continue
                if not fetched:
                    break
                for r in fetched:
                    record, failed = format_row(self.table, r)
                    if failed:
                        parse_failures += 1
                    rows.append((r[0], record))
                    last_peer = record["peer"]
                last = fetched[-1][0]
                if batch < 5000:
                    batch = min(5000, batch * 2)
        finally:
            con.close()
        return rows, skipped, parse_failures


# ---- one attempt: fresh snapshot copy + full scan ----

def run_attempt(db_path, key, groups, include_c2c, batch, tmpdir, attempt_no):
    stripped = os.path.join(tmpdir, "nt_msg_%d.db" % attempt_no)
    had_header = snapshot(db_path, stripped)
    print("attempt %d: header stripped=%s" % (attempt_no, had_header), file=sys.stderr)
    # connect() validates the key and page 1; raises DatabaseError on failure
    con = connect(stripped, key)
    con.close()

    scan = TableScan(stripped, key, "group_msg_table", batch)
    group_rows, group_skipped, group_parse = scan.run()

    buckets = {g: [] for g in groups}
    ignored_other = 0
    for rowid, rec in group_rows:
        if rec["peer"] in buckets:
            buckets[rec["peer"]].append((rowid, rec))
        else:
            ignored_other += 1

    c2c_rows, c2c_skipped, c2c_parse = [], [], 0
    if include_c2c:
        scan2 = TableScan(stripped, key, "c2c_msg_table", batch)
        c2c_rows, c2c_skipped, c2c_parse = scan2.run()

    return {
        "buckets": buckets,
        "ignored_other": ignored_other,
        "group_skipped": group_skipped,
        "group_parse_failures": group_parse,
        "group_rows_read": len(group_rows),
        "c2c_rows": c2c_rows,
        "c2c_skipped": c2c_skipped,
        "c2c_parse_failures": c2c_parse,
    }


# ---- group files: manifest + local collect ----

def build_files_manifest(groups, buckets):
    """One record per file element (type 3) in whitelisted groups only.
    Non-whitelisted groups and c2c never reach buckets, so they can never
    enter the manifest -- that is the attribution boundary for copying."""
    manifest = []
    for g in groups:
        for _rowid, rec in buckets[g]:
            for seg in rec["segments"]:
                if seg["type"] != 3:
                    continue
                extra = seg.get("extra", {})
                manifest.append({
                    "group": g,
                    "ts": rec["ts"],
                    "unix": rec["unix"],
                    "msg_id": rec["msg_id"],
                    "sender": rec["sender"],
                    "card": rec["card"],
                    "nick": rec["nick"],
                    "elem_id": extra.get("elem_id"),
                    "file_name": extra.get("file_name", ""),
                    "file_size": extra.get("file_size"),
                    "md5": extra.get("md5"),
                    "local_path_hint": extra.get("local_path", ""),
                    "status": "listed",
                    "matched_by": None,
                    "copied_to": None,
                })
    manifest.sort(key=lambda r: (r["unix"], r["group"], r["msg_id"] or 0))
    return manifest


def _md5_of(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _safe_name(name):
    name = os.path.basename(name or "unnamed")
    name = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", name).strip(" .")
    return name or "unnamed"


def discover_collect_roots():
    """Default QQ NT download dirs under Documents\\Tencent Files\\<qq>\\.
    Returns existing dirs only; used for --collect-files-root auto."""
    home = os.path.expanduser("~")
    pats = [
        os.path.join(home, "Documents", "Tencent Files", "*", "nt_qq", "nt_data", "File"),
        os.path.join(home, "Documents", "Tencent Files", "*", "FileRecv"),
    ]
    roots = []
    for pat in pats:
        roots.extend(sorted(p for p in glob.glob(pat) if os.path.isdir(p)))
    return roots


def collect_files(manifest, roots, out_dir, max_mb):
    """Copy already-downloaded files named in the manifest into
    out_dir/files/<group>/. A file is copied only when it is attributable
    to a manifest record: hint path from the message itself, MD5 match, or
    a unique name+size match under the given roots. Ambiguous or
    unverifiable candidates are left alone and reported in the manifest."""
    index = {}  # (basename_lower, size) -> [paths]
    for root in roots:
        for dirpath, _dirnames, filenames in os.walk(root):
            for fn in filenames:
                p = os.path.join(dirpath, fn)
                try:
                    size = os.path.getsize(p)
                except OSError:
                    continue
                index.setdefault((fn.lower(), size), []).append(p)

    max_bytes = max_mb * 1024 * 1024 if max_mb else None
    for rec in manifest:
        name = rec["file_name"]
        size = rec["file_size"]
        if not name:
            rec["status"] = "no_file_name"
            continue
        if max_bytes and size and size > max_bytes:
            rec["status"] = "too_large"
            continue

        candidates = []
        matched_by = None
        hint = rec["local_path_hint"]
        if hint and os.path.isfile(hint):
            if size is None or os.path.getsize(hint) == size:
                candidates = [hint]
                matched_by = "hint_path"
            else:
                rec["status"] = "hint_size_mismatch"
                continue
        elif size is not None:
            candidates = list(index.get((name.lower(), size), []))
            matched_by = "name_size"

        if not candidates:
            rec["status"] = "not_downloaded"
            continue

        if rec["md5"]:
            verified = []
            for p in candidates:
                try:
                    if _md5_of(p) == rec["md5"]:
                        verified.append(p)
                except OSError:
                    pass
            if not verified:
                rec["status"] = "md5_mismatch"
                continue
            candidates = verified
            matched_by = "md5" if matched_by != "hint_path" else "hint_path+md5"
        elif len(candidates) > 1:
            rec["status"] = "ambiguous"
            continue

        src = candidates[0]
        if max_bytes and os.path.getsize(src) > max_bytes:
            rec["status"] = "too_large"
            continue
        dest_dir = os.path.join(out_dir, "files", str(rec["group"]))
        os.makedirs(dest_dir, exist_ok=True)
        dest_name = "%d_%s_%s" % (rec["unix"], rec["msg_id"], _safe_name(name))
        dest = os.path.join(dest_dir, dest_name)
        try:
            if os.path.isfile(dest) and os.path.getsize(dest) == os.path.getsize(src):
                rec["status"] = "already_copied"
            else:
                shutil.copyfile(src, dest)
                rec["status"] = "copied"
        except OSError as exc:
            rec["status"] = "copy_failed"
            rec["error"] = str(exc)
            continue
        rec["matched_by"] = matched_by
        rec["copied_to"] = os.path.relpath(dest, out_dir).replace(os.sep, "/")
    return manifest


# ---- outputs ----

def _write_jsonl(path, pairs):
    # sort by timestamp, rowid as tiebreak (stable, deterministic)
    pairs.sort(key=lambda p: (p[1]["unix"], p[0]))
    with open(path, "w", encoding="utf-8") as fout:
        for _rowid, rec in pairs:
            fout.write(json.dumps(rec, ensure_ascii=False) + "\n")
    return len(pairs)


def write_outputs(out_dir, groups, result, include_c2c, db_path,
                  collect_roots=(), collect_max_mb=512):
    counts = {}
    for g in groups:
        counts[g] = _write_jsonl(os.path.join(out_dir, "%d.jsonl" % g),
                                 result["buckets"][g])
    c2c_count = None
    if include_c2c:
        c2c_count = _write_jsonl(os.path.join(out_dir, "c2c.jsonl"),
                                 result["c2c_rows"])

    manifest = build_files_manifest(groups, result["buckets"])
    if collect_roots:
        collect_files(manifest, collect_roots, out_dir, collect_max_mb)
    with open(os.path.join(out_dir, "files-manifest.jsonl"), "w",
              encoding="utf-8") as fout:
        for rec in manifest:
            fout.write(json.dumps(rec, ensure_ascii=False) + "\n")
    files_summary = {
        "manifest_records": len(manifest),
        "by_group": {g: sum(1 for r in manifest if r["group"] == g)
                     for g in groups},
        "by_status": {},
        "collect_roots": list(collect_roots),
    }
    for rec in manifest:
        files_summary["by_status"][rec["status"]] = \
            files_summary["by_status"].get(rec["status"], 0) + 1

    total_rows = sum(counts.values()) + (c2c_count or 0)
    total_skipped = len(result["group_skipped"]) + len(result["c2c_skipped"])
    summary = {
        "db": os.path.basename(db_path),
        "group_table": {
            "rows_read": result["group_rows_read"],
            "skipped": result["group_skipped"],
            "parse_failures": result["group_parse_failures"],
        },
        "groups": counts,
        "ignored_other_groups": result["ignored_other"],
        "c2c_table": None if not include_c2c else {
            "rows_read": len(result["c2c_rows"]),
            "skipped": result["c2c_skipped"],
            "parse_failures": result["c2c_parse_failures"],
        },
        "total_rows": total_rows,
        "total_skipped": total_skipped,
        "files": files_summary,
    }
    with open(os.path.join(out_dir, "summary.json"), "w", encoding="utf-8") as f:
        json.dump(summary, f, ensure_ascii=False, indent=2)
    return summary


def main():
    ap = argparse.ArgumentParser(
        description="Export whitelisted QQ groups from a local nt_msg.db snapshot.")
    ap.add_argument("--db", required=True,
                    help="snapshot directory (contains nt_msg.db) or nt_msg.db file")
    ap.add_argument("--key-file", required=True,
                    help="path to key.txt (16-char key, first line; never printed)")
    ap.add_argument("--out-dir", required=True, help="output directory")
    ap.add_argument("--groups", default=",".join(map(str, DEFAULT_GROUPS)),
                    help="comma-separated group numbers (whitelist); or use --config")
    ap.add_argument("--config", default=None,
                    help="JSON config file with a \"groups\" list (see config.example.json)")
    ap.add_argument("--include-c2c", action="store_true",
                    help="also export c2c_msg_table to c2c.jsonl")
    ap.add_argument("--retries", type=int, default=3,
                    help="snapshot retries on a torn live db (default 3)")
    ap.add_argument("--batch", type=int, default=5000,
                    help="rowid chunk size (default 5000)")
    ap.add_argument("--collect-files-root", action="append", default=[],
                    metavar="DIR|auto",
                    help="copy already-downloaded group files named in the "
                         "manifest from this directory (repeatable); 'auto' "
                         "discovers Documents/Tencent Files/*/nt_qq/nt_data/File")
    ap.add_argument("--collect-max-mb", type=int, default=512,
                    help="skip collecting files larger than this (default 512)")
    args = ap.parse_args()

    db_path = resolve_db(args.db)
    key = read_key(args.key_file)
    groups = [int(g) for g in args.groups.split(",") if g.strip()]
    if not groups and args.config:
        with open(args.config, encoding="utf-8") as f:
            groups = [int(g) for g in json.load(f).get("groups", [])]
    if not groups:
        raise SystemExit("no groups given: pass --groups or --config (whitelist is required)")
    os.makedirs(args.out_dir, exist_ok=True)

    tmpdir = tempfile.mkdtemp(prefix="qqexport_")
    last_error = None
    result = None
    try:
        for attempt in range(1, args.retries + 1):
            try:
                result = run_attempt(db_path, key, groups, args.include_c2c,
                                     args.batch, tmpdir, attempt)
                break
            except (sqlcipher.DatabaseError, RuntimeError, OSError) as exc:
                last_error = exc
                print("attempt %d failed: %s" % (attempt, exc), file=sys.stderr)
        if result is None:
            raise SystemExit("all %d attempts failed (%s); nothing could be read"
                             % (args.retries, last_error))
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)

    collect_roots = []
    for root in args.collect_files_root:
        if root == "auto":
            found = discover_collect_roots()
            print("collect roots (auto): %s" % (found or "none found"),
                  file=sys.stderr)
            collect_roots.extend(found)
        elif os.path.isdir(root):
            collect_roots.append(root)
        else:
            print("collect root not a directory, ignored: %s" % root,
                  file=sys.stderr)

    summary = write_outputs(args.out_dir, groups, result, args.include_c2c,
                            db_path, collect_roots, args.collect_max_mb)
    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
