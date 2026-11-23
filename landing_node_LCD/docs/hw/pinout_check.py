#!/usr/bin/env python3
"""
pinout_check.py -- read the V1.5 schematic, build its netlist, and check that the firmware in
firmware/app drives the pins the hardware actually has.

    python docs/hw/pinout_check.py            # write docs/hw/netlist-Display.txt and verify
    python docs/hw/pinout_check.py --verbose  # also print every net

Why a parser instead of a KiCad CLI: the board only exists as Altium .SchDoc, converted to a
KiCad 10 schematic. This reads that file directly, so it works on a machine with no KiCad.

How the netlist is built (same rules Eeschema uses on one sheet):
  * a symbol pin connects where its library pin lands after the instance's rotation/mirror;
  * a wire connects its own endpoints and any pin/label lying on it;
  * labels with the same text are one net; power symbols name their net after their value.
The rotation/mirror of each instance is resolved by scoring all eight symmetries against the wire
and label anchors, so a symbol the importer turned the wrong way cannot silently land on a wrong net
(--verbose prints the audit: declared vs used orientation and how many pins anchored).
"""
import os
import re
import sys
import collections

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, '..', '..'))
SCH = os.path.join(ROOT, '5inch display ips', 'PCB-IPS-5.0inch-v1.5', 'kicad', 'Display.kicad_sch')
BOARD_H = os.path.join(ROOT, 'firmware', 'app', 'board.h')
OUT = os.path.join(HERE, 'netlist-Display.txt')

# ------------------------------------------------------------------ s-expressions ---
def tokenize(s):
    i, n = 0, len(s)
    while i < n:
        c = s[i]
        if c in ' \t\r\n':
            i += 1
        elif c in '()':
            yield c
            i += 1
        elif c == '"':
            j, buf = i + 1, []
            while j < n:
                if s[j] == '\\':
                    buf.append(s[j + 1]); j += 2
                elif s[j] == '"':
                    break
                else:
                    buf.append(s[j]); j += 1
            yield ('STR', ''.join(buf))
            i = j + 1
        else:
            j = i
            while j < n and s[j] not in ' \t\r\n()"':
                j += 1
            yield ('ATOM', s[i:j])
            i = j

def parse(text):
    stack = [[]]
    for t in tokenize(text):
        if t == '(':
            stack.append([])
        elif t == ')':
            node = stack.pop()
            stack[-1].append(node)
        else:
            stack[-1].append(t[1])
    return stack[0]

def head(node):
    return node[0] if isinstance(node, list) and node and isinstance(node[0], str) else None

def children(node, name):
    return [c for c in node if isinstance(c, list) and head(c) == name]

def child(node, name):
    for c in node:
        if isinstance(c, list) and head(c) == name:
            return c
    return None

def prop(node, name):
    for p in children(node, 'property'):
        if len(p) > 1 and p[1] == name:
            return p[2]
    return ''

def key(x, y):
    return (int(round(x * 100)), int(round(y * 100)))


# ------------------------------------------------------------------ the schematic ---
root = parse(open(SCH, encoding='utf-8').read())[0]

libs = {}
for sym in children(child(root, 'lib_symbols') or [], 'symbol'):
    lp = []
    for sub in children(sym, 'symbol'):
        unit = 1
        try:
            unit = int(sub[1].rsplit('_', 2)[1])
        except Exception:
            pass
        for p in children(sub, 'pin'):
            at = child(p, 'at')
            num = child(p, 'number')
            nm = child(p, 'name')
            lp.append((num[1] if num else '?', nm[1] if nm else '',
                       float(at[1]), float(at[2]), unit))
    libs[sym[1]] = lp

labels = [(l[1], float(child(l, 'at')[1]), float(child(l, 'at')[2]))
          for l in children(root, 'label') if child(l, 'at') is not None]
wires = []
for w in children(root, 'wire'):
    xy = children(child(w, 'pts'), 'xy')
    wires.append(((float(xy[0][1]), float(xy[0][2])), (float(xy[1][1]), float(xy[1][2]))))
junctions = [(float(child(j, 'at')[1]), float(child(j, 'at')[2]))
             for j in children(root, 'junction')]

anchors = set()
for (a, b) in wires:
    anchors.add(key(*a)); anchors.add(key(*b))
for j in junctions:
    anchors.add(key(*j))
for (_, x, y) in labels:
    anchors.add(key(x, y))

# the eight symmetries of symbol space (y up) to sheet space (y down)
SYM = {
    '0':       (1, 0, 0, -1),
    '180':     (-1, 0, 0, 1),
    'mirrorX': (1, 0, 0, 1),
    'mirrorY': (-1, 0, 0, -1),
    '90':      (0, -1, -1, 0),
    '90m':     (0, 1, -1, 0),
    '270':     (0, 1, 1, 0),
    '270m':    (0, -1, 1, 0),
}

pins = []       # (key, ref, pin number, pin name, power net or None)
placed = []     # (ref, lib, declared, used, score, n)
inst = []       # (ref, lib, X, Y, declared, want, power)

for s in children(root, 'symbol'):
    lib = child(s, 'lib_id')[1] if child(s, 'lib_id') else child(s, 'lib_name')[1]
    at = child(s, 'at')
    X, Y = float(at[1]), float(at[2])
    rot = int(float(at[3])) % 360 if len(at) > 3 else 0
    mir = child(s, 'mirror')
    mirror = mir[1] if mir else None
    un = child(s, 'unit')
    unit = int(un[1]) if un else 1
    ref = prop(s, 'Reference')
    val = prop(s, 'Value')
    if lib not in libs:
        continue
    want = [p for p in libs[lib] if p[4] in (0, 1, unit)]
    declared = {'0': '0', '90': '90', '180': '180', '270': '270'}[str(rot)]
    if mirror == 'x':
        declared = {'0': 'mirrorX', '180': 'mirrorX', '90': '90m', '270': '270m'}[str(rot)]
    elif mirror == 'y':
        declared = {'0': 'mirrorY', '180': 'mirrorY', '90': '90m', '270': '270m'}[str(rot)]
    inst.append((ref, lib, X, Y, declared, want, val if (ref.startswith('#PWR') or lib.startswith('power:')) else None))

def place(anchors):
    """choose the orientation of every instance that puts the most pins on an anchor"""
    out, audit = [], []
    for (ref, lib, X, Y, declared, want, power) in inst:
        best = None
        for name, (A, B, C, D) in SYM.items():
            score = sum(1 for (_, _, px, py, _) in want
                        if key(X + A * px + B * py, Y + C * px + D * py) in anchors)
            rank = (score, 1 if name == declared else 0)
            if best is None or rank > best[0]:
                best = (rank, name, score)
        A, B, C, D = SYM[best[1]]
        audit.append((ref, lib, declared, best[1], best[2], len(want)))
        for (num, nm, px, py, _) in want:
            out.append((key(X + A * px + B * py, Y + C * px + D * py), ref, num, nm, power))
    return out, audit

# pass 1: wires/junctions/labels + the pins of power symbols (they sit on nets that have no wire)
anchors1 = set(anchors)
for (ref, lib, X, Y, declared, want, power) in inst:
    if power:
        A, B, C, D = SYM[declared]
        for (num, nm, px, py, _) in want:
            anchors1.add(key(X + A * px + B * py, Y + C * px + D * py))
pins, placed = place(anchors1)

# pass 2: everything placed is now also an anchor, which fixes two-pin parts that sit between
# two nets (e.g. R23: BOOT0 wire on one side, a GND symbol on the other, RESET wire alongside)
anchors2 = set(anchors1)
anchors2.update(p[0] for p in pins)
pins2, placed2 = place(anchors2)
moved = sum(1 for a, b in zip(placed, placed2) if a[3] != b[3])
pins, placed = pins2, placed2


# ------------------------------------------------------------------ connectivity ---
def on_seg(k, a, b):
    if a[0] == b[0]:
        return k[0] == a[0] and min(a[1], b[1]) <= k[1] <= max(a[1], b[1])
    if a[1] == b[1]:
        return k[1] == a[1] and min(a[0], b[0]) <= k[0] <= max(a[0], b[0])
    cross = (k[0] - a[0]) * (b[1] - a[1]) - (k[1] - a[1]) * (b[0] - a[0])
    if abs(cross) > 1:
        return False
    return (min(a[0], b[0]) <= k[0] <= max(a[0], b[0]) and
            min(a[1], b[1]) <= k[1] <= max(a[1], b[1]))

points = set(p[0] for p in pins)
points.update(key(x, y) for (_, x, y) in labels)
points.update(key(*j) for j in junctions)
for (a, b) in wires:
    points.add(key(*a)); points.add(key(*b))

parent = {}
def find(k):
    parent.setdefault(k, k)
    while parent[k] != k:
        parent[k] = parent[parent[k]]
        k = parent[k]
    return k

def union(a, b):
    ra, rb = find(a), find(b)
    if ra != rb:
        parent[ra] = rb

touched = set()
for (a, b) in wires:
    ka, kb = key(*a), key(*b)
    for k in points:
        if on_seg(k, ka, kb):
            union(ka, k)
            touched.add(k)
    union(ka, kb)
    touched.add(ka); touched.add(kb)

# equal label texts are one net; power symbols name the net after their value
byname = collections.defaultdict(list)
for (n, x, y) in labels:
    byname[n].append(key(x, y))
for (k, ref, num, nm, power) in pins:
    if power:
        byname[power].append(k)
for n, keys in byname.items():
    for k in keys[1:]:
        union(keys[0], k)

names = collections.defaultdict(set)
for (k, ref, num, nm, power) in pins:
    if power:
        names[find(k)].add(power)
for (n, x, y) in labels:
    names[find(key(x, y))].add(n)

nets = collections.defaultdict(list)
for (k, ref, num, nm, power) in pins:
    nets[find(k)].append((ref, num, nm))

def netname(rk):
    if names.get(rk):
        return '/'.join(sorted(names[rk]))
    members = sorted('%s.%s' % (m[0], m[1]) for m in nets[rk] if not m[0].startswith('#PWR'))
    return '(unnamed: ' + ', '.join(members[:3]) + ')'

fp = set(key(x, y) for (_, x, y) in labels)
orphans = [p for p in pins if p[0] not in touched and p[0] not in fp]
u1_all = [p for p in pins if p[1] == 'U1']
u1_ok = [p for p in u1_all if p[0] in touched or p[0] in fp]


# ------------------------------------------------------------------ write the netlist ---
lines = []
lines.append('# Net list extracted from 5inch display ips/PCB-IPS-5.0inch-v1.5/kicad/Display.kicad_sch')
lines.append('# by docs/hw/pinout_check.py. Do not edit by hand.')
lines.append('#')
lines.append('# %d symbol pins, %d/%d pins anchored to a wire or label, %d/%d U1 pins anchored.'
             % (len(pins), len(pins) - len(orphans), len(pins), len(u1_ok), len(u1_all)))
lines.append('')
lines.append('== U1 (STM32F103R8T6) ==')
for rk in sorted(nets, key=lambda r: ([int(m[1]) for m in nets[r]
                                       if m[0] == 'U1' and m[1].isdigit()] or [999])):
    have = [m for m in nets[rk] if m[0] == 'U1']
    if not have:
        continue
    others = [m for m in nets[rk] if m[0] != 'U1' and not m[0].startswith('#PWR')]
    for (ref, num, nm) in have:
        lines.append('U1.%-3s %-16s %-10s %s' % (
            num, nm, netname(rk),
            ', '.join('%s.%s(%s)' % m for m in others)))

lines.append('')
lines.append('== named nets ==')
for rk in sorted(nets, key=lambda r: netname(r).upper()):
    if not names.get(rk):
        continue
    members = sorted(set(m for m in nets[rk] if not m[0].startswith('#PWR')),
                     key=lambda m: (m[0], m[1]))
    lines.append('%-10s %s' % (netname(rk), ', '.join('%s.%s(%s)' % m for m in members)))

lines.append('')
lines.append('== connectors ==')
for (k, ref, num, nm, power) in sorted(pins, key=lambda p: (p[1], p[2])):
    if ref in ('Supply', 'BTN', 'PROGRAM', 'USB', 'Backlight', 'K1', 'K2', 'BUZZER'):
        lines.append('%-9s pin %-3s %-8s %s' % (ref, num, nm, netname(find(k))))

lines.append('')
lines.append('== placement audit ==')
for (ref, lib, dec, used, score, n) in sorted(placed):
    lines.append('%-9s %-42s declared=%-8s used=%-8s %d/%d%s' % (
        ref, lib, dec, used, score, n, '' if dec == used else '   <-- auto-corrected'))

open(OUT, 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
print('netlist written: %s (%d symbols, %d pins)' % (OUT, len(placed), len(pins)))
print('anchored: %d/%d pins total, %d/%d U1 pins' %
      (len(pins) - len(orphans), len(pins), len(u1_ok), len(u1_all)))


if '--verbose' in sys.argv:
    for line in lines:
        print(line)
    print()

# ------------------------------------------------------------------ firmware check ---
u1 = {}
for rk, members in nets.items():
    for (ref, num, nm) in members:
        if ref == 'U1' and num.isdigit():
            u1[int(num)] = (nm, netname(rk))

hw = open(BOARD_H, encoding='utf-8').read()

def define(name):
    m = re.search(r'#define\s+%s\s+(\d+)' % name, hw)
    return int(m.group(1)) if m else None

# port bit -> LQFP64 pin number
LQFP64 = {
    'A': [14, 15, 16, 17, 20, 21, 22, 23, 41, 42, 43, 44, 45, 46, 49, 50],
    'B': [26, 27, 28, 55, 56, 57, 58, 59, 61, 62, 29, 30, 33, 34, 35, 36],
    'C': [8, 9, 10, 11, 24, 25, 37, 38, 39, 40, 51, 52, 53],
}

checks = [
    # (bit, port, expected net, what the firmware does with it, where it is set)
    (define('PIN_KEY1'),    'A', 'KEY1',    'menu key 1',                  'board.h:110 / uio.c'),
    (define('PIN_KEY2'),    'A', 'KEY2',    'menu key 2',                  'board.h:111 / uio.c'),
    (define('PIN_BTN_UP'),  'A', 'BTN1I',   'call UP read (U9)',           'board.h:112 / uio.c'),
    (define('PIN_BTN_DN'),  'A', 'BTN2I',   'call DOWN read (U10)',        'board.h:113 / uio.c'),
    (define('PIN_LED_UP'),  'A', 'BTN1O',   'call UP lamp (Q1)',           'board.h:114 / uio.c'),
    (define('PIN_LED_DN'),  'A', 'BTN2O',   'call DOWN lamp (Q3)',         'board.h:115 / uio.c'),
    (define('PIN_LED_RW'),  'A', 'LED',     'blue LED DS2',                'board.h:116 / uio.c'),
    (define('PIN_BUZZER'),  'A', 'BUZZO',   'buzzer (Q2)',                 'board.h:117 / uio.c'),
    (define('PIN_LCD_CS'),  'B', 'LCD_CS',  'panel CS#',                   'board.h:33 / lcd.c'),
    (define('PIN_LCD_DC'),  'B', 'LCD_RS',  'panel RS/DC',                 'board.h:34 / lcd.c'),
    (define('PIN_LCD_WR'),  'B', 'LCD_WR',  'panel WR#',                   'board.h:35 / lcd.c'),
    (define('PIN_LCD_RD'),  'B', 'LCD_RD',  'panel RD#',                   'board.h:36 / lcd.c'),
    (define('PIN_LCD_RST'), 'B', 'LCD_RST', 'panel RESET',                 'board.h:37 / lcd.c'),
    (define('PIN_NAND_RE'), 'B', 'FL_RE',   'NAND RE#',                    'board.h:39 / nand.c'),
    (define('PIN_NAND_WP'), 'B', 'FL_WP',   'NAND WP#',                    'board.h:40 / nand.c'),
    (define('PIN_NAND_CE'), 'B', 'FL_CE',   'NAND CE#',                    'board.h:41 / nand.c'),
    (define('PIN_NAND_RB'), 'B', 'FL_RB',   'NAND R/B#',                   'board.h:42 / nand.c'),
    (define('PIN_NAND_WE'), 'B', 'FL_WE',   'NAND WE#',                    'board.h:43 / nand.c'),
    (define('PIN_NAND_CLE'),'B', 'FL_CLE',  'NAND CLE',                    'board.h:44 / nand.c'),
    (define('PIN_NAND_ALE'),'B', 'FL_ALE',  'NAND ALE',                    'board.h:45 / nand.c'),
    (0, 'C', 'DB_0', 'panel/NAND bus D0', 'board.h:29 / lcd.c'),
    (1, 'C', 'DB_1', 'bus D1', 'board.h:29'),
    (2, 'C', 'DB_2', 'bus D2', 'board.h:29'),
    (3, 'C', 'DB_3', 'bus D3', 'board.h:29'),
    (4, 'C', 'DB_4', 'bus D4', 'board.h:29'),
    (5, 'C', 'DB_5', 'bus D5', 'board.h:29'),
    (6, 'C', 'DB_6', 'bus D6', 'board.h:29'),
    (7, 'C', 'DB_7', 'bus D7', 'board.h:29'),
    (9,  'A', 'TXD',    'USART1 TX', 'uart.c:19'),
    (10, 'A', 'RXD',    'USART1 RX', 'uart.c:24'),
    (8,  'B', 'CAN_RX', 'CAN1 RX (remap)', 'ican.c:25'),
    (9,  'B', 'CAN_TX', 'CAN1 TX (remap)', 'ican.c:30'),
    (11, 'A', 'USB_DM', 'USB D-', 'usb.c'),
    (12, 'A', 'USB_DP', 'USB D+', 'usb.c'),
]

print('firmware pin map vs schematic')
print('%-5s %-4s %-4s %-9s %-9s %s' % ('', 'pin', 'MCU', 'schematic', 'expected', 'function'))
bad = 0
for (bit, port, expect, what, where) in checks:
    if bit is None:
        print('SKIP  P%s?  -- %s: not defined in board.h' % (port, what))
        bad += 1
        continue
    num = LQFP64[port][bit]
    name, net = u1.get(num, ('?', '?'))
    ok = (net == expect)
    bad += 0 if ok else 1
    print('%-5s P%s%-2d %-4s %-9s %-9s %s  (%s)' %
          ('OK' if ok else 'FAIL', port, bit, num, net, expect, what, where))

print('')
print('%d checks, %d mismatches' % (len(checks), bad))
sys.exit(1 if bad else 0)

