// IcanExportDecomp.java -- write the Ghidra decompiler output of the recovered iCAN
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
        { "0x00100", "Reset_Handler", "verified", "vector[0x04] = 0x101; b.w 0x10C" },
        { "0x00104", "Panic_Stub", "verified", "FE E7 (branch to self)" },
        { "0x00106", "rt_entry_stub", "verified", "mov r0,sp ; bl 0x15390 ; bl 0x114 ; bl 0x1E4" },
        { "0x00114", "init_table_runner", "inferred", "adr r0,TABLE ; ldm {sl,fp} ; loop ldm sl!,{r0-r3} ; bx r3 (ARM init-array pattern)" },
        { "0x001E4", "main", "verified", "called from 0x110 after the init table" },
        { "0x089BA", "config_apply", "inferred", "reads PASBANDE/NIVPRIN; called from handshake and from param_change_hook" },
        { "0x148FC", "serial_rx_poll_ports", "verified", "reads 0x4000D000 / 0x4000E000 via 0x15412; handles 0x02/0x03 STX/ETX" },
        { "0x1490C", "uart1_read_wrap", "verified", "ldr r0,=0x4000D000 ; bl 0x15412" },
        { "0x14942", "uart2_read_wrap", "verified", "ldr r0,=0x4000E000 ; bl 0x15412" },
        { "0x14A04", "hex_to_bin", "verified", "accepts '0'-'9' (sub 0x30,cmp 9) and 'A'-'F' (sub 0x41,cmp 5); returns 1 on error" },
        { "0x14A62", "bin_to_hex", "verified", "table 0x26462 = \"0123456789ABCDEF\", 2 chars per byte" },
        { "0x14A8E", "mem_fill", "inferred", "NOT a memset: packs 16 status bytes from ~20 globals; '1' handler calls mem_fill(sp,0x10) then bin_to_hex" },
        { "0x14BEC", "bcd2_to_byte", "verified", "(hi-'0')*10 + (lo-'0') via mul-by-9 then *16" },
        { "0x14C02", "ican_exec_command", "verified", "switch on buf[1]: '0' 0x30, '1' 0x31, '2' 0x32, '3' 0x33, '4' 0x34, '5' 0x35, '8' 0x38, 'B' 0x42" },
        { "0x14D62", "cmd_read_copy16", "verified", "memcpy(buf, 0x20000000+addr, 16)" },
        { "0x14D8A", "cmd_read_hex16", "verified", "hex_to_bin(buf+3,&hi,1) ; hex_to_bin(buf+5,&lo,1) ; bin_to_hex(RAM+addr,buf+1,16) ; ETX ; len=0x22" },
        { "0x14DD8", "cmd_write_packed32", "inferred", "stores a field-packed u32 to 0x200008EC + byte to 0x200008F0 (shifts 20/16/11/6/0)" },
        { "0x14EAC", "cmd_read_block", "inferred", "misnomer - '8' handler: hex addr-hi addr-lo data cksum; cksum=(hi+lo+data)&0xFF; store at 0x20000000+addr then param_page_dirty" },
        { "0x14FB8", "cmd_read_history", "inferred", "7 x 21-byte records selected by the 0x80ff bitmask; bit7 also appends 19 bytes bin_to_hex" },
        { "0x150FE", "cmd_ack", "verified", "writes 0x03303002 = STX '0' '0' ETX" },
        { "0x15124", "serial_task", "verified", "calls 0x149A4, 0x148FC, then 0x14C02 on buffers 0x20001D8F / 0x20001E5C" },
        { "0x151FC", "serial_task_cont", "inferred", "second half of the poll loop" },
        { "0x152DA", "serial_secondary_task", "inferred", "uses 0x20001DC0, same frame format" },
        { "0x15390", "SystemInit", "inferred", "called once from 0x108 with r0 = sp" },
        { "0x15412", "uart_read_byte", "verified", "(port, &c) -> bool; two call sites with UART1/UART2 bases" },
        { "0x182F2", "can_v_dispatch", "verified", "dispatch on incoming CAN0 id: subs #0x13 / cmp #6 (0x13..0x19), cmp #0x280, #0x290" },
        { "0x18A26", "can_v_task", "verified", "ldr r4,=0x40040000 ; can_status_get(2) ; TEC==0xFF -> retry ; can_message_get(base,1..23)" },
        { "0x19084", "can_bus_service_v", "verified", "queues 0x101/0x102 (0x19208/0x1944C) and 0x201/0x202 (0x192CE/0x194E0) through sub_0E46" },
        { "0x199F0", "can_h_task", "verified", "ldr r7/fp,=0x40041000 ; can_message_get(CAN1,obj) ; class switch on id & 0xFF0" },
        { "0x1A474", "can_bus_task", "verified", "calls can_v_task + CAN-H task; builds id=node+0x37F / +0x30F, DLC 5, payload at sp+0x28" },
        { "0x1B9DA", "param_page_dirty", "verified", "offset = ptr-0x20000000; if (offset<0x800) set page bits at 0x200011DA+4" },
        { "0x1BA58", "param_change_hook", "verified", "reads 0x20000800 & 0x7F, compares with previous, calls 0x1BA26 / 0x89BA" },
        { "0x1FA5C", "gpio_bit_set", "inferred", "ldr r2,[r0] ; 1<<r1 ; orrs ; str (used on ADC/GPIO blocks in init)" },
        { "0x1FA6A", "adc_seq_setup", "inferred", "r0 += r1<<5 ; 4-bit nibble writes at +0x40/+0x44/+0x14, enable bit at +0x10" },
        { "0x1FAD8", "can_bitrate_set", "verified", "udiv clock/bitrate, /19 TQ, table 0x26604, CTL|=0x41, [base+0xC]=BIT, [base+0x18]=BRPE; entry points 0x1FB74 can_enable (bic #1 in CTL) and 0x1FB8C can_err_read (reads [base+8]) lie inside this block" },
        { "0x1FBAC", "can_init_and_msg_api", "verified", "entry points: 0x1FBAC can_init ([base]=1, poll IF1CRQ.BUSY, clear objects 1..32), 0x1FC46 can_message_get (IF2 path), 0x1FDFE can_message_set (IF2MSK/ARB/MCTL/DA.. then IF2CRQ=obj), 0x1FFB0 can_reg_read (page base -> IRQ 55/56/57)" },
        { "0x208B2", "uart_setup", "inferred", "(base=0x4000D000/0x4000E000, baud=0x2580=9600, divider=0x60)" },
    };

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
