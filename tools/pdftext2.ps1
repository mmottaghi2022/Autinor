#
#  pdftext2.ps1 -- text out of a *modern* PDF (object streams + ToUnicode CMaps).
#
#  Why it exists next to pdftext.ps1: that one inflates content streams and collects the
#  literal ( ... ) Tj strings. Measured on MNUAL PDF\ICAN\iCan export V1.0-GB.pdf it returns
#  32 KB of fragments -- "DEFAUT" 0 hits, "fault" 0 hits -- because the file keeps its page
#  tree, fonts and text inside compressed object streams (246 /ObjStm, 0 /Type0 and
#  0 /ToUnicode visible in the plain bytes) and draws the text as hex codes that only a font
#  CMap can turn back into letters.
#
#  What this does:
#    1. inflates every FlateDecode stream of the file, object streams included,
#    2. collects every CMap (beginbfchar / beginbfrange) into one code -> text map,
#    3. walks the content streams and decodes literal AND hex strings through that map,
#       emitting a newline on T* / Td / TD / ET,
#    4. reports how much of the output really is text, so a bad run is visible instead of
#       looking like an empty manual.
#
#  Stated limitation: the CMaps of the different subset fonts are merged. If two subsets use
#  the same code for different glyphs the affected strings come out wrong -- the "letters"
#  ratio in the report is the tell.
#
#      powershell -ExecutionPolicy Bypass -File tools\pdftext2.ps1 `
#          -Path "D:\Projects\Autinor\MNUAL PDF\ICAN\iCan export V1.0-GB.pdf" `
#          -Out  "D:\Projects\Autinor\tools\out\ican-manual-gb.txt"
#
param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$Out,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $Path)) { throw "not found: $Path" }
if (-not $Out) { $Out = [System.IO.Path]::ChangeExtension($Path, '.txt') }

$csharp = @"
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Text;

public class PdfText2
{
    static readonly Encoding Latin1 = Encoding.GetEncoding(28591);

    static byte[] Inflate(byte[] data, int off, int len)
    {
        // FlateDecode payloads are zlib streams: 2 header bytes before the raw deflate data
        // (pdftext.ps1 skips them too - without that every stream fails and nothing inflates)
        if (len < 6) return null;
        try
        {
            using (var ms = new MemoryStream(data, off + 2, len - 2))
            using (var ds = new DeflateStream(ms, CompressionMode.Decompress))
            using (var res = new MemoryStream())
            {
                var buf = new byte[16384];
                int got;
                while ((got = ds.Read(buf, 0, buf.Length)) > 0) res.Write(buf, 0, got);
                return res.ToArray();
            }
        }
        catch { return null; }
    }

    static int HexVal(char c)
    {
        if (c >= '0' && c <= '9') return c - '0';
        if (c >= 'a' && c <= 'f') return c - 'a' + 10;
        if (c >= 'A' && c <= 'F') return c - 'A' + 10;
        return -1;
    }

    static List<int> HexCodes(string hex)
    {
        var clean = new StringBuilder();
        foreach (char c in hex) { if (HexVal(c) >= 0) clean.Append(c); }
        string h = clean.ToString();
        if (h.Length % 2 == 1) h = h + "0";
        var outp = new List<int>();
        if (h.Length >= 4 && h.Length % 4 == 0)
        {
            for (int i = 0; i + 3 < h.Length; i += 4)
                outp.Add(HexVal(h[i]) * 4096 + HexVal(h[i + 1]) * 256 + HexVal(h[i + 2]) * 16 + HexVal(h[i + 3]));
        }
        else
        {
            for (int i = 0; i + 1 < h.Length; i += 2)
                outp.Add(HexVal(h[i]) * 16 + HexVal(h[i + 1]));
        }
        return outp;
    }

    static string FromHex(string hex)
    {
        var sb = new StringBuilder();
        foreach (int v in HexCodes(hex)) sb.Append((char)v);
        return sb.ToString();
    }

    static void ParseCMap(string s, Dictionary<int, string> map)
    {
        int p = 0;
        while (true)
        {
            int bc = s.IndexOf("beginbfchar", p, StringComparison.Ordinal);
            int br = s.IndexOf("beginbfrange", p, StringComparison.Ordinal);
            bool isChar;
            int start;
            if (bc >= 0 && (br < 0 || bc < br)) { isChar = true; start = bc; }
            else if (br >= 0) { isChar = false; start = br; }
            else break;
            string endTag = isChar ? "endbfchar" : "endbfrange";
            int end = s.IndexOf(endTag, start, StringComparison.Ordinal);
            if (end < 0) break;
            int bodyStart = start + (isChar ? 11 : 12);
            string body = s.Substring(bodyStart, Math.Max(0, end - bodyStart));
            var toks = new List<string>();
            int i = 0;
            while (i < body.Length)
            {
                if (body[i] == '<')
                {
                    int e = body.IndexOf('>', i);
                    if (e < 0) break;
                    toks.Add(body.Substring(i, e - i + 1));
                    i = e + 1;
                }
                else i++;
            }
            if (isChar)
            {
                for (int t = 0; t + 1 < toks.Count; t += 2)
                {
                    var src = HexCodes(toks[t]);
                    if (src.Count != 1) continue;
                    if (!map.ContainsKey(src[0])) map[src[0]] = FromHex(toks[t + 1]);
                }
            }
            else
            {
                for (int t = 0; t + 2 < toks.Count; t += 3)
                {
                    var lo = HexCodes(toks[t]);
                    var hi = HexCodes(toks[t + 1]);
                    if (lo.Count != 1 || hi.Count != 1) continue;
                    var dst = HexCodes(toks[t + 2]);
                    int run = hi[0] - lo[0];
                    if (run < 0 || run > 512) continue;
                    for (int k = 0; k <= run; k++)
                    {
                        int cd = lo[0] + k;
                        if (map.ContainsKey(cd)) continue;
                        if (dst.Count > 0) map[cd] = ((char)(dst[0] + k)).ToString();
                    }
                }
            }
            p = end + endTag.Length;
        }
    }

    static void AppendContent(string s, Dictionary<int, string> map, StringBuilder sb)
    {
        int i = 0;
        bool useMap = map.Count > 20;
        while (i < s.Length)
        {
            char c = s[i];
            if (c == '(')
            {
                int depth = 1; i++;
                var raw = new StringBuilder();
                while (i < s.Length && depth > 0)
                {
                    char d = s[i];
                    if (d == '\\') { i++; if (i < s.Length) raw.Append(s[i]); }
                    else if (d == '(') { depth++; raw.Append(d); }
                    else if (d == ')') { depth--; if (depth > 0) raw.Append(d); }
                    else raw.Append(d);
                    i++;
                }
                sb.Append(raw.ToString());
                continue;
            }
            if (c == '<' && i + 1 < s.Length && s[i + 1] != '<')
            {
                int e = s.IndexOf('>', i);
                if (e < 0) break;
                string hex = s.Substring(i + 1, e - i - 1);
                foreach (int cd in HexCodes(hex))
                {
                    if (useMap)
                    {
                        string v;
                        if (map.TryGetValue(cd, out v)) sb.Append(v);
                        else if (cd >= 32 && cd < 127) sb.Append((char)cd);
                    }
                    else if (cd >= 32 && cd < 127) sb.Append((char)cd);
                }
                i = e + 1;
                continue;
            }
            if ((c == 'T' && i + 1 < s.Length && (s[i + 1] == '*' || s[i + 1] == 'd' || s[i + 1] == 'D' || s[i + 1] == 'T'))
                || (c == 'E' && i + 1 < s.Length && s[i + 1] == 'T'))
            {
                sb.Append('\n');
            }
            i++;
        }
        sb.Append('\n');
    }



    public static string Extract(byte[] b, out string stats)
    {
        string s = Latin1.GetString(b);
        var map = new Dictionary<int, string>();
        var sb = new StringBuilder();
        int streams = 0, inflated = 0, content = 0, cmaps = 0;
        int i = 0;
        while (true)
        {
            i = s.IndexOf("stream", i, StringComparison.Ordinal);
            if (i < 0) break;
            int j = s.IndexOf("endstream", i, StringComparison.Ordinal);
            if (j < 0) break;
            int st = i + 6;
            if (st < s.Length && s[st] == '\r') st++;
            if (st < s.Length && s[st] == '\n') st++;
            string hdr = s.Substring(Math.Max(0, i - 400), Math.Min(400, i));
            if (hdr.Contains("FlateDecode"))
            {
                streams++;
                byte[] inf = Inflate(b, st, j - st);
                if (inf != null)
                {
                    inflated++;
                    string txt = Latin1.GetString(inf);
                    // embedded font programs (TrueType/OpenType) inflate too and look like
                    // text to a byte scan - they are the bulk of the junk, so skip them
                    bool fontProgram = txt.Contains("glyf") || txt.Contains("cmap") || txt.Contains("GDEF")
                                       || txt.Contains("EBLC") || txt.Contains("GSUB") || txt.Contains("GPOS")
                                       || txt.Contains("OTTO")
                                       || (txt.Length > 3 && txt[0] == '\0' && txt[1] == '\u0001');
                    if (txt.Contains("beginbfchar") || txt.Contains("beginbfrange")) { ParseCMap(txt, map); cmaps++; }
                    if (!fontProgram && txt.Contains("BT") && txt.Contains("Tf")
                        && (txt.Contains("Tj") || txt.Contains("TJ")))
                    {
                        AppendContent(txt, map, sb);
                        content++;
                    }
                }
            }
            i = j + 9;
        }
        string outp = sb.ToString();
        int letters = 0;
        foreach (char ch in outp) if (char.IsLetter(ch)) letters++;
        stats = string.Format("streams={0} inflated={1} cmaps={2} content={3} codes={4} chars={5} letters={6}",
                              streams, inflated, cmaps, content, map.Count, outp.Length, letters);
        return outp;
    }
}
"@

Add-Type -TypeDefinition $csharp -Language CSharp

$bytes = [System.IO.File]::ReadAllBytes($Path)
$sw = [Diagnostics.Stopwatch]::StartNew()
$stats = ''
$text = [PdfText2]::Extract($bytes, [ref]$stats)
$sw.Stop()
[System.IO.File]::WriteAllText($Out, $text, (New-Object System.Text.UTF8Encoding $false))

if (-not $Quiet) {
    Write-Output ('pdf     : {0} ({1} bytes)' -f (Split-Path -Leaf $Path), $bytes.Length)
    Write-Output ('extract : ' + $stats)
    Write-Output ('elapsed : {0:N1} s' -f $sw.Elapsed.TotalSeconds)
    Write-Output ('written : {0} ({1} chars)' -f $Out, $text.Length)
}
