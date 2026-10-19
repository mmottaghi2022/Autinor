using System;
using System.Text;
using System.IO;
using System.Collections.Generic;
using System.Runtime.InteropServices;

static class SerTap
{
    const uint TH32CS_SNAPTHREAD = 0x00000004;
    const uint TH32CS_SNAPMODULE = 0x00000008;
    const uint TH32CS_SNAPMODULE32 = 0x00000010;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
    public struct MODULEENTRY32
    {
        public uint dwSize;
        public uint th32ModuleID;
        public uint th32ProcessID;
        public uint GlblcntUsage;
        public uint ProccntUsage;
        public IntPtr modBaseAddr;
        public uint modBaseSize;
        public IntPtr hModule;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string szModule;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExePath;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct THREADENTRY32
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ThreadID;
        public uint th32OwnerProcessID;
        public int tpBasePri;
        public int tpDeltaPri;
        public uint dwFlags;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    static extern bool Module32First(IntPtr snap, ref MODULEENTRY32 me);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    static extern bool Module32Next(IntPtr snap, ref MODULEENTRY32 me);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool Thread32First(IntPtr snap, ref THREADENTRY32 te);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool Thread32Next(IntPtr snap, ref THREADENTRY32 te);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenThread(uint access, bool inherit, uint tid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, int size, out IntPtr read);

    [StructLayout(LayoutKind.Sequential)]
    public struct FLOATING_SAVE_AREA
    {
        public uint ControlWord, StatusWord, TagWord, ErrorOffset, ErrorSelector, DataOffset, DataSelector;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 80)] public byte[] RegisterArea;
        public uint Cr0NpxState;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct CONTEXT
    {
        public uint ContextFlags;
        public uint Dr0, Dr1, Dr2, Dr3, Dr6, Dr7;
        public FLOATING_SAVE_AREA FloatSave;
        public uint SegGs, SegFs, SegEs, SegDs;
        public uint Edi, Esi, Ebx, Edx, Ecx, Eax;
        public uint Ebp, Eip, SegCs, EFlags, Esp, SegSs;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 512)] public byte[] ExtendedRegisters;
    }

    const uint CONTEXT_i386 = 0x00010000;
    const uint CONTEXT_CONTROL = CONTEXT_i386 | 0x1;
    const uint CONTEXT_INTEGER = CONTEXT_i386 | 0x2;
    const uint CONTEXT_SEGMENTS = CONTEXT_i386 | 0x4;
    const uint CONTEXT_DEBUG_REGISTERS = CONTEXT_i386 | 0x10;

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetThreadContext(IntPtr hThread, ref CONTEXT ctx);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetThreadContext(IntPtr hThread, ref CONTEXT ctx);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi)]
    static extern IntPtr GetModuleHandle(string name);
    [DllImport("kernel32.dll", CharSet = CharSet.Ansi)]
    static extern IntPtr GetProcAddress(IntPtr mod, string name);

    // ---------- debugger ----------
    [StructLayout(LayoutKind.Explicit, Size = 96)]
    public struct DEBUG_EVENT
    {
        [FieldOffset(0)] public uint dwDebugEventCode;
        [FieldOffset(4)] public uint dwProcessId;
        [FieldOffset(8)] public uint dwThreadId;
        [FieldOffset(12)] public uint ExceptionCode;
        [FieldOffset(16)] public uint ExceptionFlags;
        [FieldOffset(24)] public IntPtr ExceptionAddress;
        [FieldOffset(12)] public IntPtr hFile;      // create process / load dll
        [FieldOffset(20)] public IntPtr hThread;    // create process / create thread
        [FieldOffset(12)] public IntPtr hThreadCT;  // create thread
        [FieldOffset(92)] public uint FirstChance;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DebugActiveProcess(uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DebugActiveProcessStop(uint pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DebugSetProcessKillOnExit(bool kill);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WaitForDebugEvent(out DEBUG_EVENT de, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ContinueDebugEvent(uint pid, uint tid, uint status);

    const uint DBG_CONTINUE = 0x00010002;
    const uint DBG_EXCEPTION_NOT_HANDLED = 0x80010001;
    const uint CREATE_THREAD_DEBUG_EVENT = 2;
    const uint CREATE_PROCESS_DEBUG_EVENT = 3;
    const uint EXIT_THREAD_DEBUG_EVENT = 4;
    const uint EXIT_PROCESS_DEBUG_EVENT = 5;
    const uint LOAD_DLL_DEBUG_EVENT = 6;
    const uint EXCEPTION_DEBUG_EVENT = 1;
    const uint EXCEPTION_SINGLE_STEP = 0x80000004;
    const uint EXCEPTION_BREAKPOINT = 0x80000003;

    static uint gPid;
    static StreamWriter gLog;
    static uint gWriteFile, gReadFile;
    static uint gReadFileEx, gWaitCommEvent;
    static bool gHookTx = true, gHookRx = true, gProbe = false;
    static long gHitRF, gHitRFX, gHitWCE;
    static Dictionary<uint, IntPtr> gThreads = new Dictionary<uint, IntPtr>();
    static Dictionary<uint, uint[]> gPending = new Dictionary<uint, uint[]>();
    static Dictionary<uint, string> gHandleKind = new Dictionary<uint, string>();
    static long gTx, gRx;
    static IntPtr gProc;

    // ------------------------- helpers -------------------------
    static void Note(string s)
    {
        Console.WriteLine(s);
        if (gLog != null) { gLog.WriteLine(s); gLog.Flush(); }
    }
    static string Stamp() { return DateTime.Now.ToString("HH:mm:ss.fff"); }

    static CONTEXT NewCtx(uint flags)
    {
        var c = new CONTEXT();
        c.FloatSave.RegisterArea = new byte[80];
        c.ExtendedRegisters = new byte[512];
        c.ContextFlags = flags;
        return c;
    }

    static bool Mem(IntPtr addr, byte[] buf, int size)
    {
        IntPtr got;
        return ReadProcessMemory(gProc, addr, buf, size, out got) && (int)got == size;
    }
    static uint U32(long addr)
    {
        var b = new byte[4];
        if (!Mem(new IntPtr(addr), b, 4)) return 0xFFFFFFFF;
        return BitConverter.ToUInt32(b, 0);
    }
    static string Hex(byte[] b, int off, int len)
    {
        var sb = new StringBuilder(len * 3);
        for (int i = 0; i < len; i++) { if (i > 0) sb.Append(' '); sb.Append(b[off + i].ToString("X2")); }
        return sb.ToString();
    }
    static string Asc(byte[] b, int off, int len)
    {
        var sb = new StringBuilder(len);
        for (int i = 0; i < len; i++) { byte c = b[off + i]; sb.Append(c >= 32 && c < 127 ? (char)c : '.'); }
        return sb.ToString();
    }

    static uint K32BaseX86()
    {
        IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, gPid);
        if (snap == new IntPtr(-1)) return 0;
        uint baseAddr = 0;
        var me = new MODULEENTRY32();
        me.dwSize = (uint)Marshal.SizeOf(typeof(MODULEENTRY32));
        if (Module32First(snap, ref me))
        {
            do
            {
                if (string.Equals(me.szModule, "kernel32.dll", StringComparison.OrdinalIgnoreCase))
                { baseAddr = (uint)me.modBaseAddr.ToInt32(); break; }
            } while (Module32Next(snap, ref me));
        }
        CloseHandle(snap);
        return baseAddr;
    }

    const uint L0 = 0x1, L1 = 0x4, L2 = 0x10, L3 = 0x40;
    const uint THREAD_ALL = 0x1F03FF;

    static void ArmThread(IntPtr hThread)
    {
        var c = NewCtx(CONTEXT_DEBUG_REGISTERS);
        if (!GetThreadContext(hThread, ref c)) return;
        if (gProbe)
        {
            c.Dr0 = gWriteFile;
            c.Dr1 = gReadFile;
            c.Dr2 = gReadFileEx;
            c.Dr3 = gWaitCommEvent;
            c.Dr6 = 0;
            c.Dr7 = L0 | L1 | L2 | L3;
        }
        else
        {
            c.Dr0 = gHookTx ? gWriteFile : 0;
            c.Dr1 = gHookRx ? gReadFile : 0;
            c.Dr2 = 0;
            c.Dr3 = 0;
            c.Dr6 = 0;
            c.Dr7 = (gHookTx ? L0 : 0) | (gHookRx ? L1 : 0);
        }
        c.ContextFlags = CONTEXT_DEBUG_REGISTERS;
        SetThreadContext(hThread, ref c);
    }

    static IntPtr Th(uint tid)
    {
        IntPtr h;
        if (gThreads.TryGetValue(tid, out h)) return h;
        h = OpenThread(THREAD_ALL, false, tid);
        if (h != IntPtr.Zero) gThreads[tid] = h;
        return h;
    }

    static void SetRetBp(IntPtr hThread, uint addr, bool on)
    {
        var c = NewCtx(CONTEXT_DEBUG_REGISTERS);
        if (!GetThreadContext(hThread, ref c)) return;
        if (on) { c.Dr2 = addr; c.Dr7 |= L2; }
        else { c.Dr2 = 0; c.Dr7 &= ~L2; }
        c.ContextFlags = CONTEXT_DEBUG_REGISTERS;
        SetThreadContext(hThread, ref c);
    }

    // ------------------------- event handlers -------------------------
    static void OnWrite(uint tid)
    {
        IntPtr ht = Th(tid);
        if (ht == IntPtr.Zero) return;
        var c = NewCtx(CONTEXT_CONTROL | CONTEXT_INTEGER);
        uint esp = 0;
        if (GetThreadContext(ht, ref c)) esp = c.Esp;
        if (esp == 0) return;
        uint hFile = U32((long)esp + 4);
        uint buf = U32((long)esp + 8);
        uint len = U32((long)esp + 12);
        if (len == 0 || len > 4096 || buf == 0xFFFFFFFF) return;
        var data = new byte[len];
        if (!Mem(new IntPtr(buf), data, (int)len)) return;
        gTx++;
        Note(Stamp() + " TX h=" + hFile.ToString("X") + " n=" + len + " : " + Hex(data, 0, (int)len) + "   |" + Asc(data, 0, (int)len) + "|");
    }

    static void OnReadEntry(uint tid)
    {
        IntPtr ht = Th(tid);
        if (ht == IntPtr.Zero) return;
        var c = NewCtx(CONTEXT_CONTROL | CONTEXT_INTEGER);
        uint esp = 0;
        if (GetThreadContext(ht, ref c)) esp = c.Esp;
        if (esp == 0) return;
        uint ret = U32(esp);
        uint buf = U32((long)esp + 8);
        uint len = U32((long)esp + 12);
        uint pRead = U32((long)esp + 16);
        if (ret != 0 && ret != 0xFFFFFFFF && buf != 0xFFFFFFFF && len > 0 && len < 65536)
        {
            gPending[tid] = new uint[] { ret, U32((long)esp + 4), buf, len, pRead };
            SetRetBp(ht, ret, true);
        }
    }

    static void OnReadReturn(uint tid, uint addr)
    {
        uint[] p;
        if (!gPending.TryGetValue(tid, out p) || p[0] != addr) return;
        gPending.Remove(tid);
        IntPtr ht = Th(tid);
        if (ht != IntPtr.Zero) SetRetBp(ht, 0, false);
        uint got = U32(p[4]);
        if (got == 0 || got > 65536) return;
        if (p[3] < got) got = p[3];
        var data = new byte[got];
        if (!Mem(new IntPtr(p[2]), data, (int)got)) return;
        gRx++;
        Note(Stamp() + " RX h=" + p[1].ToString("X") + " n=" + got + " : " + Hex(data, 0, (int)got) + "   |" + Asc(data, 0, (int)got) + "|");
    }

    static uint Handle(ref DEBUG_EVENT de)
    {
        switch (de.dwDebugEventCode)
        {
            case CREATE_PROCESS_DEBUG_EVENT:
                if (de.hFile != IntPtr.Zero) CloseHandle(de.hFile);
                if (de.hThread != IntPtr.Zero) ArmThread(de.hThread);
                return DBG_CONTINUE;
            case CREATE_THREAD_DEBUG_EVENT:
                if (de.hThreadCT != IntPtr.Zero) ArmThread(de.hThreadCT);
                return DBG_CONTINUE;
            case EXCEPTION_DEBUG_EVENT:
                if (de.ExceptionCode == EXCEPTION_BREAKPOINT) return DBG_CONTINUE;
                if (de.ExceptionCode != EXCEPTION_SINGLE_STEP) return DBG_EXCEPTION_NOT_HANDLED;
                uint addr = (uint)de.ExceptionAddress.ToInt32();
                if (gProbe)
                {
                    if (addr == gWriteFile) OnWrite(de.dwThreadId);
                    else if (addr == gReadFile) { if (gHitRF++ < 4) Note(Stamp() + " HIT ReadFile (tid=" + de.dwThreadId + ")"); }
                    else if (addr == gReadFileEx) { if (gHitRFX++ < 4) Note(Stamp() + " HIT ReadFileEx (tid=" + de.dwThreadId + ")"); }
                    else if (addr == gWaitCommEvent) { if (gHitWCE++ < 4) Note(Stamp() + " HIT WaitCommEvent (tid=" + de.dwThreadId + ")"); }
                    return DBG_CONTINUE;
                }
                if (gHookTx && addr == gWriteFile) { OnWrite(de.dwThreadId); return DBG_CONTINUE; }
                if (gHookRx && addr == gReadFile) { OnReadEntry(de.dwThreadId); return DBG_CONTINUE; }
                if (gHookRx) OnReadReturn(de.dwThreadId, addr);
                return DBG_CONTINUE;
            default:
                return DBG_CONTINUE;
        }
    }

    static int Main(string[] args)
    {
        if (args.Length < 2) { Console.WriteLine("SerTap <pid> <logfile> [seconds]"); return 2; }
        gPid = uint.Parse(args[0]);
        gLog = new StreamWriter(args[1], true, Encoding.UTF8);
        gLog.AutoFlush = true;
        int secs = args.Length > 2 ? int.Parse(args[2]) : 30;
        if (args.Length > 3)
        {
            string m = args[3].ToLowerInvariant();
            gProbe = (m == "probe");
            gHookTx = (m == "tx" || m == "both" || gProbe);
            gHookRx = (m == "rx" || m == "both");
        }

        gProc = OpenProcess(0x1F0FFF, false, gPid);
        if (gProc == IntPtr.Zero) gProc = OpenProcess(0x0410, false, gPid);
        if (gProc == IntPtr.Zero) { Note("cannot OpenProcess err=" + Marshal.GetLastWin32Error()); return 3; }

        uint k32T = K32BaseX86();
        IntPtr k32S = GetModuleHandle("kernel32.dll");
        if (k32T == 0) { Note("cannot locate target kernel32"); return 4; }
        uint selfBase = (uint)k32S.ToInt32();
        uint wf = (uint)GetProcAddress(k32S, "WriteFile").ToInt32();
        uint rf = (uint)GetProcAddress(k32S, "ReadFile").ToInt32();
        gWriteFile = k32T + (wf - selfBase);
        gReadFile = k32T + (rf - selfBase);
        IntPtr pRFX = GetProcAddress(k32S, "ReadFileEx");
        IntPtr pWCE = GetProcAddress(k32S, "WaitCommEvent");
        gReadFileEx = pRFX == IntPtr.Zero ? 0 : k32T + ((uint)pRFX.ToInt32() - selfBase);
        gWaitCommEvent = pWCE == IntPtr.Zero ? 0 : k32T + ((uint)pWCE.ToInt32() - selfBase);
        Note("=== SerTap pid=" + gPid + " at " + Stamp());
        Note("mode: hookTx=" + gHookTx + " hookRx=" + gHookRx);
        Note("kernel32 self=" + selfBase.ToString("X8") + " target=" + k32T.ToString("X8"));
        Note("WriteFile=" + gWriteFile.ToString("X8") + " ReadFile=" + gReadFile.ToString("X8"));

        DebugSetProcessKillOnExit(false);
        if (!DebugActiveProcess(gPid)) { Note("DebugActiveProcess failed err=" + Marshal.GetLastWin32Error()); return 5; }

        IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        if (snap != new IntPtr(-1))
        {
            var te = new THREADENTRY32();
            te.dwSize = (uint)Marshal.SizeOf(typeof(THREADENTRY32));
            if (Thread32First(snap, ref te))
            {
                do
                {
                    if (te.th32OwnerProcessID != gPid) continue;
                    IntPtr ht = OpenThread(THREAD_ALL, false, te.th32ThreadID);
                    if (ht != IntPtr.Zero) { ArmThread(ht); CloseHandle(ht); }
                } while (Thread32Next(snap, ref te));
            }
            CloseHandle(snap);
        }
        Note("attached; breakpoints armed on WriteFile/ReadFile");

        DateTime deadline = DateTime.UtcNow.AddSeconds(secs);
        var de = new DEBUG_EVENT();
        while (DateTime.UtcNow < deadline)
        {
            if (!WaitForDebugEvent(out de, 250)) continue;
            uint status = DBG_CONTINUE;
            try { status = Handle(ref de); }
            catch (Exception ex) { Note("!handler " + ex.GetType().Name + ": " + ex.Message); }
            if (de.dwDebugEventCode == EXIT_PROCESS_DEBUG_EVENT) { ContinueDebugEvent(de.dwProcessId, de.dwThreadId, DBG_CONTINUE); break; }
            ContinueDebugEvent(de.dwProcessId, de.dwThreadId, status);
        }
        Note("=== detach after " + secs + "s   TX=" + gTx + " RX=" + gRx
             + "  hits: ReadFile=" + gHitRF + " ReadFileEx=" + gHitRFX + " WaitCommEvent=" + gHitWCE);
        DebugActiveProcessStop(gPid);
        gLog.Close();
        return 0;
    }
}


