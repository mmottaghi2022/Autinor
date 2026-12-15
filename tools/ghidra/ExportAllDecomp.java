// ExportAllDecomp.java -- dump EVERY function of the current program as decompiled C.
// Generic on purpose: used for the x86 vendor programmer (Programmer20-8-1400.exe), not just the ARM firmware.
//   args[0] = output path
import ghidra.app.script.GhidraScript;
import ghidra.app.decompiler.*;
import ghidra.program.model.listing.*;
import java.io.*;

public class ExportAllDecomp extends GhidraScript {
    public void run() throws Exception {
        String[] a = getScriptArgs();
        if (a.length < 1) { println("ExportAllDecomp: need an output path"); return; }
        File out = new File(a[0]);
        DecompInterface di = new DecompInterface();
        di.toggleCCode(true);
        di.toggleSyntaxTree(true);
        di.openProgram(currentProgram);

        PrintWriter w = new PrintWriter(new BufferedWriter(new FileWriter(out)));
        w.println("// Ghidra decompile of " + currentProgram.getName() + "  (" + currentProgram.getLanguageID() + ")");
        FunctionManager fm = currentProgram.getFunctionManager();
        int n = 0, ok = 0;
        for (Function f : fm.getFunctions(true)) {
            if (monitor.isCancelled()) break;
            w.println();
            w.println("//==== " + f.getName() + " @ " + f.getEntryPoint() + "  (" + f.getBody().getNumAddresses() + " bytes) ====");
            DecompileResults r = di.decompileFunction(f, 60, monitor);
            if (r != null && r.decompileCompleted()) {
                w.println(r.getDecompiledFunction().getC());
                ok++;
            } else {
                w.println("// (decompile failed: " + ((r == null) ? "null result" : r.getErrorMessage()) + ")");
            }
            n++;
        }
        w.close();
        println("ExportAllDecomp: " + ok + " of " + n + " functions decompiled -> " + out.getAbsolutePath());
    }
}
