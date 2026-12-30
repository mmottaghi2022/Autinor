#!/usr/bin/env python3
"""
ican-ident-db.py -- SQLite store for the iCAN board identification (the "Identification" menu
of tools/icangui-web.ps1).

The iCAN board has no serial number of its own (no UID, no id opcode).  The GUI writes the serial
into the board's spare parameter block 0x3E0..0x3E7 (8 bytes ASCII, see docs/ican-serial-protocol.md
14.1) and keeps the rest of the identification here, keyed by that serial.

Usage (argv[1] = command, the server calls it with Invoke-IdentDb):
    init                       create the table if missing
    get    <serial>            one record as JSON (or "null")
    list                       every record as JSON (array), newest first
    save                       read a JSON object from stdin, upsert it, print the stored record
    delete <serial>            remove a record, print {"deleted": n}

Fields: serial, project, address, gps, contact, phone1, phone2, phone3, email,
        inverter_serial, door_serial, head_serial (+ created_at / updated_at)
"""
import json
import os
import sqlite3
import sys
from datetime import datetime

DB = os.path.join(os.path.dirname(os.path.abspath(__file__)), "data", "ican-ident.db")

COLS = ["serial", "project", "address", "gps", "contact",
        "phone1", "phone2", "phone3", "email",
        "inverter_serial", "door_serial", "head_serial"]

DDL = """
CREATE TABLE IF NOT EXISTS boards (
    serial        TEXT PRIMARY KEY,
    project       TEXT DEFAULT '',
    address       TEXT DEFAULT '',
    gps           TEXT DEFAULT '',
    contact       TEXT DEFAULT '',
    phone1        TEXT DEFAULT '',
    phone2        TEXT DEFAULT '',
    phone3        TEXT DEFAULT '',
    email         TEXT DEFAULT '',
    inverter_serial TEXT DEFAULT '',
    door_serial   TEXT DEFAULT '',
    head_serial   TEXT DEFAULT '',
    created_at    TEXT,
    updated_at    TEXT
)
"""

# V4.7: the LCD nodes that belong to a project.  A node's identity on the bus is its STM32 96-bit
# UID (24 hex chars - the same value the CAN discovery returns: tools/lcd-can-identify.js).  One
# board (one iCAN serial) can own several nodes (car box, one per landing, ...), so this is a
# second table keyed by (serial, uid).
# APPEND-ONLY: a row is never deleted by the automatic scan.  Each scan updates firmware / floor /
# last_seen and sets available 1 (answered) or 0 (did not answer this time).
DDL_NODES = """
CREATE TABLE IF NOT EXISTS board_nodes (
    serial     TEXT NOT NULL,
    uid        TEXT NOT NULL,
    name       TEXT DEFAULT '',
    floor      TEXT DEFAULT '',
    type       TEXT DEFAULT 'LCD 5Inch',
    firmware   TEXT DEFAULT '',
    first_seen TEXT,
    last_seen  TEXT,
    available  INTEGER DEFAULT 0,
    added_at   TEXT,
    PRIMARY KEY (serial, uid)
)
"""

# columns added after the table first existed (migration for an older file)
NODE_COLUMNS = [
    ("type", "TEXT DEFAULT 'LCD 5Inch'"),
    ("firmware", "TEXT DEFAULT ''"),
    ("first_seen", "TEXT"),
    ("last_seen", "TEXT"),
    ("available", "INTEGER DEFAULT 0"),
]

# V4.7: the "Info & Visu." snapshot of a board, recorded on every connect (append-only history log).
# The values come straight from the iCAN parameter registers (see INFO_VISU in icangui-web.ps1):
#   0x3F0 NBDEM starts counter, 0x3F4 NBHEURES hours, 0x3FC VERSION,
#   0x800 DEFAUT / 0x822 DEF1 (fault bitmaps), 0x830..0x83C VISU1..4,
#   0x840..0x874 ORDRES/MONTEES/DESCENTES (calls and sends), 0x300..0x377 fault history.
DDL_INFO = """
CREATE TABLE IF NOT EXISTS board_info (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    serial    TEXT NOT NULL,
    ts        TEXT NOT NULL,
    version   TEXT DEFAULT '',
    starts    INTEGER,
    hours     INTEGER,
    fault     TEXT DEFAULT '',
    visu1     TEXT DEFAULT '',
    visu2     TEXT DEFAULT '',
    visu3     TEXT DEFAULT '',
    visu4     TEXT DEFAULT '',
    ordres    TEXT DEFAULT '',
    montees   TEXT DEFAULT '',
    descentes TEXT DEFAULT '',
    data      TEXT
)
"""

NODE_TYPE = "LCD 5Inch"


def migrate_nodes(con):
    have = set()
    for r in con.execute("PRAGMA table_info(board_nodes)").fetchall():
        have.add(r["name"])
    for col, decl in NODE_COLUMNS:
        if col not in have:
            con.execute("ALTER TABLE board_nodes ADD COLUMN " + col + " " + decl)
    con.commit()


def connect():
    os.makedirs(os.path.dirname(DB), exist_ok=True)
    con = sqlite3.connect(DB)
    con.row_factory = sqlite3.Row
    if sys.argv[1:2] != ["init"]:
        con.execute(DDL)
        con.execute(DDL_NODES)
        con.execute(DDL_INFO)
        migrate_nodes(con)
    return con


def row_dict(row):
    if row is None:
        return None
    return {k: row[k] for k in row.keys()}


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "init"
    con = connect()
    if cmd == "init":
        con.execute(DDL)
        con.execute(DDL_NODES)
        con.execute(DDL_INFO)
        migrate_nodes(con)
        con.commit()
        print(json.dumps({"ok": True, "db": DB}))
        return
    if cmd == "get":
        serial = sys.argv[2] if len(sys.argv) > 2 else ""
        cur = con.execute("SELECT * FROM boards WHERE serial = ?", (serial,))
        print(json.dumps(row_dict(cur.fetchone())))
        return
    if cmd == "list":
        cur = con.execute("SELECT * FROM boards ORDER BY updated_at DESC, serial")
        # an object, not a bare array: an empty JSON array becomes $null in PowerShell and the
        # caller could not tell "no boards" from "the helper failed"
        print(json.dumps({"ok": True, "boards": [row_dict(r) for r in cur.fetchall()]}))
        return
    if cmd == "delete":
        serial = sys.argv[2] if len(sys.argv) > 2 else ""
        cur = con.execute("DELETE FROM boards WHERE serial = ?", (serial,))
        con.execute("DELETE FROM board_nodes WHERE serial = ?", (serial,))
        con.commit()
        print(json.dumps({"deleted": cur.rowcount}))
        return
    # ---- V4.7: the LCD nodes of a project (their STM32 96-bit UIDs) ----
    NODE_SELECT = ("SELECT uid, name, floor, type, firmware, first_seen, last_seen, available, added_at "
                   "FROM board_nodes WHERE serial = ? ORDER BY rowid")
    if cmd == "nodes":
        serial = (sys.argv[2] if len(sys.argv) > 2 else "").strip().upper()
        cur = con.execute(NODE_SELECT, (serial,))
        print(json.dumps({"ok": True, "nodes": [row_dict(r) for r in cur.fetchall()]}))
        return
    if cmd == "node_auto":
        # APPEND-ONLY automatic registry: upsert what the CAN scan saw (available=1, firmware, floor,
        # last_seen), keep every row that was already there and mark it available=0 when it did not
        # answer this time.  Nothing is deleted.  stdin: {serial, seen:[{uid, floor, ver}]}
        data = json.loads(sys.stdin.read() or "{}")
        serial = (data.get("serial") or "").strip().upper()
        if not serial:
            print(json.dumps({"ok": False, "error": "serial is required"}))
            return
        now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        keep = set()
        for n in (data.get("seen") or []):
            uid = (n.get("uid") or "").strip().upper().replace(" ", "").replace("-", "").replace(":", "")
            if not uid:
                continue
            keep.add(uid)
            fl = "" if n.get("floor") is None else str(n.get("floor"))
            fw = str(n.get("ver") or n.get("firmware") or "")
            ty = str(n.get("type") or NODE_TYPE)
            row = con.execute("SELECT uid FROM board_nodes WHERE serial = ? AND uid = ?", (serial, uid)).fetchone()
            if row:
                con.execute(
                    "UPDATE board_nodes SET floor=?, firmware=?, last_seen=?, available=1, "
                    "type=CASE WHEN type IS NULL OR type='' THEN ? ELSE type END WHERE serial=? AND uid=?",
                    (fl, fw, now, ty, serial, uid))
            else:
                con.execute(
                    "INSERT INTO board_nodes (serial,uid,name,floor,type,firmware,first_seen,last_seen,available,added_at) "
                    "VALUES (?,?,?,?,?,?,?,?,1,?)",
                    (serial, uid, "", fl, ty, fw, now, now, now))
        for r in con.execute("SELECT uid, available FROM board_nodes WHERE serial = ?", (serial,)).fetchall():
            if r["uid"] not in keep and (r["available"] or 0) != 0:
                con.execute("UPDATE board_nodes SET available=0 WHERE serial = ? AND uid = ?", (serial, r["uid"]))
        con.commit()
        cur = con.execute(NODE_SELECT, (serial,))
        print(json.dumps({"ok": True, "serial": serial, "seen": len(keep),
                          "nodes": [row_dict(r) for r in cur.fetchall()]}))
        return
    # ---- V4.7: "Info & Visu." history (one row per connect, append-only) ----
    if cmd == "info_save":
        # stdin: {serial, ts?, version, starts, hours, fault, visu1..4, ordres, montees,
        #         descentes, data}  - data is the full snapshot (JSON string or object)
        data = json.loads(sys.stdin.read() or "{}")
        serial = (data.get("serial") or "").strip().upper()
        if not serial:
            print(json.dumps({"ok": False, "error": "serial is required"}))
            return
        ts = (data.get("ts") or "").strip() or datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        blob = data.get("data")
        if not isinstance(blob, str):
            blob = json.dumps(blob if blob is not None else {}, ensure_ascii=False)
        cur = con.execute(
            "INSERT INTO board_info (serial,ts,version,starts,hours,fault,visu1,visu2,visu3,visu4,"
            "ordres,montees,descentes,data) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (serial, ts, str(data.get("version") or ""), data.get("starts"), data.get("hours"),
             str(data.get("fault") or ""), str(data.get("visu1") or ""), str(data.get("visu2") or ""),
             str(data.get("visu3") or ""), str(data.get("visu4") or ""), str(data.get("ordres") or ""),
             str(data.get("montees") or ""), str(data.get("descentes") or ""), blob))
        con.commit()
        print(json.dumps({"ok": True, "id": cur.lastrowid, "serial": serial, "ts": ts}))
        return
    if cmd == "info_list":
        serial = (sys.argv[2] if len(sys.argv) > 2 else "").strip().upper()
        limit = 200
        if len(sys.argv) > 3 and sys.argv[3].isdigit():
            limit = max(1, min(2000, int(sys.argv[3])))
        cur2 = con.execute(
            "SELECT id, serial, ts, version, starts, hours, fault, visu1, visu2, visu3, visu4, "
            "ordres, montees, descentes, data FROM board_info WHERE serial = ? "
            "ORDER BY id DESC LIMIT ?", (serial, limit))
        rows = [row_dict(r) for r in cur2.fetchall()]
        tot = con.execute("SELECT COUNT(*) AS n FROM board_info WHERE serial = ?", (serial,)).fetchone()["n"]
        print(json.dumps({"ok": True, "serial": serial, "total": tot, "rows": rows}))
        return
    if cmd == "info_delete":
        # the page's delete link (the automatic flow never deletes: append-only). stdin: {serial,id}
        d = json.loads(sys.stdin.read() or "{}")
        serial = (d.get("serial") or "").strip().upper()
        rid = str(d.get("id") or "")
        if not serial or not rid.isdigit():
            print(json.dumps({"ok": False, "error": "serial and id are required"}))
            return
        cur3 = con.execute("DELETE FROM board_info WHERE serial = ? AND id = ?", (serial, int(rid)))
        con.commit()
        print(json.dumps({"ok": True, "deleted": cur3.rowcount}))
        return
    if cmd == "nodes_offline":
        # the GUI is closing: nothing is available any more (rows stay - append only)
        serial = (sys.argv[2] if len(sys.argv) > 2 else "").strip().upper()
        if serial:
            cur = con.execute("UPDATE board_nodes SET available=0 WHERE serial = ? AND available != 0", (serial,))
        else:
            cur = con.execute("UPDATE board_nodes SET available=0 WHERE available != 0")
        con.commit()
        print(json.dumps({"ok": True, "serial": serial, "offline": cur.rowcount}))
        return
    if cmd == "node_save":
        data = json.loads(sys.stdin.read() or "{}")
        serial = (data.get("serial") or "").strip().upper()
        uid = (data.get("uid") or "").strip().upper().replace(" ", "").replace("-", "").replace(":", "")
        if not serial or not uid:
            print(json.dumps({"ok": False, "error": "serial and uid are required"}))
            return
        con.execute(
            "INSERT INTO board_nodes (serial, uid, name, floor, added_at) VALUES (?,?,?,?,?) "
            "ON CONFLICT(serial, uid) DO UPDATE SET name=excluded.name, floor=excluded.floor",
            (serial, uid, (data.get("name") or ""), (data.get("floor") or ""),
             datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
        )
        con.commit()
        print(json.dumps({"ok": True, "uid": uid}))
        return
    if cmd == "node_delete":
        data = json.loads(sys.stdin.read() or "{}")
        serial = (data.get("serial") or "").strip().upper()
        uid = (data.get("uid") or "").strip().upper()
        cur = con.execute("DELETE FROM board_nodes WHERE serial = ? AND uid = ?", (serial, uid))
        con.commit()
        print(json.dumps({"ok": True, "deleted": cur.rowcount}))
        return
    if cmd == "save":
        data = json.loads(sys.stdin.read() or "{}")
        serial = (data.get("serial") or "").strip()
        if not serial:
            print(json.dumps({"ok": False, "error": "serial is required"}))
            return
        now = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        old = con.execute("SELECT * FROM boards WHERE serial = ?", (serial,)).fetchone()
        created = old["created_at"] if old else now
        vals = [serial] + [(data.get(c) or "") for c in COLS[1:]] + [created, now]
        con.execute(
            "INSERT INTO boards (" + ",".join(COLS) + ",created_at,updated_at) "
            "VALUES (" + ",".join(["?"] * (len(COLS) + 2)) + ") "
            "ON CONFLICT(serial) DO UPDATE SET " +
            ",".join(c + "=excluded." + c for c in COLS[1:]) + ",updated_at=excluded.updated_at",
            vals,
        )
        con.commit()
        cur = con.execute("SELECT * FROM boards WHERE serial = ?", (serial,))
        print(json.dumps({"ok": True, "record": row_dict(cur.fetchone())}))
        return
    print(json.dumps({"ok": False, "error": "unknown command: " + cmd}))


if __name__ == "__main__":
    main()
