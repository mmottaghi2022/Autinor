// gen_scripts.js -- regenerate the Ghidra symbol-import scripts from the named-function CSV.
//
//   node gen_scripts.js            -> IcanApplyNames.java + IcanVerifyNames.java
//                                     + IcanExportDecomp.java + ican_apply_names.py
//
// Source of truth: tools/out/ican-fw.named.csv (Addr,End,Name,Confidence,Evidence).
// The scripts embed the table, so they can be dropped into a Ghidra script directory
// without any path setup. Re-run this generator after editing the CSV.
const fs = require('fs');
const path = require('path');

const OUT = path.join(__dirname, '..', 'out');
const CSV = path.join(OUT, 'ican-fw.named.csv');

// ---------------------------------------------------------------- csv ----------
// Minimal RFC-4180 reader: quoted fields, doubled quotes, embedded commas/newlines.
function parseCsv(text) {
  const rows = [];
  let row = [];
  let field = '';
  let quoted = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (quoted) {
      if (c === '"') {
        if (text[i + 1] === '"') { field += '"'; i++; }
        else { quoted = false; }
      } else {
        field += c;
      }
      continue;
    }
    if (c === '"') { quoted = true; continue; }
    if (c === ',') { row.push(field); field = ''; continue; }
    if (c === '\r') { continue; }
    if (c === '\n') { row.push(field); rows.push(row); row = []; field = ''; continue; }
    field += c;
  }
  if (field.length || row.length) { row.push(field); rows.push(row); }
  return rows.filter((r) => r.some((f) => f.trim() !== ''));
}

function loadNames() {
  const rows = parseCsv(fs.readFileSync(CSV, 'utf8'));
  const header = rows.shift();
  if (!header || header[0].trim() !== 'Addr') {
    throw new Error(`unexpected header in ${CSV}: ${header}`);
  }
  const names = [];
  for (const r of rows) {
    const addr = (r[0] || '').trim();
    const name = (r[2] || '').trim();
    if (!/^0x[0-9A-Fa-f]+$/.test(addr) || !name) {
      throw new Error(`bad row: ${JSON.stringify(r)}`);
    }
    names.push({
      addr,
      addrNum: parseInt(addr, 16),
      name,
      confidence: (r[3] || '').trim() || 'inferred',
      evidence: (r[4] || '').replace(/\s+/g, ' ').trim(),
    });
  }
  names.sort((a, b) => a.addrNum - b.addrNum);
  return names;
}

const escJava = (s) => s.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
const escPy = (s) => s.replace(/\\/g, '\\\\').replace(/'/g, "\\'");

const pad = (s, n) => (s.length >= n ? s : s + ' '.repeat(n - s.length));

function tableJava(names) {
  const w = Math.max(...names.map((n) => n.addr.length)) + 3;
  return names
    .map((n) => `        { ${pad(`"${n.addr}",`, w)} "${n.name}", "${escJava(n.confidence)}", "${escJava(n.evidence)}" },`)
    .join('\n');
}

function tablePy(names) {
  const w = Math.max(...names.map((n) => n.addr.length)) + 3;
  return names
    .map((n) => `    (${pad(`'${n.addr}',`, w)} '${n.name}', '${escPy(n.confidence)}', '${escPy(n.evidence)}'),`)
    .join('\n');
}

// --------------------------------------------------------------- java ----------
const JAVA_HEAD = `// IcanApplyNames.java -- apply the recovered iCAN 4.23 symbol names to a Ghidra program.
//
// GENERATED FILE -- produced by tools/ghidra/gen_scripts.js from tools/out/ican-fw.named.csv.
// Re-generate it instead of editing by hand.
//
// Program: VERJEN 4.23\\iCan.hex  (or tools\\out\\ican-fw.bin)
//   processor ARM:LE:32:Cortex, linked at 0x00000000 so file offset == flash address.
//   The board under test runs 4.29, so a few addresses may drift.
//
// Per name it renames the function whose entry is that address (creating the function if
// the auto-analysis did not), falls back to a label when the address sits inside a larger
// recovered function (e.g. uart1_read_wrap inside serial_rx_poll_ports), and writes the
// evidence as a plate comment.
//
//@category iCan
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.CommentType;
import ghidra.program.model.listing.Function;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.symbol.SourceType;

public class IcanApplyNames extends GhidraScript {

    /** Create a 32 KB RAM block at 0x20000000 when the import has none (decompiler pointers). */
    private static final boolean CREATE_RAM_BLOCK = true;
    private static final long RAM_BASE = 0x20000000L;
    private static final long RAM_SIZE = 0x8000L;

    // addr, name, confidence, evidence -- from tools/out/ican-fw.named.csv
    private static final String[][] NAMES = {
`;

const JAVA_TAIL = `    };

    private int functionsRenamed = 0;
    private int labelsCreated = 0;
    private int problems = 0;

    @Override
    public void run() throws Exception {
        if (currentProgram == null) {
            printerr("iCan: no program open");
            return;
        }
        if (CREATE_RAM_BLOCK) {
            ensureRamBlock();
        }
        AddressSpace space = currentProgram.getAddressFactory().getDefaultAddressSpace();
        for (int i = 0; i < NAMES.length; i++) {
            String[] row = NAMES[i];
            Address a = space.getAddress(Long.parseLong(row[0].substring(2), 16));
            applyOne(a, row[1], row[2], row[3]);
        }
        println("iCan: " + NAMES.length + " names -> " + functionsRenamed + " function(s) renamed, "
                + labelsCreated + " label(s), " + problems + " problem(s)");
        if (problems > 0) {
            println("iCan: a problem is usually a name collision or unparsable bytes; see the lines above.");
        }
    }

    private void applyOne(Address a, String name, String confidence, String evidence) {
        try {
            if (currentProgram.getMemory().getBlock(a) == null) {
                println("iCan: " + a + " (" + name + ") is not in a loaded block -- skipped");
                problems++;
                return;
            }
            Function f = getFunctionAt(a);
            if (f != null) {
                f.setName(name, SourceType.IMPORTED);
                functionsRenamed++;
            } else if (getFunctionContaining(a) != null) {
                // Inside a function recovered earlier (fall-through sub-block): keep the
                // enclosing function, add the recovered name as a non-primary label.
                createLabel(a, name, false);
                labelsCreated++;
            } else {
                if (!disassemble(a)) {
                    println("iCan: could not disassemble " + a + " (" + name + ")");
                }
                f = createFunction(a, name);
                if (f != null) {
                    functionsRenamed++;
                    f.setName(name, SourceType.IMPORTED);
                } else {
                    createLabel(a, name, true);
                    labelsCreated++;
                }
            }
            // Listing#setComment(Address, CommentType, String) exists in 9.x .. 12.x.
            // getListing() was dropped from FlatProgramAPI in 12.x, so go via currentProgram.
            currentProgram.getListing().setComment(a, CommentType.PLATE,
                    "iCAN 4.23  [" + confidence + "]\\n" + evidence);
        } catch (Exception e) {
            problems++;
            println("iCan: " + a + " (" + name + ") -> " + e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    private void ensureRamBlock() {
        try {
            Memory mem = currentProgram.getMemory();
            AddressSpace space = currentProgram.getAddressFactory().getDefaultAddressSpace();
            Address start = space.getAddress(RAM_BASE);
            if (mem.getBlock(start) != null) {
                return;
            }
            mem.createUninitializedBlock("RAM", start, RAM_SIZE, false);
            println("iCan: created 32 KB RAM block at 0x20000000");
        } catch (Exception e) {
            println("iCan: RAM block not created: " + e.getMessage());
        }
    }
}
`;

function javaScript(names) {
  return JAVA_HEAD + tableJava(names) + '\n' + JAVA_TAIL;
}

// ----------------------------------------------------------------- python ------
const PY_HEAD = `# ican_apply_names.py -- apply the recovered iCAN 4.23 symbol names to a Ghidra program.
#
# GENERATED FILE -- produced by tools/ghidra/gen_scripts.js from tools/out/ican-fw.named.csv.
# Re-generate it instead of editing by hand. Needs a Ghidra that still bundles Jython
# (9.x .. 11.2); the Java twin IcanApplyNames.java does the same on every version.
#
# Program: "VERJEN 4.23\\iCan.hex" (or tools\\out\\ican-fw.bin),
#   processor ARM:LE:32:Cortex, linked at 0x00000000 (file offset == flash address).
#
#@category iCan
from ghidra.program.model.listing import CommentType
from ghidra.program.model.symbol import SourceType

CREATE_RAM_BLOCK = True
RAM_BASE = 0x20000000
RAM_SIZE = 0x8000

# addr, name, confidence, evidence -- from tools/out/ican-fw.named.csv
NAMES = [
`;

const PY_TAIL = `]

space = currentProgram.getAddressFactory().getDefaultAddressSpace()
stats = {'renamed': 0, 'labelled': 0, 'problems': 0}


def ensure_ram_block():
    mem = currentProgram.getMemory()
    start = space.getAddress(RAM_BASE)
    if mem.getBlock(start) is not None:
        return
    try:
        mem.createUninitializedBlock('RAM', start, RAM_SIZE, False)
        println('iCan: created 32 KB RAM block at 0x20000000')
    except Exception as e:
        println('iCan: RAM block not created: ' + str(e))


def apply_one(addr, name, confidence, evidence):
    try:
        if currentProgram.getMemory().getBlock(addr) is None:
            println('iCan: %s (%s) is not in a loaded block -- skipped' % (addr, name))
            stats['problems'] += 1
            return
        f = getFunctionAt(addr)
        if f is not None:
            f.setName(name, SourceType.IMPORTED)
            stats['renamed'] += 1
        elif getFunctionContaining(addr) is not None:
            # inside a function recovered earlier (fall-through sub-block)
            createLabel(addr, name, False)
            stats['labelled'] += 1
        else:
            if not disassemble(addr):
                println('iCan: could not disassemble %s (%s)' % (addr, name))
            f = createFunction(addr, name)
            if f is not None:
                stats['renamed'] += 1
                f.setName(name, SourceType.IMPORTED)
            else:
                createLabel(addr, name, True)
                stats['labelled'] += 1
        currentProgram.getListing().setComment(addr, CommentType.PLATE,
                                'iCAN 4.23  [%s]\\n%s' % (confidence, evidence))
    except Exception as e:
        stats['problems'] += 1
        println('iCan: %s (%s) -> %s: %s' % (addr, name, type(e).__name__, e))


if currentProgram is None:
    printerr('iCan: no program open')
else:
    if CREATE_RAM_BLOCK:
        ensure_ram_block()
    for addr_text, sym_name, conf, note in NAMES:
        apply_one(space.getAddress(int(addr_text, 16)), sym_name, conf, note)
    println('iCan: %d names -> %d function(s) renamed, %d label(s), %d problem(s)'
            % (len(NAMES), stats['renamed'], stats['labelled'], stats['problems']))
`;

function pythonScript(names) {
  return PY_HEAD + tablePy(names) + PY_TAIL;
}

// ----------------------------------------------------------------- verify ------
const VERIFY_HEAD = `// IcanVerifyNames.java -- check that the iCAN names are applied to the open program.
//
// GENERATED FILE -- produced by tools/ghidra/gen_scripts.js from tools/out/ican-fw.named.csv.
//
// Run it on the program that IcanApplyNames has already processed. It prints one line per
// recovered symbol (function or label) plus a summary that matches the "37 names ->" line
// of IcanApplyNames. Works headless on an existing project without re-importing:
//
//   analyzeHeadless <projdir> <projname> -process <program> -noanalysis
//       -scriptPath <tools/ghidra> -postScript IcanVerifyNames.java
//
//@category iCan
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.Symbol;
import ghidra.program.model.symbol.SymbolTable;

public class IcanVerifyNames extends GhidraScript {

    // addr, name, confidence, evidence -- from tools/out/ican-fw.named.csv
    private static final String[][] NAMES = {
`;

const VERIFY_TAIL = `    };

    @Override
    public void run() throws Exception {
        if (currentProgram == null) {
            printerr("iCan: no program open");
            return;
        }
        AddressSpace space = currentProgram.getAddressFactory().getDefaultAddressSpace();
        SymbolTable symbols = currentProgram.getSymbolTable();
        int ok = 0;
        int mismatch = 0;
        int missing = 0;
        for (int i = 0; i < NAMES.length; i++) {
            String[] row = NAMES[i];
            Address a = space.getAddress(Long.parseLong(row[0].substring(2), 16));
            Function f = getFunctionAt(a);
            Symbol s = (f == null) ? symbols.getPrimarySymbol(a) : null;
            String got = (f != null) ? f.getName() : (s != null ? s.getName() : null);
            if (got == null) {
                println("iCan: MISSING " + row[0] + " " + row[1]);
                missing++;
            } else if (!got.equals(row[1])) {
                println("iCan: DIFF    " + row[0] + " expected " + row[1] + ", found " + got);
                mismatch++;
            } else {
                println("iCan: ok      " + row[0] + " " + row[1]
                        + (f != null ? "  [function]" : "  [label]"));
                ok++;
            }
        }
        println("iCan: verify " + ok + "/" + NAMES.length + " ok, " + mismatch
                + " mismatch, " + missing + " missing");
    }
}
`;

function verifyScript(names) {
  return VERIFY_HEAD + tableJava(names) + '\n' + VERIFY_TAIL;
}

// ----------------------------------------------------------------- export ------
const EXPORT_HEAD = `// IcanExportDecomp.java -- write the Ghidra decompiler output of the recovered iCAN
// functions to a C file.
//
// GENERATED FILE -- produced by tools/ghidra/gen_scripts.js from tools/out/ican-fw.named.csv.
//
// Run it on the program IcanApplyNames has already processed (headless, no re-import):
//
//   analyzeHeadless <projdir> <projname> -process <program> -noanalysis
//       -scriptPath <tools/ghidra> -postScript IcanExportDecomp.java <out.c>
//
// Without an argument the file goes to ../../out/ghidra/iCan.decompiled.c next to this
// script, i.e. tools/out/ghidra/iCan.decompiled.c.
//
//@category iCan
import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStreamWriter;
import java.io.PrintWriter;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import ghidra.app.decompiler.DecompInterface;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.FunctionManager;

public class IcanExportDecomp extends GhidraScript {

    // addr, name, confidence, evidence -- from tools/out/ican-fw.named.csv
    private static final String[][] NAMES = {
`;


const EXPORT_TAIL = `    };

    @Override
    public void run() throws Exception {
        if (currentProgram == null) {
            printerr("iCan: no program open");
            return;
        }
        AddressSpace space = currentProgram.getAddressFactory().getDefaultAddressSpace();
        FunctionManager fm = currentProgram.getFunctionManager();

        // Group the table by the function that really contains each address: the label rows
        // sit inside a larger function, so they are listed in that function's header.
        Map<Address, List<String[]>> byFunc = new LinkedHashMap<Address, List<String[]>>();
        int noFunc = 0;
        for (int i = 0; i < NAMES.length; i++) {
            String[] row = NAMES[i];
            Address a = space.getAddress(Long.parseLong(row[0].substring(2), 16));
            Function f = getFunctionAt(a);
            if (f == null) {
                f = fm.getFunctionContaining(a);
            }
            if (f == null) {
                println("iCan: skip    " + row[0] + " " + row[1] + " (no function)");
                noFunc++;
                continue;
            }
            List<String[]> rows = byFunc.get(f.getEntryPoint());
            if (rows == null) {
                rows = new ArrayList<String[]>();
                byFunc.put(f.getEntryPoint(), rows);
            }
            rows.add(row);
        }

        File out = outputFile();
        PrintWriter w = new PrintWriter(new OutputStreamWriter(new FileOutputStream(out), "UTF-8"));
        int ok = 0;
        int fail = 0;
        try {
            w.println("/* iCan -- decompiler output for the recovered 4.23 names");
            w.println(" * program     : " + currentProgram.getName() + " (" + currentProgram.getLanguageID() + ")");
            w.println(" * generated by: IcanExportDecomp.java on Ghidra " + getGhidraVersion());
            w.println(" * symbols     : " + NAMES.length + " names in " + byFunc.size() + " function(s)");
            w.println(" * addresses are from VERJEN 4.23; the board under test reports ICAN-V4.29");
            w.println(" */");
            w.println();
            w.println("/* index");
            for (Map.Entry<Address, List<String[]>> e : byFunc.entrySet()) {
                List<String[]> rows = e.getValue();
                Function f = getFunctionAt(e.getKey());
                w.println(" *   " + e.getKey() + "  " + (f == null ? "?" : f.getName())
                        + (rows.size() > 1 ? "   (+" + (rows.size() - 1) + " named sub-entry)" : ""));
            }
            w.println(" */");
            w.println();

            DecompInterface ifc = new DecompInterface();
            if (!ifc.openProgram(currentProgram)) {
                throw new RuntimeException("decompiler refused the program: " + ifc.getLastMessage());
            }
            try {
                for (Map.Entry<Address, List<String[]>> e : byFunc.entrySet()) {
                    Function f = getFunctionAt(e.getKey());
                    w.println("/* ==============================================================");
                    w.println(" * " + e.getKey() + "  " + (f == null ? "?" : f.getName())
                            + (f == null ? "" : "  (" + f.getBody().getNumAddresses() + " bytes)"));
                    for (String[] row : e.getValue()) {
                        w.println(" *   " + row[0] + "  " + row[1] + "  [" + row[2] + "]  " + row[3]);
                    }
                    w.println(" * ============================================================== */");
                    if (f == null) {
                        w.println("/* function missing */");
                        w.println();
                        fail++;
                        continue;
                    }
                    DecompileResults res = ifc.decompileFunction(f, 90, monitor);
                    if (res == null || !res.decompileCompleted()) {
                        String msg = (res == null) ? "no result" : res.getErrorMessage();
                        w.println("/* DECOMPILE FAILED: " + msg + " */");
                        println("iCan: FAIL    " + e.getKey() + " " + f.getName() + " -- " + msg);
                        fail++;
                    } else {
                        w.println(res.getDecompiledFunction().getC());
                        println("iCan: ok      " + e.getKey() + " " + f.getName());
                        ok++;
                    }
                    w.println();
                }
            } finally {
                ifc.dispose();
            }
        } finally {
            w.close();
        }
        println("iCan: wrote " + out.getAbsolutePath() + "  (" + ok + " decompiled, " + fail
                + " failed, " + noFunc + " address(es) with no function)");
    }

    private File outputFile() {
        String[] args = getScriptArgs();
        if (args != null && args.length > 0 && args[0] != null && args[0].trim().length() > 0) {
            File f = new File(args[0].trim()).getAbsoluteFile();
            if (f.getParentFile() != null) {
                f.getParentFile().mkdirs();
            }
            return f;
        }
        // Default: <repo>/tools/out/ghidra/iCan.decompiled.c, derived from the imported
        // image path (<repo>/VERJEN 4.23/iCan.hex) so no path has to be configured.
        String exe = currentProgram.getExecutablePath();
        if (exe != null) {
            File imgDir = new File(exe).getAbsoluteFile().getParentFile();
            File repo = (imgDir == null) ? null : imgDir.getParentFile();
            if (repo != null) {
                File dir = new File(repo, "tools" + File.separator + "out" + File.separator + "ghidra");
                if (dir.isDirectory() || dir.mkdirs()) {
                    return new File(dir, "iCan.decompiled.c");
                }
            }
        }
        return new File(System.getProperty("java.io.tmpdir"), "iCan.decompiled.c");
    }
}
`;

function exportScript(names) {
  return EXPORT_HEAD + tableJava(names) + '\n' + EXPORT_TAIL;
}

// ------------------------------------------------------------------ main -------
const names = loadNames();
if (names.length < 2) {
  throw new Error('refusing to write empty scripts');
}
const javaPath = path.join(__dirname, 'IcanApplyNames.java');
const pyPath = path.join(__dirname, 'ican_apply_names.py');
const verifyPath = path.join(__dirname, 'IcanVerifyNames.java');
const exportPath = path.join(__dirname, 'IcanExportDecomp.java');
fs.writeFileSync(javaPath, javaScript(names), 'utf8');
fs.writeFileSync(pyPath, pythonScript(names), 'utf8');
fs.writeFileSync(verifyPath, verifyScript(names), 'utf8');
fs.writeFileSync(exportPath, exportScript(names), 'utf8');
console.log(`generated ${names.length} names ->`);
console.log('  ' + javaPath);
console.log('  ' + pyPath);
console.log('  ' + verifyPath);
console.log('  ' + exportPath);



