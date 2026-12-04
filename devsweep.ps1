#Requires -Version 5.1
<#
.SYNOPSIS
    DevSweep - a safe, precise developer disk cleaner for Windows.

.DESCRIPTION
    Finds regenerable developer junk (node_modules, Flutter / Gradle / Rust / .NET build
    output, framework caches, package-manager caches, IDE caches) and removes only what
    you select. Source code, git history, uncommitted work, .env files, keystores and
    anything tracked by git are never touched.

    Made By Savan Gadhiya - https://github.com/savangadhiya2003

.EXAMPLE
    devsweep                     # scan all fixed drives + global caches, pick what to clean
.EXAMPLE
    devsweep D:\Projects         # scan one folder only
.EXAMPLE
    devsweep -DryRun -Detailed   # show everything that would be removed, delete nothing
.EXAMPLE
    devsweep -Caches             # global caches only (npm, Gradle, pub, NuGet, ...)
.EXAMPLE
    devsweep -OlderThan 30 -Yes  # clean projects untouched for 30+ days without prompts

.LINK
    https://github.com/savangadhiya2003/devsweep
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string[]]$Path,
    [switch]$Projects,
    [switch]$Caches,
    [switch]$DryRun,
    [switch]$Yes,
    [switch]$All,
    [int]$OlderThan = 0,
    [string[]]$Exclude,
    [switch]$Gui,
    [switch]$Detailed,
    [switch]$Json,
    [switch]$NoBanner,
    [switch]$NoColor,
    [switch]$Version,
    [switch]$Help,
    [switch]$Update,
    [switch]$Uninstall
)

# --------------------------------------------------------------------------------------
#  Identity
# --------------------------------------------------------------------------------------
$script:AppName    = 'DevSweep'
$script:AppVersion = '1.1.1'
$script:Author     = 'Savan Gadhiya'
$script:GitHubUser = 'savangadhiya2003'
$script:RepoSlug   = 'savangadhiya2003/devsweep'
$script:RepoUrl    = "https://github.com/$script:RepoSlug"
$script:InstallUrl = "https://raw.githubusercontent.com/$script:RepoSlug/main/install.ps1"
$script:HomeDir    = Join-Path $env:LOCALAPPDATA 'DevSweep'

# --------------------------------------------------------------------------------------
#  Native engine (compiled once per session). Does the heavy file-system work fast and
#  NEVER follows symlinks / junctions, so it cannot escape into folders it was not given.
# --------------------------------------------------------------------------------------
$script:EngineSource = @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

namespace DevSweepCore
{
    public class Rule
    {
        public string Id;
        public string[] Names;    // folder names; a trailing * means "starts with"
        public string[] Markers;  // any-of; must exist next to the folder (wildcards / sub/paths ok)
        public string[] Inside;   // any-of; must exist inside the folder
        public string[] OnlyExt;  // if set, the folder may only contain files with these extensions
    }

    public class Candidate
    {
        public string Path;
        public string Parent;
        public string RuleId;
    }

    public class SizeInfo
    {
        public long Bytes;
        public long Files;
        public int Errors;
        public List<string> Sensitive = new List<string>();
        public string Release;
    }

    public class DeleteResult
    {
        public long Bytes;
        public long Files;
        public int Errors;
        public string FirstError;
        public bool RootRemoved;
        internal Action<long> Progress;
        internal int Last;
    }

    public static class Engine
    {
        [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int nStdHandle);
        [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint mode);
        [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint mode);

        static void Report(Action<long> cb, long v) { try { cb(v); } catch { } }

        public static bool EnableVirtualTerminal()
        {
            try
            {
                IntPtr h = GetStdHandle(-11);
                uint mode;
                if (!GetConsoleMode(h, out mode)) return false;
                if ((mode & 0x4) != 0) return true;
                return SetConsoleMode(h, mode | 0x4);
            }
            catch { return false; }
        }

        static bool IsLink(FileAttributes a) { return (a & FileAttributes.ReparsePoint) != 0; }

        public static string ToLong(string p)
        {
            if (p.StartsWith(@"\\?\")) return p;
            p = System.IO.Path.GetFullPath(p);
            if (p.StartsWith(@"\\")) return @"\\?\UNC\" + p.Substring(2);
            return @"\\?\" + p;
        }

        static string Norm(string p)
        {
            try { return System.IO.Path.GetFullPath(p).TrimEnd('\\'); } catch { return p.TrimEnd('\\'); }
        }

        public static bool WildMatch(string text, string pattern)
        {
            int t = 0, p = 0, starP = -1, starT = 0;
            while (t < text.Length)
            {
                if (p < pattern.Length && (pattern[p] == '?' || char.ToLowerInvariant(pattern[p]) == char.ToLowerInvariant(text[t]))) { t++; p++; }
                else if (p < pattern.Length && pattern[p] == '*') { starP = p++; starT = t; }
                else if (starP >= 0) { p = starP + 1; t = ++starT; }
                else return false;
            }
            while (p < pattern.Length && pattern[p] == '*') p++;
            return p == pattern.Length;
        }

        static string[] ListNames(string dir)
        {
            try
            {
                string[] e = Directory.GetFileSystemEntries(dir);
                for (int i = 0; i < e.Length; i++) e[i] = System.IO.Path.GetFileName(e[i]);
                return e;
            }
            catch { return new string[0]; }
        }

        static bool Exists(string p) { return File.Exists(p) || Directory.Exists(p); }

        static bool MarkerExists(string dir, string marker, ref string[] names)
        {
            if (marker.IndexOf('/') >= 0 || marker.IndexOf('\\') >= 0)
                return Exists(System.IO.Path.Combine(dir, marker.Replace('/', '\\')));
            if (marker.IndexOf('*') >= 0 || marker.IndexOf('?') >= 0)
            {
                if (names == null) names = ListNames(dir);
                foreach (string n in names) if (WildMatch(n, marker)) return true;
                return false;
            }
            return Exists(System.IO.Path.Combine(dir, marker));
        }

        public static bool RuleMatches(string parent, string candidate, Rule r)
        {
            string[] names = null;
            return Matches(parent, candidate, r, ref names);
        }

        static bool Matches(string parent, string candidate, Rule r, ref string[] names)
        {
            if (r.Markers != null && r.Markers.Length > 0)
            {
                bool any = false;
                foreach (string m in r.Markers) { if (MarkerExists(parent, m, ref names)) { any = true; break; } }
                if (!any) return false;
            }
            if (r.Inside != null && r.Inside.Length > 0)
            {
                bool any = false;
                string[] inner = null;
                foreach (string m in r.Inside) { if (MarkerExists(candidate, m, ref inner)) { any = true; break; } }
                if (!any) return false;
            }
            if (r.OnlyExt != null && r.OnlyExt.Length > 0)
            {
                try
                {
                    if (Directory.GetDirectories(candidate).Length > 0) return false;
                    foreach (string f in Directory.GetFiles(candidate))
                    {
                        string ext = System.IO.Path.GetExtension(f);
                        bool ok = false;
                        foreach (string e in r.OnlyExt) if (string.Equals(e, ext, StringComparison.OrdinalIgnoreCase)) { ok = true; break; }
                        if (!ok) return false;
                    }
                }
                catch { return false; }
            }
            return true;
        }

        public static List<Candidate> Scan(string root, Rule[] rules, string[] skipNames, string[] skipPaths, int maxDepth, Action<string, int, int> progress)
        {
            List<Candidate> found = new List<Candidate>();
            Dictionary<string, List<Rule>> exact = new Dictionary<string, List<Rule>>(StringComparer.OrdinalIgnoreCase);
            List<KeyValuePair<string, Rule>> prefixes = new List<KeyValuePair<string, Rule>>();
            foreach (Rule r in rules)
            {
                foreach (string n in r.Names)
                {
                    if (n.EndsWith("*")) { prefixes.Add(new KeyValuePair<string, Rule>(n.TrimEnd('*'), r)); continue; }
                    List<Rule> l;
                    if (!exact.TryGetValue(n, out l)) { l = new List<Rule>(); exact[n] = l; }
                    l.Add(r);
                }
            }
            Dictionary<string, bool> skipN = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            if (skipNames != null) foreach (string s in skipNames) skipN[s] = true;
            Dictionary<string, bool> skipP = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            if (skipPaths != null) foreach (string s in skipPaths) if (!string.IsNullOrEmpty(s)) skipP[Norm(s)] = true;

            int last = Environment.TickCount;
            int visited = 0;
            Stack<KeyValuePair<string, int>> stack = new Stack<KeyValuePair<string, int>>();
            stack.Push(new KeyValuePair<string, int>(root, 0));
            while (stack.Count > 0)
            {
                KeyValuePair<string, int> cur = stack.Pop();
                string dir = cur.Key;
                visited++;
                if (progress != null && Environment.TickCount - last > 60) { last = Environment.TickCount; try { progress(dir, visited, found.Count); } catch { } }
                if (skipP.ContainsKey(Norm(dir))) continue;
                if (File.Exists(System.IO.Path.Combine(dir, ".devsweepignore"))) continue;

                string[] subs;
                try { subs = Directory.GetDirectories(dir); } catch { continue; }
                Array.Sort(subs, StringComparer.OrdinalIgnoreCase);
                string[] names = null;
                for (int i = subs.Length - 1; i >= 0; i--)
                {
                    string sub = subs[i];
                    FileAttributes a;
                    try { a = File.GetAttributes(sub); } catch { continue; }
                    if (IsLink(a)) continue;   // never follow or delete symlinks / junctions
                    string name = System.IO.Path.GetFileName(sub);

                    Rule hit = null;
                    List<Rule> list;
                    if (exact.TryGetValue(name, out list))
                        foreach (Rule r in list) { if (Matches(dir, sub, r, ref names)) { hit = r; break; } }
                    if (hit == null)
                        foreach (KeyValuePair<string, Rule> kv in prefixes)
                            if (name.StartsWith(kv.Key, StringComparison.OrdinalIgnoreCase) && Matches(dir, sub, kv.Value, ref names)) { hit = kv.Value; break; }
                    if (hit != null)
                    {
                        Candidate c = new Candidate();
                        c.Path = sub; c.Parent = dir; c.RuleId = hit.Id;
                        found.Add(c);
                        continue;   // never descend into a match
                    }

                    if (skipN.ContainsKey(name)) continue;
                    if ((a & FileAttributes.System) != 0 && (a & FileAttributes.Hidden) != 0) continue;
                    if (name.StartsWith(".")) continue;
                    if (cur.Value + 1 <= maxDepth) stack.Push(new KeyValuePair<string, int>(sub, cur.Value + 1));
                }
            }
            return found;
        }

        public static SizeInfo Measure(string path, string[] sensitive, string[] release, DateTime cutoffUtc, Action<long> progress)
        {
            SizeInfo m = new SizeInfo();
            int last = Environment.TickCount;
            string root = ToLong(path);
            Stack<string> stack = new Stack<string>();
            stack.Push(root);
            while (stack.Count > 0)
            {
                string d = stack.Pop();
                try
                {
                    foreach (FileSystemInfo fi in new DirectoryInfo(d).EnumerateFileSystemInfos())
                    {
                        FileAttributes a = fi.Attributes;
                        if (IsLink(a)) continue;
                        if ((a & FileAttributes.Directory) != 0) { stack.Push(fi.FullName); continue; }
                        if (fi.LastWriteTimeUtc > cutoffUtc) continue;
                        m.Files++;
                        m.Bytes += ((FileInfo)fi).Length;
                        if (progress != null && (m.Files & 127) == 0 && Environment.TickCount - last > 60) { last = Environment.TickCount; Report(progress, m.Bytes); }
                        if (sensitive != null && m.Sensitive.Count < 25)
                            foreach (string p in sensitive)
                                if (WildMatch(fi.Name, p)) { m.Sensitive.Add(fi.FullName.Substring(root.Length).TrimStart('\\')); break; }
                        if (release != null && m.Release == null)
                            foreach (string p in release)
                                if (WildMatch(fi.Name, p)) { m.Release = fi.FullName.Substring(root.Length).TrimStart('\\'); break; }
                    }
                }
                catch { m.Errors++; }
            }
            return m;
        }

        static void Fail(DeleteResult r, Exception e)
        {
            r.Errors++;
            if (r.FirstError == null) r.FirstError = e.Message;
        }

        public static DeleteResult DeleteTree(string path, bool removeRoot, DateTime cutoffUtc, Action<long> progress)
        {
            DeleteResult r = new DeleteResult();
            r.Progress = progress;
            r.Last = Environment.TickCount;
            string p = ToLong(path);
            try
            {
                FileAttributes ra = File.GetAttributes(p);
                if (IsLink(ra)) { r.Errors++; r.FirstError = "refusing to delete through a link"; return r; }
            }
            catch (Exception e) { Fail(r, e); return r; }

            bool empty = DeleteChildren(p, cutoffUtc, r);
            if (removeRoot && empty)
            {
                try { ClearReadOnly(p); Directory.Delete(p, false); r.RootRemoved = true; }
                catch (Exception e) { Fail(r, e); }
            }
            return r;
        }

        static void ClearReadOnly(string p)
        {
            FileAttributes a = File.GetAttributes(p);
            if ((a & FileAttributes.ReadOnly) != 0) File.SetAttributes(p, a & ~FileAttributes.ReadOnly);
        }

        static bool DeleteChildren(string dir, DateTime cutoff, DeleteResult r)
        {
            FileSystemInfo[] entries;
            try { entries = new DirectoryInfo(dir).GetFileSystemInfos(); }
            catch (Exception e) { Fail(r, e); return false; }

            bool empty = true;
            foreach (FileSystemInfo fi in entries)
            {
                FileAttributes a = fi.Attributes;
                bool isDir = (a & FileAttributes.Directory) != 0;
                DateTime stamp = fi.LastWriteTimeUtc;

                if (IsLink(a))
                {
                    // Remove only the link itself. Its target is never opened or touched.
                    if (stamp > cutoff) { empty = false; continue; }
                    try { if (isDir) Directory.Delete(fi.FullName, false); else File.Delete(fi.FullName); }
                    catch (Exception e) { empty = false; Fail(r, e); }
                    continue;
                }

                if (isDir)
                {
                    bool subEmpty = DeleteChildren(fi.FullName, cutoff, r);
                    if (subEmpty && stamp <= cutoff)
                    {
                        try { ClearReadOnly(fi.FullName); Directory.Delete(fi.FullName, false); }
                        catch (Exception e) { empty = false; Fail(r, e); }
                    }
                    else empty = false;
                    continue;
                }

                if (stamp > cutoff) { empty = false; continue; }
                long len = ((FileInfo)fi).Length;
                try
                {
                    if ((a & (FileAttributes.ReadOnly | FileAttributes.Hidden | FileAttributes.System)) != 0)
                        File.SetAttributes(fi.FullName, FileAttributes.Normal);
                    File.Delete(fi.FullName);
                    r.Bytes += len; r.Files++;
                    if (r.Progress != null && Environment.TickCount - r.Last > 60) { r.Last = Environment.TickCount; Report(r.Progress, r.Bytes); }
                }
                catch (Exception e) { empty = false; Fail(r, e); }
            }
            return empty;
        }
    }
}
'@

function Initialize-Engine {
    if (-not ('DevSweepCore.Engine' -as [type])) {
        Add-Type -TypeDefinition $script:EngineSource -Language CSharp -ErrorAction Stop
    }
}

# --------------------------------------------------------------------------------------
#  Console helpers
# --------------------------------------------------------------------------------------
$script:Quiet = [bool]$Json
$script:UseColor = -not $NoColor -and -not $env:NO_COLOR
$script:CanStatus = $false
try { $script:CanStatus = (-not [Console]::IsOutputRedirected) -and -not $script:Quiet } catch { }

function W {
    param([string]$Text = '', [ConsoleColor]$Fg = 'Gray', [switch]$NoNewline, $Bg = $null)
    if ($script:Quiet) { return }
    $p = @{ Object = $Text; NoNewline = $NoNewline }
    if ($script:UseColor) {
        $p.ForegroundColor = $Fg
        if ($null -ne $Bg) { $p.BackgroundColor = $Bg }
    }
    Write-Host @p
}

function Get-ConsoleWidth {
    try { return [Math]::Max(40, [Console]::WindowWidth) } catch { return 100 }
}

function Write-Status([string]$Text) {
    if (-not $script:CanStatus -or $script:Fancy) { return }
    $w = (Get-ConsoleWidth) - 1
    if ($Text.Length -gt $w) { $Text = $Text.Substring(0, 24) + '...' + $Text.Substring($Text.Length - ($w - 27)) }
    [Console]::Write("`r" + $Text.PadRight($w))
}

function Clear-Status {
    if (-not $script:CanStatus -or $script:Fancy) { return }
    $w = (Get-ConsoleWidth) - 1
    [Console]::Write("`r" + (' ' * $w) + "`r")
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:N2} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return ('{0:N0} B' -f $Bytes)
}

function Format-Age($Days) {
    if ($null -eq $Days) { return '' }
    if ($Days -lt 1) { return 'today' }
    if ($Days -lt 45) { return ('{0}d ago' -f [int]$Days) }
    if ($Days -lt 365) { return ('{0}mo ago' -f [int]($Days / 30)) }
    return ('{0:N1}y ago' -f ($Days / 365))
}

# --------------------------------------------------------------------------------------
#  Rich terminal UI: 24-bit colour, animation and arrow-key menus. Used only when the
#  console supports VT sequences and input is a real keyboard; otherwise plain output.
# --------------------------------------------------------------------------------------
$script:Fancy = $false
$script:E = [string][char]27
$script:Clock = [Diagnostics.Stopwatch]::StartNew()
$script:G = @{
    Ptr = [string][char]0x25BA; On = [string][char]0x25A0; Off = [string][char]0x25A1; Part = [string][char]0x25AA
    Full = [string][char]0x2588; Light = [string][char]0x2591; Med = [string][char]0x2592; Dark = [string][char]0x2593
    Dot = [string][char]0x25CF; Ring = [string][char]0x25CB; Up = [string][char]0x2191; Down = [string][char]0x2193
    Right = [string][char]0x2192; Left = [string][char]0x2190; Line = [string][char]0x2500; Check = [string][char]0x221A
    Arrow = [string][char]0x203A; Mid = [string][char]0x00B7; TriUp = [string][char]0x25B2; TriDown = [string][char]0x25BC
}
$script:S = @{
    R = "$script:E[0m"; FgR = "$script:E[39m"; B = "$script:E[1m"; NB = "$script:E[22m"
    Cyan = "$script:E[38;2;0;220;255m"; Violet = "$script:E[38;2;190;90;255m"; Yellow = "$script:E[38;2;255;214;10m"
    Green = "$script:E[38;2;70;230;130m"; Red = "$script:E[38;2;255;95;95m"; Orange = "$script:E[38;2;255;170;60m"
    White = "$script:E[38;2;240;240;250m"; Gray = "$script:E[38;2;165;165;180m"; Dim = "$script:E[38;2;105;105;125m"
    SelBg = "$script:E[48;2;34;38;78m"
}
$script:AnsiRx = New-Object Text.RegularExpressions.Regex ("$([char]27)\[[0-9;?]*[A-Za-z]")
$script:HeaderCache = @{}
$script:BodyRow = 1
$script:Act = @{ Title = ''; Start = 0; Last = -1000 }
$script:Tips = @(
    'Your source code, .git folders and .env files are never touched.',
    'Put an empty .devsweepignore file in any folder to protect it.',
    'Inside git repos, only folders listed in .gitignore are cleaned.',
    'Release APK / AAB builds are never pre-selected.',
    'Every deleted path is logged in %LOCALAPPDATA%\DevSweep\logs.',
    'Symlinks and junctions are never followed.'
)

function Initialize-Fancy {
    $script:Fancy = $false
    if (-not $script:UseColor -or -not $script:CanStatus -or $script:Quiet -or $env:DEVSWEEP_PLAIN) { return }
    try { $script:Fancy = [DevSweepCore.Engine]::EnableVirtualTerminal() } catch { $script:Fancy = $false }
}

function Get-ConsoleHeight {
    try { return [Math]::Max(15, [Console]::WindowHeight) } catch { return 30 }
}

function Paint([string]$Text, [string]$Style) { return $script:S[$Style] + $Text + $script:S.FgR }
function Bold([string]$Text, [string]$Style = 'White') { return $script:S.B + $script:S[$Style] + $Text + $script:S.FgR + $script:S.NB }
function Get-Visible([string]$Text) { return $script:AnsiRx.Replace($Text, '') }

function Limit-Line([string]$Line, [int]$Max) {
    $out = New-Object Text.StringBuilder
    $n = 0; $i = 0
    while ($i -lt $Line.Length) {
        if ($Line[$i] -eq [char]27) {
            $m = $script:AnsiRx.Match($Line, $i)
            if ($m.Success -and $m.Index -eq $i) { [void]$out.Append($m.Value); $i += $m.Length; continue }
        }
        if ($n -lt $Max) { [void]$out.Append($Line[$i]); $n++ }
        $i++
    }
    return $out.ToString()
}

function Limit-Path([string]$P, [int]$Max) {
    if ($Max -lt 12) { $Max = 12 }
    if ($P.Length -le $Max) { return $P }
    $keep = $Max - 3
    $head = [int]($keep * 0.4)
    return $P.Substring(0, $head) + '...' + $P.Substring($P.Length - ($keep - $head))
}

function Get-GradColor([double]$T, [double]$White = 0) {
    if ($T -lt 0) { $T = 0 } elseif ($T -gt 1) { $T = 1 }
    $r = 190 * $T; $g = 220 - 130 * $T; $b = 255.0
    if ($White -gt 0) { $r += (255 - $r) * $White; $g += (255 - $g) * $White; $b += (255 - $b) * $White }
    return "$script:E[38;2;$([int]$r);$([int]$g);$([int]$b)m"
}

function Get-Gradient([string]$Text, [double]$Glow = -100) {
    $sb = New-Object Text.StringBuilder
    $n = $Text.Length
    for ($x = 0; $x -lt $n; $x++) {
        $ch = $Text[$x]
        if ($ch -eq ' ') { [void]$sb.Append(' '); continue }
        $d = [Math]::Abs($x - $Glow)
        $wh = 0; if ($d -lt 5) { $wh = (5 - $d) / 5 * 0.9 }
        [void]$sb.Append((Get-GradColor ($x / [Math]::Max(1, $n - 1)) $wh)).Append($ch)
    }
    [void]$sb.Append($script:S.FgR)
    return $sb.ToString()
}

function Get-Badges {
    $e = $script:E
    return "$e[48;2;255;214;10m$e[38;2;15;15;15m$e[1m Made By $script:Author $e[0m  $e[48;2;125;45;205m$e[38;2;255;255;255m$e[1m GitHub @$script:GitHubUser $e[0m"
}

function Get-HeaderLines([switch]$Compact, [double]$Glow = -100) {
    $w = Get-ConsoleWidth; $h = Get-ConsoleHeight
    if (-not $Compact -and $w -ge 74 -and $h -ge 30) {
        $lines = @('')
        foreach ($row in Get-BannerRows) { $lines += '  ' + (Get-Gradient $row $Glow) }
        $lines += ''
        $lines += '  ' + (Paint 'Safe & precise developer disk cleaner for Windows' 'White') + '   ' + (Paint "v$script:AppVersion" 'Dim')
        $lines += '  ' + (Get-Badges) + '  ' + (Paint $script:RepoUrl 'Dim')
        $lines += ''
        return $lines
    }
    return @('', ('  ' + (Bold (Get-Gradient 'DEVSWEEP')) + '  ' + (Paint "v$script:AppVersion" 'Dim') + '   ' + (Get-Badges)),
             ('  ' + (Paint ($script:G.Line * [Math]::Max(10, [Math]::Min(90, $w - 4))) 'Dim')), '')
}

function Get-Header([switch]$Compact) {
    $key = '{0}|{1}|{2}' -f [bool]$Compact, (Get-ConsoleWidth), (Get-ConsoleHeight)
    if (-not $script:HeaderCache.ContainsKey($key)) { $script:HeaderCache[$key] = @(Get-HeaderLines -Compact:$Compact) }
    return $script:HeaderCache[$key]
}

# Draws a full screen: header at the very top, then the body. Lines never wrap.
function Write-Frame {
    param([string[]]$Body = @(), [switch]$Compact, [switch]$NoClip)
    $e = $script:E
    $w = Get-ConsoleWidth; $h = Get-ConsoleHeight
    $head = @(Get-Header -Compact:$Compact)
    $lines = @($head) + @($Body)
    if (-not $NoClip -and $lines.Count -gt $h - 1) { $lines = $lines[0..($h - 2)] }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("$e[?25l")
    if ($NoClip) { [void]$sb.Append("$e[2J$e[H") } else { [void]$sb.Append("$e[H") }
    foreach ($l in $lines) {
        $x = [string]$l
        if ((Get-Visible $x).Length -gt $w - 1) { $x = Limit-Line $x ($w - 1) }
        [void]$sb.Append($x).Append("$e[K$e[0m`n")
    }
    [void]$sb.Append("$e[J")
    [Console]::Write($sb.ToString())
    $script:BodyRow = $head.Count + 1
}

function Show-Intro {
    $e = $script:E
    [Console]::Write("$e[?25l$e[2J$e[H")
    $w = Get-ConsoleWidth; $h = Get-ConsoleHeight
    if ($env:DEVSWEEP_NO_ANIM -or $w -lt 74 -or $h -lt 30) { Write-Frame @(); return }
    $rows = @(Get-BannerRows)
    # reveal the logo row by row
    [Console]::Write("`n")
    foreach ($row in $rows) { [Console]::Write('  ' + (Get-Gradient $row) + "`n"); Start-Sleep -Milliseconds 28 }
    # then a shine sweeps across it
    $sb = New-Object Text.StringBuilder
    $width = $rows[0].Length
    for ($glow = -6; $glow -le $width + 6; $glow += 5) {
        [void]$sb.Clear()
        [void]$sb.Append("$e[2;1H")
        foreach ($row in $rows) { [void]$sb.Append('  ').Append((Get-Gradient $row $glow)).Append("$e[K`n") }
        [Console]::Write($sb.ToString())
        Start-Sleep -Milliseconds 22
    }
    Write-Frame @()
}

function Get-Bar([double]$Frac, [int]$Width, [int]$Tick) {
    $G = $script:G
    $sb = New-Object Text.StringBuilder
    if ($Frac -lt 0) {
        # indeterminate: a glowing block slides back and forth
        $glyphs = @($G.Light, $G.Med, $G.Dark, $G.Full, $G.Full, $G.Full, $G.Full, $G.Full, $G.Full, $G.Dark, $G.Med, $G.Light)
        $band = $glyphs.Count
        $span = [Math]::Max(1, $Width - $band)
        $p = $Tick % (2 * $span); if ($p -gt $span) { $p = 2 * $span - $p }
        for ($x = 0; $x -lt $Width; $x++) {
            $k = $x - $p
            if ($k -ge 0 -and $k -lt $band) { [void]$sb.Append((Get-GradColor ($x / $Width))).Append($glyphs[$k]) }
            else { [void]$sb.Append($script:S.Dim).Append($G.Light) }
        }
    }
    else {
        # determinate: gradient fill with a moving shine
        if ($Frac -gt 1) { $Frac = 1 }
        $filled = [int][Math]::Round($Frac * $Width)
        $glow = ($Tick % ($Width + 14)) - 7
        for ($x = 0; $x -lt $Width; $x++) {
            if ($x -lt $filled) {
                $d = [Math]::Abs($x - $glow); $wh = 0; if ($d -lt 4) { $wh = (4 - $d) / 4 * 0.75 }
                [void]$sb.Append((Get-GradColor ($x / $Width) $wh)).Append($G.Full)
            }
            else { [void]$sb.Append($script:S.Dim).Append($G.Light) }
        }
    }
    [void]$sb.Append($script:S.FgR)
    return $sb.ToString()
}

function Start-Activity([string]$Title) {
    $script:Act.Title = $Title
    $script:Act.Start = $script:Clock.ElapsedMilliseconds
    $script:Act.Last = -1000
    if ($script:Fancy) { Write-Frame @() }
}

# One animated status block under the header. Cheap to call often (self-throttled).
function Update-Activity {
    param([string]$Detail = '', [string[]]$Stats = @(), [double]$Frac = -1, [switch]$Force)
    if (-not $script:Fancy) {
        $t = '  ' + $script:Act.Title
        if ($Stats) { $t += '   ' + (Get-Visible ($Stats -join '   ')) }
        if ($Detail) { $t += '   ' + $Detail }
        Write-Status $t
        return
    }
    $now = $script:Clock.ElapsedMilliseconds
    if (-not $Force -and ($now - $script:Act.Last) -lt 45) { return }
    $script:Act.Last = $now
    $G = $script:G; $e = $script:E
    $tick = [int]($now / 55)
    $w = Get-ConsoleWidth
    $barW = [Math]::Max(20, [Math]::Min(56, $w - 14))
    $frames = @(($G.Dot + $G.Ring + $G.Ring), ($G.Ring + $G.Dot + $G.Ring), ($G.Ring + $G.Ring + $G.Dot), ($G.Ring + $G.Dot + $G.Ring))
    $spin = $frames[[int]($now / 160) % 4]
    $lines = New-Object Collections.Generic.List[string]
    $lines.Add('')
    $lines.Add('  ' + (Paint $spin 'Cyan') + '  ' + (Bold $script:Act.Title) + '   ' + (Paint ('{0:N1}s' -f (($now - $script:Act.Start) / 1000)) 'Dim'))
    $lines.Add('')
    $pct = ''; if ($Frac -ge 0) { $pct = '  ' + (Bold ('{0,3:N0}%' -f ([Math]::Min([double]1, [double]$Frac) * 100))) }
    $lines.Add('  ' + (Get-Bar $Frac $barW $tick) + $pct)
    $lines.Add('')
    foreach ($s in $Stats) { $lines.Add('  ' + $s) }
    if ($Detail) { $lines.Add('  ' + (Paint ($G.Arrow + ' ' + (Limit-Path $Detail ($w - 8))) 'Gray')) } else { $lines.Add('') }
    $lines.Add('')
    $lines.Add('  ' + (Paint ('Tip: ' + $script:Tips[[int]($now / 4500) % $script:Tips.Count]) 'Dim'))
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("$e[?25l$e[$($script:BodyRow);1H")
    foreach ($l in $lines) {
        $x = $l
        if ((Get-Visible $x).Length -gt $w - 1) { $x = Limit-Line $x ($w - 1) }
        [void]$sb.Append($x).Append("$e[K$e[0m`n")
    }
    [void]$sb.Append("$e[J")
    [Console]::Write($sb.ToString())
}

function Get-KeyHints([object[]]$Pairs) {
    $parts = foreach ($p in $Pairs) { (Paint $p[0] 'Cyan') + ' ' + (Paint $p[1] 'Dim') }
    return '  ' + ($parts -join '    ')
}

function Read-Key { return [Console]::ReadKey($true) }

# Arrow-key menu. Returns the chosen index, or -1 for Esc / q.
function Select-Option {
    param([string]$Title, [string[]]$Intro = @(), [object[]]$Options, [int]$Default = 0)
    $G = $script:G; $e = $script:E
    $i = [Math]::Max(0, [Math]::Min($Default, $Options.Count - 1))
    while ($true) {
        $body = New-Object Collections.Generic.List[string]
        foreach ($l in $Intro) { $body.Add($l) }
        $body.Add('')
        $body.Add('  ' + (Bold $Title))
        $body.Add('')
        for ($k = 0; $k -lt $Options.Count; $k++) {
            $o = $Options[$k]
            $label = '{0,-34}' -f $o.Label
            $right = '{0,10}' -f $o.Right
            if ($k -eq $i) {
                $body.Add($script:S.SelBg + ' ' + (Paint $G.Ptr 'Cyan') + '  ' + (Bold $label) + (Paint $right 'Yellow') + '   ' + (Paint $o.Hint 'Gray') + "$e[K")
            }
            else {
                $body.Add('    ' + (Paint $label 'Gray') + (Paint $right 'Dim'))
            }
        }
        $body.Add('')
        $body.Add((Get-KeyHints @(@("$($G.Up)$($G.Down)", 'move'), @('Enter', 'select'), @('Esc', 'back'))))
        Write-Frame $body
        $key = Read-Key
        $name = $key.Key.ToString()
        if ($name -eq 'UpArrow' -or $name -eq 'K') { $i = ($i - 1 + $Options.Count) % $Options.Count; continue }
        if ($name -eq 'DownArrow' -or $name -eq 'J' -or $name -eq 'Tab') { $i = ($i + 1) % $Options.Count; continue }
        if ($name -eq 'Home') { $i = 0; continue }
        if ($name -eq 'End') { $i = $Options.Count - 1; continue }
        if ($name -eq 'Enter') { return $i }
        if ($name -eq 'Escape' -or $name -eq 'Q') { return -1 }
        $c = [string]$key.KeyChar
        if ($c -match '^[1-9]$' -and [int]$c -le $Options.Count) { return ([int]$c - 1) }
    }
}

function Get-Mark($Items) {
    $all = @($Items).Count
    $sel = @($Items | Where-Object { $_.Selected }).Count
    if ($sel -eq 0) { return (Paint $script:G.Off 'Dim') }
    if ($sel -eq $all) { return (Paint $script:G.On 'Green') }
    return (Paint $script:G.Part 'Yellow')
}

function Get-SelectionLine($Groups) {
    $sel = @($Groups | ForEach-Object { $_.Items } | Where-Object { $_.Selected })
    $bytes = [long](($sel | Measure-Object Bytes -Sum).Sum)
    $np = @($sel | Where-Object { $_.Kind -eq 'project' }).Count
    $nc = @($sel | Where-Object { $_.Kind -eq 'cache' }).Count
    $m = $script:G.Mid
    return '  ' + (Paint 'Selected ' 'Gray') + (Bold (Format-Size $bytes) 'Green') + (Paint "   $m   $np project folder(s)   $m   $nc cache(s)" 'Gray')
}

# Checklist: groups first, then (right arrow) the single folders inside a group.
function Invoke-Picker($Groups) {
    $G = $script:G; $e = $script:E
    $level = 0; $gi = 0; $ii = 0; $top0 = 0; $top1 = 0
    while ($true) {
        $w = Get-ConsoleWidth; $h = Get-ConsoleHeight
        $view = [Math]::Max(4, $h - @(Get-Header).Count - 9)
        $body = New-Object Collections.Generic.List[string]
        $body.Add('')
        if ($level -eq 0) {
            $body.Add('  ' + (Bold 'Choose what to clean') + '   ' + (Paint "Space ticks a group  $($G.Mid)  $($G.Right) opens it to pick single folders" 'Dim'))
            $body.Add('')
            $rows = New-Object Collections.Generic.List[object]
            $section = ''
            for ($k = 0; $k -lt $Groups.Count; $k++) {
                if ($Groups[$k].Section -ne $section) {
                    $section = $Groups[$k].Section
                    if ($section -eq 'project') { $rows.Add(@{ G = -1; T = 'PROJECT FOLDERS' }) } else { $rows.Add(@{ G = -1; T = 'GLOBAL CACHES' }) }
                }
                $rows.Add(@{ G = $k; T = '' })
            }
            $cur = 0
            for ($r = 0; $r -lt $rows.Count; $r++) { if ($rows[$r].G -eq $gi) { $cur = $r } }
            if ($cur -lt $top0) { $top0 = $cur }
            if ($cur -ge $top0 + $view) { $top0 = $cur - $view + 1 }
            if ($top0 -gt 0 -and $cur -eq $top0 -and $rows[$cur - 1].G -eq -1) { $top0-- }
            $end = [Math]::Min($rows.Count, $top0 + $view)
            if ($top0 -gt 0) { $body.Add('     ' + (Paint "$($G.TriUp) more" 'Dim')) }
            for ($r = $top0; $r -lt $end; $r++) {
                $row = $rows[$r]
                if ($row.G -lt 0) { $body.Add('  ' + (Paint $row.T 'Violet')); continue }
                $grp = $Groups[$row.G]
                $label = $grp.Label; if ($label.Length -gt 48) { $label = $label.Substring(0, 47) + '.' }
                $count = '            '
                if ($grp.Section -eq 'project') { $count = ('{0,4} folder' -f $grp.Items.Count); if ($grp.Items.Count -ne 1) { $count += 's' } else { $count += ' ' } }
                $note = ''
                $flagged = @($grp.Items | Where-Object { $_.Flag -and -not $_.Selected }).Count
                if ($grp.Caution) { $note = '! ' + $grp.Caution } elseif ($flagged) { $note = "! $flagged with release builds" }
                $sizeStyle = 'Cyan'; if ($grp.Bytes -ge 1GB) { $sizeStyle = 'Yellow' }
                $core = (Get-Mark $grp.Items) + '  ' + (Paint ('{0,-48}' -f $label) 'White') + (Paint $count 'Dim') + '  ' + (Paint ('{0,10}' -f (Format-Size $grp.Bytes)) $sizeStyle) + '  ' + (Paint $note 'Orange')
                if ($row.G -eq $gi) { $body.Add($script:S.SelBg + ' ' + (Paint $G.Ptr 'Cyan') + ' ' + $core + "$e[K") } else { $body.Add('   ' + $core) }
            }
            if ($end -lt $rows.Count) { $body.Add('     ' + (Paint "$($G.TriDown) more" 'Dim')) }
            $body.Add('')
            $body.Add((Get-SelectionLine $Groups))
            $body.Add('')
            $body.Add((Get-KeyHints @(@("$($G.Up)$($G.Down)", 'move'), @('Space', 'tick'), @($G.Right, 'folders'), @('A/N', 'all/none'), @('Enter', 'done'), @('Esc', 'back'))))
        }
        else {
            $grp = $Groups[$gi]
            $items = $grp.Items
            $body.Add('  ' + (Bold $grp.Label) + '   ' + (Paint "Space ticks a folder  $($G.Mid)  $($G.Left) back to groups" 'Dim'))
            $body.Add('')
            if ($ii -lt $top1) { $top1 = $ii }
            if ($ii -ge $top1 + $view) { $top1 = $ii - $view + 1 }
            $end = [Math]::Min($items.Count, $top1 + $view)
            if ($top1 -gt 0) { $body.Add('     ' + (Paint "$($G.TriUp) more" 'Dim')) }
            for ($k = $top1; $k -lt $end; $k++) {
                $it = $items[$k]
                $mark = Paint $G.Off 'Dim'; if ($it.Selected) { $mark = Paint $G.On 'Green' }
                $age = ''; if ($it.Kind -eq 'project') { $age = Format-Age $it.AgeDays }
                $flag = ''; if ($it.Flag) { $flag = '  ' + (Paint ('! ' + $it.Flag) 'Orange') }
                $pathRoom = [Math]::Max(20, $w - 40 - (Get-Visible $flag).Length)
                $more = ''; if ($it.Kind -eq 'cache' -and @($it.Paths).Count -gt 1) { $more = Paint " (+$(@($it.Paths).Count - 1) more)" 'Dim' }
                $core = $mark + '  ' + (Paint ('{0,10}' -f (Format-Size $it.Bytes)) 'Yellow') + '  ' + (Paint ('{0,-9}' -f $age) 'Dim') + '  ' + (Paint (Limit-Path $it.Path $pathRoom) 'White') + $more + $flag
                if ($k -eq $ii) { $body.Add($script:S.SelBg + ' ' + (Paint $G.Ptr 'Cyan') + ' ' + $core + "$e[K") } else { $body.Add('   ' + $core) }
            }
            if ($end -lt $items.Count) { $body.Add('     ' + (Paint "$($G.TriDown) more" 'Dim')) }
            $body.Add('')
            $body.Add((Get-SelectionLine $Groups))
            $body.Add('')
            $body.Add((Get-KeyHints @(@("$($G.Up)$($G.Down)", 'move'), @('Space', 'tick'), @('A/N', 'all/none'), @($G.Left, 'back'))))
        }
        Write-Frame $body
        $key = (Read-Key).Key.ToString()
        if ($level -eq 0) {
            $n = $Groups.Count
            if ($key -eq 'UpArrow' -or $key -eq 'K') { if ($gi -gt 0) { $gi-- } }
            elseif ($key -eq 'DownArrow' -or $key -eq 'J') { if ($gi -lt $n - 1) { $gi++ } }
            elseif ($key -eq 'PageUp') { $gi = [Math]::Max(0, $gi - $view) }
            elseif ($key -eq 'PageDown') { $gi = [Math]::Min($n - 1, $gi + $view) }
            elseif ($key -eq 'Home') { $gi = 0 }
            elseif ($key -eq 'End') { $gi = $n - 1 }
            elseif ($key -eq 'Spacebar') {
                $on = @($Groups[$gi].Items | Where-Object { -not $_.Selected }).Count -gt 0
                foreach ($it in $Groups[$gi].Items) { $it.Selected = $on }
            }
            elseif ($key -eq 'RightArrow' -or $key -eq 'O') { $level = 1; $ii = 0; $top1 = 0 }
            elseif ($key -eq 'A') { foreach ($grp in $Groups) { foreach ($it in $grp.Items) { $it.Selected = $true } } }
            elseif ($key -eq 'N') { foreach ($grp in $Groups) { foreach ($it in $grp.Items) { $it.Selected = $false } } }
            elseif ($key -eq 'Enter') { return $true }
            elseif ($key -eq 'Escape' -or $key -eq 'Q') { return $false }
        }
        else {
            $n = $Groups[$gi].Items.Count
            if ($key -eq 'UpArrow' -or $key -eq 'K') { if ($ii -gt 0) { $ii-- } }
            elseif ($key -eq 'DownArrow' -or $key -eq 'J') { if ($ii -lt $n - 1) { $ii++ } }
            elseif ($key -eq 'PageUp') { $ii = [Math]::Max(0, $ii - $view) }
            elseif ($key -eq 'PageDown') { $ii = [Math]::Min($n - 1, $ii + $view) }
            elseif ($key -eq 'Home') { $ii = 0 }
            elseif ($key -eq 'End') { $ii = $n - 1 }
            elseif ($key -eq 'Spacebar') { $it = $Groups[$gi].Items[$ii]; $it.Selected = -not $it.Selected; if ($ii -lt $n - 1) { $ii++ } }
            elseif ($key -eq 'A') { foreach ($it in $Groups[$gi].Items) { $it.Selected = $true } }
            elseif ($key -eq 'N') { foreach ($it in $Groups[$gi].Items) { $it.Selected = $false } }
            elseif ($key -in @('LeftArrow', 'Backspace', 'Escape', 'Enter', 'Q')) { $level = 0 }
        }
    }
}

function Get-DriveOf($Item) {
    $root = ''
    try { $root = [IO.Path]::GetPathRoot([string]$Item.Path) } catch { }
    if (-not $root) { return 'Other' }
    return $root.TrimEnd('\')
}

function Show-ProtectedPage($Skipped) {
    Write-Frame @() -NoClip
    Show-Skipped $Skipped 1000
    W ''
    W '  Press any key to go back' DarkGray
    [void](Read-Key)
}

function Confirm-Clean($Groups) {
    $G = $script:G
    while ($true) {
        $sel = @($Groups | ForEach-Object { $_.Items } | Where-Object { $_.Selected })
        if (-not $sel) {
            $c = Select-Option 'Nothing is selected yet.' @() @(
                @{ Label = 'Choose items'; Right = ''; Hint = 'open the checklist' },
                @{ Label = 'Back to menu'; Right = ''; Hint = '' })
            if ($c -eq 0) { [void](Invoke-Picker $Groups); continue }
            return 'back'
        }
        $proj = @($sel | Where-Object { $_.Kind -eq 'project' })
        $cache = @($sel | Where-Object { $_.Kind -eq 'cache' })
        $pb = [long](($proj | Measure-Object Bytes -Sum).Sum)
        $cb = [long](($cache | Measure-Object Bytes -Sum).Sum)
        $intro = @(
            '',
            ('  ' + (Bold 'Ready to clean')),
            '',
            ('     ' + (Paint ('{0,5}' -f $proj.Count) 'White') + (Paint '  project folders   ' 'Gray') + (Paint ('{0,10}' -f (Format-Size $pb)) 'Yellow')),
            ('     ' + (Paint ('{0,5}' -f $cache.Count) 'White') + (Paint '  caches            ' 'Gray') + (Paint ('{0,10}' -f (Format-Size $cb)) 'Yellow')),
            ('     ' + (Paint ($G.Line * 36) 'Dim')),
            ('     ' + (Bold '       Total        ') + (Bold ('{0,10}' -f (Format-Size ($pb + $cb))) 'Green')),
            '',
            ('  ' + (Paint 'Everything here is rebuilt by your tools or re-downloaded when needed.' 'Gray')),
            ('  ' + (Paint 'Source code, git history and private files are never touched.' 'Gray'))
        )
        $c = Select-Option 'Start cleaning?' $intro @(
            @{ Label = 'Yes, clean it now'; Right = (Format-Size ($pb + $cb)); Hint = 'permanently deletes what is listed above' },
            @{ Label = 'Adjust selection'; Right = ''; Hint = 'open the checklist' },
            @{ Label = 'Back to menu'; Right = ''; Hint = '' })
        if ($c -eq 0) { return 'yes' }
        if ($c -eq 1) { [void](Invoke-Picker $Groups); continue }
        return 'back'
    }
}

# Where to look. Returns @{ Paths; Projects; Caches } or $null to quit.
function Select-ScanScope {
    $intro = @(
        '',
        ('  ' + (Paint 'DevSweep finds build output, dependencies and caches your tools can recreate,' 'Gray')),
        ('  ' + (Paint 'shows you what it found, and never touches your code or private files.' 'Gray'))
    )
    while ($true) {
        $c = Select-Option 'What should DevSweep scan?' $intro @(
            @{ Label = 'Everything'; Right = ''; Hint = 'all drives + global caches  (recommended)' },
            @{ Label = 'One drive'; Right = ''; Hint = 'pick C:, D: ...' },
            @{ Label = 'A specific folder'; Right = ''; Hint = 'e.g. D:\Projects' },
            @{ Label = 'Only global caches'; Right = ''; Hint = 'npm, Gradle, pub, NuGet, VS Code ...' })
        if ($c -lt 0) { return $null }
        if ($c -eq 0) { return @{ Paths = @(); Projects = $true; Caches = $true } }
        if ($c -eq 3) { return @{ Paths = @(); Projects = $false; Caches = $true } }
        if ($c -eq 1) {
            $drives = @()
            foreach ($d in [IO.DriveInfo]::GetDrives()) { try { if ($d.DriveType -eq 'Fixed' -and $d.IsReady) { $drives += $d } } catch { } }
            $opts = @(foreach ($d in $drives) {
                $label = $d.Name.TrimEnd('\'); if ($d.VolumeLabel) { $label += "  $($d.VolumeLabel)" }
                @{ Label = $label; Right = (Format-Size $d.AvailableFreeSpace); Hint = ('free of {0}' -f (Format-Size $d.TotalSize)) }
            })
            $k = Select-Option 'Which drive?' $intro $opts
            if ($k -lt 0) { continue }
            # global caches live on the Windows drive, so include them when that drive is picked
            $sys = ($drives[$k].Name.TrimEnd('\') -ieq $env:SystemDrive)
            return @{ Paths = @($drives[$k].RootDirectory.FullName); Projects = $true; Caches = $sys }
        }
        if ($c -eq 2) {
            $msg = ''
            while ($true) {
                $body = @($intro) + @('', ('  ' + (Bold 'Type or paste a folder path, then press Enter')), ('  ' + (Paint 'Leave it empty to go back.' 'Dim')), '')
                if ($msg) { $body += '  ' + (Paint $msg 'Red'); $body += '' }
                Write-Frame $body
                [Console]::Write("  $($script:S.Cyan)$($script:G.Ptr)$($script:S.FgR) $script:E[?25h")
                $p = [Console]::ReadLine()
                [Console]::Write("$script:E[?25l")
                if ($null -eq $p -or -not $p.Trim()) { break }
                $p = $p.Trim().Trim('"')
                if (Test-Path -LiteralPath $p -PathType Container) { return @{ Paths = @($p); Projects = $true; Caches = $false } }
                $msg = "Folder not found: $p"
            }
        }
    }
}

function Get-BannerRows {
    if ($script:BannerRows) { return $script:BannerRows }
    $letters = @{
        D = @('######] ', '##[==##]', '##|  ##|', '##|  ##|', '######[}', '{=====} ')
        E = @('#######]', '##[====}', '#####]  ', '##[==}  ', '#######]', '{======}')
        V = @('##]   ##]', '##|   ##|', '##|   ##|', '{##] ##[}', ' {####[} ', '  {===}  ')
        S = @('#######]', '##[====}', '#######]', '{====##|', '#######|', '{======}')
        W = @('##]    ##]', '##|    ##|', '##| #] ##|', '##|###]##|', '{###[###[}', ' {==}{==} ')
        P = @('######] ', '##[==##]', '######[}', '##[===} ', '##|     ', '{=}     ')
    }
    $word = 'DEVSWEEP'
    $rows = for ($i = 0; $i -lt 6; $i++) {
        $line = ''
        foreach ($ch in $word.ToCharArray()) { $line += $letters[[string]$ch][$i] }
        $line.Replace('#', [string][char]0x2588).Replace('=', [string][char]0x2550).Replace('|', [string][char]0x2551).
              Replace('[', [string][char]0x2554).Replace(']', [string][char]0x2557).Replace('{', [string][char]0x255A).Replace('}', [string][char]0x255D)
    }
    $script:BannerRows = @($rows)
    return $script:BannerRows
}

function Show-Banner {
    $rows = Get-BannerRows
    W ''
    $vt = $false
    if ($script:UseColor -and $script:CanStatus) {
        try { $vt = [DevSweepCore.Engine]::EnableVirtualTerminal() } catch { $vt = $false }
    }
    if ($vt) {
        $e = [char]27
        $from = @(0, 220, 255); $to = @(190, 80, 255)
        foreach ($row in $rows) {
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.Append('  ')
            $n = $row.Length
            for ($x = 0; $x -lt $n; $x++) {
                $t = $x / [Math]::Max(1, $n - 1)
                $r = [int]($from[0] + ($to[0] - $from[0]) * $t)
                $g = [int]($from[1] + ($to[1] - $from[1]) * $t)
                $b = [int]($from[2] + ($to[2] - $from[2]) * $t)
                [void]$sb.Append("$e[38;2;$r;$g;${b}m").Append($row[$x])
            }
            [void]$sb.Append("$e[0m")
            [Console]::WriteLine($sb.ToString())
        }
    }
    else {
        $colors = 'Cyan', 'Cyan', 'Blue', 'Blue', 'Magenta', 'Magenta'
        for ($i = 0; $i -lt 6; $i++) { W ('  ' + $rows[$i]) $colors[$i] }
    }
    W ''
    W '  Safe & precise developer disk cleaner for Windows' White -NoNewline
    W ("   v$script:AppVersion") DarkGray
    W ''
    W '  ' -NoNewline
    W " Made By $script:Author " Black -Bg Yellow -NoNewline
    W '  ' -NoNewline
    W " GitHub @$script:GitHubUser " White -Bg DarkMagenta -NoNewline
    W '  ' -NoNewline
    W $script:RepoUrl DarkCyan
    W ''
}

function Show-Footer {
    W ''
    W '  ------------------------------------------------------------------' DarkGray
    W '  ' -NoNewline
    W "$script:AppName" Cyan -NoNewline
    W ' | ' DarkGray -NoNewline
    W "Made By $script:Author" Yellow -NoNewline
    W ' | ' DarkGray -NoNewline
    W "github.com/$script:GitHubUser" Magenta
    W '  Saved you space? A star on GitHub helps others find it:  ' DarkGray -NoNewline
    W $script:RepoUrl DarkCyan
    W ''
}

function Show-Help {
    W '  USAGE' White
    W '    devsweep [paths...] [options]'
    W ''
    W '  WHAT IT DOES' White
    W '    1. Scans your drives (or the paths you give) for regenerable dev folders'
    W '    2. Measures global caches (npm, Yarn, Gradle, pub, NuGet, Cargo, pip, IDEs ...)'
    W '    3. Shows a list - you choose - then removes only what you selected'
    W ''
    W '  OPTIONS' White
    $opts = @(
        @('-Projects', 'only scan project folders (node_modules, build, target ...)'),
        @('-Caches', 'only global tool caches'),
        @('-DryRun', 'show what would be removed, delete nothing'),
        @('-Detailed', 'list every folder, and why protected ones were skipped'),
        @('-OlderThan <days>', 'only projects not modified for this many days'),
        @('-Exclude <paths>', 'never scan these folders (comma separated)'),
        @('-All', 'also pre-select "caution" items (venvs, Maven repo, ...)'),
        @('-Yes', 'no prompts: clean the pre-selected items'),
        @('-Gui', 'pick items in a sortable window (Windows PowerShell)'),
        @('-Json', 'machine-readable scan report (never deletes)'),
        @('-NoBanner / -NoColor', 'plain output'),
        @('-Update', 'update DevSweep to the latest version'),
        @('-Uninstall', 'remove DevSweep from this PC'),
        @('-Version', 'print version')
    )
    foreach ($o in $opts) { W ('    {0,-22}' -f $o[0]) Cyan -NoNewline; W $o[1] }
    W ''
    W '  SAFETY' White
    W '    - Only folders a build tool can recreate, identified by name AND a marker file'
    W '      (node_modules needs package.json, build needs pubspec.yaml / build.gradle ...)'
    W '    - Inside a git repo, a folder must be git-ignored and contain no tracked files'
    W '    - Folders holding private files (.env, *.jks, *.keystore, *.pem ...) are protected'
    W '      unless that file is just a copy of one in your project'
    W '    - Symlinks / junctions are never followed; a .devsweepignore file protects a folder'
    W '    - Every deleted path is written to a log in %LOCALAPPDATA%\DevSweep\logs'
    W ''
    W '  EXAMPLES' White
    W '    devsweep                       scan everything, choose interactively'
    W '    devsweep D:\Work -DryRun       preview one folder'
    W '    devsweep -OlderThan 30 -Yes    clean projects idle for 30+ days'
    W '    devsweep -Caches               caches only'
    W ''
}

# --------------------------------------------------------------------------------------
#  What can be cleaned
# --------------------------------------------------------------------------------------
function New-Rule {
    param(
        [string]$Id, [string]$Group, [string[]]$Names, [string[]]$Markers = @(),
        [string[]]$Inside = @(), [string[]]$OnlyExt = @(),
        [ValidateSet('deps', 'build', 'cache')][string]$Kind = 'build',
        [switch]$NeedGitIgnore, [string]$Caution = ''
    )
    [pscustomobject]@{
        Id = $Id; Group = $Group; Names = $Names; Markers = $Markers; Inside = $Inside; OnlyExt = $OnlyExt
        Kind = $Kind; NeedGitIgnore = [bool]$NeedGitIgnore; Caution = $Caution
    }
}

# Order matters: the first rule whose markers match wins (e.g. "build" next to pubspec.yaml is Flutter).
function Get-ProjectRules {
    $gradleFiles = @('build.gradle', 'build.gradle.kts')
    $web = 'Web framework caches  (.next, .nuxt, .angular ...)'
    $jsTools = 'JS tool caches  (.turbo, .parcel-cache, .nx, .cache)'
    $py = 'Python caches  (__pycache__, .pytest_cache ...)'
    @(
        New-Rule 'node'      'Node.js packages  (node_modules)'              @('node_modules') @('package.json') -Kind deps
        New-Rule 'flutter'   'Flutter / Dart  (build, .dart_tool)'            @('build', '.dart_tool') @('pubspec.yaml')
        New-Rule 'gradle'    'Android / Gradle  (build, .gradle, .cxx)'       @('build', '.cxx', '.externalNativeBuild') $gradleFiles
        New-Rule 'gradlep'   'Android / Gradle  (build, .gradle, .cxx)'       @('.gradle') @('settings.gradle', 'settings.gradle.kts', 'gradlew', 'build.gradle', 'build.gradle.kts') -Kind cache
        New-Rule 'pods'      'CocoaPods  (Pods)'                              @('Pods') @('Podfile') -Inside @('Manifest.lock') -Kind deps
        New-Rule 'cmake'     'C / C++ CMake  (build, cmake-build-*)'          @('build', 'cmake-build-*') @('CMakeLists.txt') -Inside @('CMakeCache.txt')
        New-Rule 'rust'      'Rust  (target)'                                 @('target') @('Cargo.toml') -Inside @('CACHEDIR.TAG', '.rustc_info.json', 'debug', 'release')
        New-Rule 'maven'     'Java / Scala  (target)'                         @('target') @('pom.xml', 'build.sbt')
        New-Rule 'dotnet'    '.NET  (bin, obj)'                               @('bin', 'obj') @('*.csproj', '*.fsproj', '*.vbproj')
        New-Rule 'next'      $web                                             @('.next') @('package.json')
        New-Rule 'nuxt'      $web                                             @('.nuxt', '.output') @('nuxt.config.*')
        New-Rule 'svelte'    $web                                             @('.svelte-kit') @('svelte.config.*')
        New-Rule 'angular'   $web                                             @('.angular') @('angular.json')
        New-Rule 'jscache'   $jsTools                                         @('.turbo', '.parcel-cache', '.nx', '.docusaurus', '.astro') @('package.json') -Kind cache
        New-Rule 'gatsby'    $jsTools                                         @('.cache') @('gatsby-config.*') -Kind cache
        New-Rule 'jsout'     'JS build output  (dist, build, out, coverage)'  @('dist', 'build', 'out', 'coverage', '.nyc_output', 'storybook-static') @('package.json') -NeedGitIgnore
        New-Rule 'pycache'   $py                                              @('__pycache__') -OnlyExt @('.pyc', '.pyo') -Kind cache
        New-Rule 'pytools'   $py                                              @('.pytest_cache', '.mypy_cache', '.ruff_cache') -Kind cache
        New-Rule 'tox'       $py                                              @('.tox', '.nox') @('tox.ini', 'noxfile.py', 'pyproject.toml', 'setup.py', 'setup.cfg') -Kind cache
        New-Rule 'composer'  'PHP Composer  (vendor)'                         @('vendor') @('composer.json') -Inside @('autoload.php') -Kind deps
        New-Rule 'elixir'    'Elixir  (_build, deps)'                         @('_build', 'deps') @('mix.exs')
        New-Rule 'haskell'   'Haskell  (.stack-work, dist-newstyle)'          @('.stack-work') @('stack.yaml')
        New-Rule 'cabal'     'Haskell  (.stack-work, dist-newstyle)'          @('dist-newstyle') @('*.cabal', 'cabal.project')
        New-Rule 'swift'     'Swift  (.build)'                                @('.build') @('Package.swift')
        New-Rule 'zig'       'Zig  (zig-cache, zig-out)'                      @('zig-cache', '.zig-cache', 'zig-out') @('build.zig')
        New-Rule 'unity'     'Unity  (Library, Temp, obj)'                    @('Library', 'Temp', 'obj') @('ProjectSettings/ProjectVersion.txt')
        New-Rule 'unreal'    'Unreal Engine  (Intermediate, DerivedDataCache)' @('Intermediate', 'DerivedDataCache') @('*.uproject')
        New-Rule 'godot'     'Godot  (.godot)'                                @('.godot') @('project.godot') -Kind cache
        New-Rule 'venv'      'Python virtual envs  (.venv, venv)'             @('.venv', 'venv') -Inside @('pyvenv.cfg') -Kind deps -Caution 'may hold packages you installed by hand'
        New-Rule 'terraform' 'Terraform  (.terraform)'                        @('.terraform') @('*.tf') -Kind deps -Caution 'run terraform init afterwards'
        New-Rule 'vs'        'Visual Studio local state  (.vs)'               @('.vs') @('*.sln', '*.slnx') -Kind cache -Caution 'also stores breakpoints & window layout'
    )
}

# Never descend into these while scanning (system folders, package stores, VCS internals).
$script:SkipNames = @(
    'Windows', 'Program Files', 'Program Files (x86)', 'ProgramData', '$Recycle.Bin', 'System Volume Information',
    'Recovery', 'PerfLogs', '$WINDOWS.~BT', '$Windows.~WS', 'Windows.old', 'MSOCache', 'Config.Msi', 'AppData',
    'node_modules', 'site-packages', 'dist-packages', 'bower_components', 'Pods', 'vendor'
)

# Private files: a folder containing one of these is protected (unless it is a copy of a project file).
$script:SensitivePatterns = @(
    '.env', '.env.*', '*.jks', '*.keystore', 'key.properties', '*.pem', '*.key', '*.p12', '*.pfx', '*.p8',
    '*.mobileprovision', 'id_rsa*', 'id_ed25519*', '*.kdbx', 'credentials.json', 'service-account*.json',
    '*.tfstate', '*.sqlite', '*.sqlite3', '*.db'
)
# Release builds you may want to keep: such folders are listed but NOT pre-selected.
$script:ReleasePatterns = @('*release*.apk', '*release*.aab', '*.ipa', '*.msix', '*.msixbundle', '*.appx', '*.appxbundle')

function New-Cache {
    param([string]$Id, [string]$Label, [string[]]$Paths, [string]$Caution = '', [int]$AgeDays = 0,
          [scriptblock]$Run = $null, [string]$Tool = '')
    [pscustomobject]@{ Id = $Id; Label = $Label; Paths = $Paths; Caution = $Caution; AgeDays = $AgeDays; Run = $Run; Tool = $Tool }
}

function Get-EnvOr([string]$Name, [string]$Default) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ($v) { return $v } else { return $Default }
}

# Only cache folders are listed - never config or credential files that live next to them
# (gradle.properties, .m2\settings.xml, .cargo\credentials.toml, .npmrc, pub credentials ...).
function Get-CacheDefs {
    $L = $env:LOCALAPPDATA; $R = $env:APPDATA; $H = $env:USERPROFILE
    $gradle = Get-EnvOr 'GRADLE_USER_HOME' "$H\.gradle"
    $pub    = Get-EnvOr 'PUB_CACHE' "$L\Pub\Cache"
    $cargo  = Get-EnvOr 'CARGO_HOME' "$H\.cargo"
    $gopath = (Get-EnvOr 'GOPATH' "$H\go").Split(';')[0]
    $hf     = Get-EnvOr 'HF_HOME' "$H\.cache\huggingface"
    $torch  = Get-EnvOr 'TORCH_HOME' "$H\.cache\torch"

    $editors = @()
    foreach ($ed in 'Code', 'Code - Insiders', 'Cursor', 'VSCodium', 'Windsurf') {
        foreach ($sub in 'Cache', 'CachedData', 'CachedExtensionVSIXs', 'Code Cache', 'GPUCache', 'logs', 'Crashpad\reports', 'Service Worker\CacheStorage', 'Service Worker\ScriptCache') {
            $editors += "$R\$ed\$sub"
        }
    }
    $ide = @()
    foreach ($sub in 'caches', 'index', 'log', 'tmp') { $ide += "$L\Google\AndroidStudio*\$sub"; $ide += "$L\JetBrains\*\$sub" }

    $pnpmStore = "$L\pnpm\store"
    $condaPkgs = @("$H\miniconda3\pkgs", "$H\anaconda3\pkgs", "$L\miniconda3\pkgs", "$H\miniforge3\pkgs")

    @(
        New-Cache 'npm'        'npm cache'                         @((Get-EnvOr 'npm_config_cache' "$L\npm-cache"))
        New-Cache 'yarn'       'Yarn cache'                        @((Get-EnvOr 'YARN_CACHE_FOLDER' "$L\Yarn\Cache"), "$L\Yarn\Berry\cache")
        New-Cache 'pnpm'       'pnpm store (unreferenced packages)' @($pnpmStore) -Run { & pnpm store prune 2>&1 | Out-Null } -Tool 'pnpm'
        New-Cache 'bun'        'Bun cache'                         @("$H\.bun\install\cache")
        New-Cache 'nodegyp'    'node-gyp headers'                  @("$L\node-gyp\Cache")
        New-Cache 'electron'   'Electron download cache'           @("$L\electron\Cache", "$L\electron-builder\Cache")
        New-Cache 'ts'         'TypeScript typings cache'          @("$L\Microsoft\TypeScript")
        New-Cache 'deno'       'Deno cache'                        @((Get-EnvOr 'DENO_DIR' "$L\deno"))
        New-Cache 'gradle'     'Gradle caches'                     @("$gradle\caches")
        New-Cache 'gradled'    'Gradle daemon logs'                @("$gradle\daemon")
        New-Cache 'android'    'Android SDK / build caches'        @("$H\.android\cache", "$H\.android\build-cache")
        New-Cache 'ide'        'Android Studio / JetBrains caches & logs' $ide
        New-Cache 'editors'    'VS Code / Cursor caches & logs'    $editors
        New-Cache 'kotlin'     'Kotlin daemon logs'                @("$L\kotlin\daemon")
        New-Cache 'cargo'      'Cargo registry cache'              @("$cargo\registry\cache", "$cargo\registry\src", "$cargo\git\checkouts")
        New-Cache 'gobuild'    'Go build cache'                    @((Get-EnvOr 'GOCACHE' "$L\go-build"))
        New-Cache 'pip'        'pip cache'                         @((Get-EnvOr 'PIP_CACHE_DIR' "$L\pip\Cache"))
        New-Cache 'uv'         'uv cache'                          @((Get-EnvOr 'UV_CACHE_DIR' "$L\uv\cache"))
        New-Cache 'poetry'     'Poetry cache'                      @("$L\pypoetry\Cache")
        New-Cache 'nugethttp'  'NuGet HTTP cache'                  @("$L\NuGet\v3-cache", "$L\NuGet\plugins-cache", "$L\NuGet\Cache")
        New-Cache 'composer'   'Composer cache'                    @("$L\Composer")
        New-Cache 'unity'      'Unity package cache'               @("$L\Unity\cache")
        New-Cache 'scoop'      'Scoop download cache'              @("$H\scoop\cache")
        New-Cache 'crash'      'Crash dumps'                       @("$L\CrashDumps")
        New-Cache 'temp'       'Temp files older than 7 days'      @($env:TEMP) -AgeDays 7
        New-Cache 'gradlew'    'Gradle wrapper distributions'      @("$gradle\wrapper\dists") -Caution 're-downloaded per Gradle version'
        New-Cache 'pub'        'Dart / Flutter pub cache'          @("$pub\hosted", "$pub\git", "$pub\_temp") -Caution 'run flutter pub get afterwards'
        New-Cache 'nugetpkgs'  'NuGet global packages'             @((Get-EnvOr 'NUGET_PACKAGES' "$H\.nuget\packages")) -Caution 'restored on next build'
        New-Cache 'gomod'      'Go module cache'                   @((Get-EnvOr 'GOMODCACHE' "$gopath\pkg\mod")) -Caution 're-downloaded on next build'
        New-Cache 'maven'      'Maven local repository'            @("$H\.m2\repository") -Caution 'also holds jars you mvn-installed locally'
        New-Cache 'cypress'    'Cypress binaries'                  @("$L\Cypress\Cache") -Caution 'run npx cypress install afterwards'
        New-Cache 'playwright' 'Playwright browsers'               @("$L\ms-playwright") -Caution 'run npx playwright install afterwards'
        New-Cache 'puppeteer'  'Puppeteer browsers'                @("$H\.cache\puppeteer") -Caution 're-downloaded on next install'
        New-Cache 'hf'         'Hugging Face model cache'          @("$hf\hub") -Caution 'models are downloaded again (often GBs)'
        New-Cache 'torch'      'PyTorch hub cache'                 @("$torch\hub") -Caution 'models are downloaded again'
        New-Cache 'conda'      'Conda package cache'               $condaPkgs -Caution 'uses conda clean --all' -Run { & conda clean --all --yes 2>&1 | Out-Null } -Tool 'conda'
        New-Cache 'docker'     'Docker build cache'                @() -Caution 'uses docker builder prune' -Run { & docker builder prune -f 2>&1 | Out-Null } -Tool 'docker'
    )
}

# --------------------------------------------------------------------------------------
#  Scanning
# --------------------------------------------------------------------------------------
function Get-DefaultRoots {
    $roots = @()
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        try { if ($d.DriveType -eq 'Fixed' -and $d.IsReady) { $roots += $d.RootDirectory.FullName } } catch { }
    }
    if (-not $roots) { $roots = @($env:USERPROFILE) }
    return $roots
}

function Split-List([string[]]$Values) {
    $out = @()
    foreach ($v in $Values) { if ($v) { foreach ($p in $v.Split(',')) { if ($p.Trim()) { $out += $p.Trim().Trim('"') } } } }
    return $out
}

function Read-Config {
    $file = Join-Path $env:USERPROFILE '.devsweep.json'
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    try { return (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json) }
    catch { W "  ! Could not read $file : $($_.Exception.Message)" Yellow; return $null }
}

function Set-Skip($Item, [string]$Reason) {
    $Item.Skip = $true
    $Item.Selected = $false
    if (-not $Item.Reason) { $Item.Reason = $Reason }
}

function Get-GitRoot([string]$Dir, [hashtable]$Cache) {
    $visited = New-Object System.Collections.Generic.List[string]
    $d = $Dir
    while ($d) {
        if ($Cache.ContainsKey($d)) { $r = $Cache[$d]; foreach ($v in $visited) { $Cache[$v] = $r }; return $r }
        $visited.Add($d)
        if (Test-Path -LiteralPath (Join-Path $d '.git')) { foreach ($v in $visited) { $Cache[$v] = $d }; return $d }
        $parent = [IO.Path]::GetDirectoryName($d)
        if (-not $parent -or $parent -eq $d) { break }
        $d = $parent
    }
    foreach ($v in $visited) { $Cache[$v] = '' }
    return ''
}

# Inside a git repo a folder is only eligible when git itself says it is ignored and
# not a single file in it is tracked. Anything git cannot confirm is left alone.
function Test-GitSafety($Items) {
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $rootCache = @{}
    $byRepo = @{}
    foreach ($it in $Items) {
        $root = Get-GitRoot $it.Project $rootCache
        if (-not $root) {
            if ($it.NeedGitIgnore) { Set-Skip $it 'generic folder name outside a git repo (cannot verify it is build output)' }
            continue
        }
        if (-not $git) { Set-Skip $it 'inside a git repo, but git is not installed to verify it'; continue }
        if (-not $byRepo.ContainsKey($root)) { $byRepo[$root] = New-Object System.Collections.Generic.List[object] }
        $byRepo[$root].Add($it)
    }

    $gitExe = if ($git) { $git.Source } else { $null }
    $base = @('-c', 'safe.directory=*', '-c', 'core.quotepath=off', '--literal-pathspecs')
    $probe = 'devsweep-probe.tmp'
    foreach ($root in @($byRepo.Keys)) {
        $list = $byRepo[$root]
        Update-Activity -Detail $root -Stats @((Paint 'Asking git which folders are ignored and untracked ...' 'Gray'))
        $prefixLen = $root.TrimEnd('\').Length
        foreach ($it in $list) { $it.Rel = $it.Path.Substring($prefixLen).TrimStart('\').Replace('\', '/') }

        # First line is a throw-away guard: Windows PowerShell may prefix piped stdin with a BOM.
        $queries = @('devsweep-bom-guard') + @(foreach ($it in $list) { "$($it.Rel)/"; "$($it.Rel)/$probe" })
        $out = $queries | & $gitExe -c safe.directory=* -c core.quotepath=off -C $root check-ignore --stdin 2>$null
        $code = $LASTEXITCODE
        if ($code -gt 1) { foreach ($it in $list) { Set-Skip $it 'git could not check this repo' }; continue }
        $ignored = @{}
        foreach ($line in @($out)) {
            if (-not $line) { continue }
            # PowerShell pipes CRLF, so git may echo paths quoted with a trailing \r.
            $k = $line.Trim()
            if ($k.StartsWith('"') -and $k.EndsWith('"')) { $k = $k.Substring(1, $k.Length - 2) }
            if ($k.EndsWith('\r')) { $k = $k.Substring(0, $k.Length - 2) }
            $k = $k.Trim()
            if ($k.EndsWith("/$probe")) { $k = $k.Substring(0, $k.Length - $probe.Length - 1) }
            $ignored[$k.TrimEnd('/').ToLowerInvariant()] = $true
        }

        $failed = $false
        $tracked = @{}
        for ($i = 0; $i -lt $list.Count; $i += 25) {
            $chunk = @($list[$i..([Math]::Min($i + 24, $list.Count - 1))])
            $specs = @($chunk | ForEach-Object { $_.Rel })
            $files = & $gitExe @base -C $root ls-files -- @specs 2>$null
            if ($LASTEXITCODE -ne 0) { $failed = $true; break }
            foreach ($f in @($files)) {
                if (-not $f) { continue }
                foreach ($it in $chunk) {
                    if ($f.StartsWith($it.Rel + '/', [StringComparison]::OrdinalIgnoreCase)) {
                        $tracked[$it.Path] = 1 + [int]$tracked[$it.Path]
                        break
                    }
                }
            }
        }
        foreach ($it in $list) {
            if ($failed) { Set-Skip $it 'git could not list tracked files'; continue }
            if ($tracked.ContainsKey($it.Path)) { Set-Skip $it ("contains {0} file(s) tracked by git" -f $tracked[$it.Path]); continue }
            if (-not $ignored.ContainsKey($it.Rel.ToLowerInvariant())) { Set-Skip $it 'not listed in .gitignore (git would show it as new files)' }
        }
    }
}

function Test-HasOriginal([string]$Project, [string]$Rel) {
    $parts = $Rel.Split('\')
    for ($i = 0; $i -lt $parts.Length; $i++) {
        $sub = ($parts[$i..($parts.Length - 1)]) -join '\'
        if (Test-Path -LiteralPath (Join-Path $Project $sub) -PathType Leaf) { return $true }
    }
    return $false
}

function Get-LastActivity([string]$Project, [hashtable]$ArtifactNames) {
    $newest = [DateTime]::MinValue
    try {
        foreach ($e in (New-Object IO.DirectoryInfo $Project).EnumerateFileSystemInfos()) {
            if ($ArtifactNames.ContainsKey($e.Name)) { continue }
            if ($e.LastWriteTime -gt $newest) { $newest = $e.LastWriteTime }
        }
    } catch { }
    if ($newest -eq [DateTime]::MinValue) { return $null }
    return $newest
}

function Find-ProjectArtifacts([string[]]$Roots, [string[]]$ExcludePaths) {
    $rules = Get-ProjectRules
    $ruleById = @{}
    $artifactNames = @{}
    $engineRules = foreach ($r in $rules) {
        $ruleById[$r.Id] = $r
        foreach ($n in $r.Names) { $artifactNames[$n] = $true }
        $o = New-Object DevSweepCore.Rule
        $o.Id = $r.Id; $o.Names = [string[]]$r.Names; $o.Markers = [string[]]$r.Markers
        $o.Inside = [string[]]$r.Inside; $o.OnlyExt = [string[]]$r.OnlyExt
        $o
    }
    $engineRules = [DevSweepCore.Rule[]]@($engineRules)
    $script:DirsBase = 0; $script:FoundBase = 0; $script:ScanDirs = 0
    $progress = [Action[string, int, int]] {
        param($d, $dirs, $found)
        $script:ScanDirs = $script:DirsBase + $dirs
        Update-Activity -Detail $d -Stats @(
            ((Paint 'Folders checked  ' 'Gray') + (Bold ('{0,9:N0}' -f $script:ScanDirs)) + (Paint '      Cleanable found  ' 'Gray') + (Bold ('{0:N0}' -f ($script:FoundBase + $found)) 'Green')))
    }

    $seen = @{}
    $items = New-Object System.Collections.Generic.List[object]
    Start-Activity 'Scanning for project folders'
    foreach ($root in $Roots) {
        Update-Activity -Detail $root -Force
        $found = [DevSweepCore.Engine]::Scan($root, $engineRules, [string[]]$script:SkipNames, [string[]]$ExcludePaths, 40, $progress)
        $script:DirsBase = $script:ScanDirs
        $script:FoundBase += $found.Count
        foreach ($c in $found) {
            if ($seen.ContainsKey($c.Path)) { continue }
            $seen[$c.Path] = $true
            $rule = $ruleById[$c.RuleId]
            $items.Add([pscustomobject]@{
                Kind = 'project'; Group = $rule.Group; RuleId = $rule.Id; Path = $c.Path; Project = $c.Parent
                Rel = ''; Bytes = [long]0; Files = [long]0; LastActive = $null; AgeDays = $null
                Selected = $false; Skip = $false; Reason = ''; Flag = ''; Caution = $rule.Caution
                NeedGitIgnore = $rule.NeedGitIgnore; KindOf = $rule.Kind; Paths = @($c.Path); AgeCutoff = 0; Run = $null
                Freed = [long]0; Errors = 0; Error = ''
            })
        }
    }
    Clear-Status

    # Activity filter first (cheap), then git verification, then measuring.
    $now = Get-Date
    foreach ($it in $items) {
        $it.LastActive = Get-LastActivity $it.Project $artifactNames
        if ($it.LastActive) { $it.AgeDays = ($now - $it.LastActive).TotalDays }
        if ($OlderThan -gt 0 -and $null -ne $it.AgeDays -and $it.AgeDays -lt $OlderThan) {
            Set-Skip $it ("project changed {0} (newer than -OlderThan {1})" -f (Format-Age $it.AgeDays), $OlderThan)
        }
    }

    Test-GitSafety @($items | Where-Object { -not $_.Skip })
    Clear-Status

    $todo = @($items | Where-Object { -not $_.Skip })
    $n = 0
    $script:MeasureDone = [long]0
    Start-Activity 'Measuring what can be freed'
    foreach ($it in $todo) {
        $n++
        $script:MeasureLabel = '{0} / {1}' -f $n, $todo.Count
        $script:MeasurePath = $it.Path
        $script:MeasureFrac = ($n - 1) / [Math]::Max(1, $todo.Count)
        $onBytes = [Action[long]] {
            param($b)
            Update-Activity -Detail $script:MeasurePath -Frac $script:MeasureFrac -Stats @(
                ((Paint 'Folder  ' 'Gray') + (Bold ('{0,-12}' -f $script:MeasureLabel)) + (Paint '   Found so far  ' 'Gray') + (Bold (Format-Size ($script:MeasureDone + $b)) 'Green')))
        }
        $onBytes.Invoke(0)
        $checkPrivate = $it.KindOf -ne 'deps'
        $sens = $null; $rel = $null
        if ($checkPrivate) { $sens = [string[]]$script:SensitivePatterns; $rel = [string[]]$script:ReleasePatterns }
        $m = [DevSweepCore.Engine]::Measure($it.Path, $sens, $rel, [DateTime]::MaxValue, $onBytes)
        $it.Bytes = $m.Bytes; $it.Files = $m.Files
        $script:MeasureDone += $m.Bytes
        foreach ($s in $m.Sensitive) {
            if (-not (Test-HasOriginal $it.Project $s)) { Set-Skip $it "contains a private file: $s"; break }
        }
        if ($m.Release -and -not $it.Skip) { $it.Flag = "has release build: $(Split-Path $m.Release -Leaf)" }
    }
    Clear-Status

    foreach ($it in $items) {
        if ($it.Skip) { continue }
        $it.Selected = ($All -or (-not $it.Caution -and -not $it.Flag)) -and $it.Bytes -gt 0
    }
    return $items
}

function Get-DockerBuildCacheBytes {
    $out = & docker system df --format '{{.Type}}|{{.Size}}' 2>$null
    if ($LASTEXITCODE -ne 0) { return -1 }
    foreach ($line in @($out)) {
        if ($line -match '^Build Cache\|([\d\.]+)\s*([kKMGT]?B)') {
            $mult = @{ 'B' = 1; 'KB' = 1KB; 'MB' = 1MB; 'GB' = 1GB; 'TB' = 1TB }[$Matches[2].ToUpperInvariant()]
            if (-not $mult) { $mult = 1 }
            return [long]([double]$Matches[1] * $mult)
        }
    }
    return 0
}

function Resolve-CachePaths([string[]]$Paths) {
    $out = @()
    foreach ($p in $Paths) {
        if (-not $p) { continue }
        if ($p.Contains('*')) {
            $out += @(Get-Item -Path $p -Force -ErrorAction SilentlyContinue | Where-Object { $_.PSIsContainer } | ForEach-Object { $_.FullName })
        }
        elseif (Test-Path -LiteralPath $p -PathType Container) { $out += $p }
    }
    return $out
}

function Find-GlobalCaches {
    $items = New-Object System.Collections.Generic.List[object]
    $defs = @(Get-CacheDefs)
    $idx = 0
    $script:CacheFound = [long]0
    Start-Activity 'Checking global caches'
    foreach ($def in $defs) {
        $idx++
        $script:CacheLabel = $def.Label
        $script:CacheFrac = ($idx - 1) / $defs.Count
        $onBytes = [Action[long]] {
            param($b)
            Update-Activity -Detail $script:CacheLabel -Frac $script:CacheFrac -Stats @(
                ((Paint 'Cache found so far  ' 'Gray') + (Bold (Format-Size ($script:CacheFound + $b)) 'Green')))
        }
        $onBytes.Invoke(0)
        if ($def.Tool -and -not (Get-Command $def.Tool -ErrorAction SilentlyContinue)) { continue }
        $paths = @(Resolve-CachePaths $def.Paths | Where-Object { Test-SafeCachePath $_ })
        $bytes = [long]0; $files = [long]0
        $cutoff = [DateTime]::MaxValue
        if ($def.AgeDays -gt 0) { $cutoff = (Get-Date).ToUniversalTime().AddDays(-$def.AgeDays) }

        if ($def.Id -eq 'docker') {
            $bytes = Get-DockerBuildCacheBytes
            if ($bytes -le 0) { continue }
        }
        else {
            if (-not $paths) { continue }
            foreach ($p in $paths) {
                $base = $bytes
                $m = [DevSweepCore.Engine]::Measure($p, $null, $null, $cutoff, $onBytes)
                $bytes += $m.Bytes; $files += $m.Files
            }
            if ($bytes -lt 1MB) { continue }
        }
        $script:CacheFound += $bytes
        $items.Add([pscustomobject]@{
            Kind = 'cache'; Group = $def.Label; RuleId = $def.Id; Path = ($(if ($paths) { $paths[0] } else { $def.Label })); Project = ''
            Rel = ''; Bytes = $bytes; Files = $files; LastActive = $null; AgeDays = $null
            Selected = ($All -or -not $def.Caution); Skip = $false; Reason = ''; Flag = ''; Caution = $def.Caution
            NeedGitIgnore = $false; KindOf = 'cache'; Paths = $paths; AgeCutoff = $def.AgeDays; Run = $def.Run
            Freed = [long]0; Errors = 0; Error = ''
        })
    }
    Clear-Status
    return $items
}

# Things worth knowing about that DevSweep never deletes on its own.
function Show-Insights {
    $L = $env:LOCALAPPDATA; $H = $env:USERPROFILE
    $sdk = Get-EnvOr 'ANDROID_HOME' (Get-EnvOr 'ANDROID_SDK_ROOT' "$L\Android\Sdk")
    $checks = @(
        @('Android emulators (AVDs)', (Get-EnvOr 'ANDROID_AVD_HOME' "$H\.android\avd"), 'delete unused ones in Android Studio > Device Manager'),
        @('Android SDK system images', "$sdk\system-images", 'remove old images in Android Studio > SDK Manager'),
        @('Docker Desktop disk', "$L\Docker\wsl", 'docker system prune, then compact the WSL disk')
    )
    $rows = @()
    foreach ($c in $checks) {
        if (-not (Test-Path -LiteralPath $c[1])) { continue }
        $m = [DevSweepCore.Engine]::Measure($c[1], $null, $null, [DateTime]::MaxValue, $null)
        if ($m.Bytes -ge 1GB) { $rows += , @($c[0], $m.Bytes, $c[2]) }
    }
    foreach ($v in @(Get-ChildItem -Path "$L\Packages\*\LocalState\ext4.vhdx" -Force -ErrorAction SilentlyContinue)) {
        if ($v.Length -ge 1GB) { $rows += , @("WSL distro disk ($($v.Directory.Parent.Name.Split('_')[0]))", $v.Length, 'wsl --manage <distro> --set-sparse true') }
    }
    if (-not $rows) { return }
    W ''
    W '  ALSO TAKING SPACE  (never touched by DevSweep - your call)' White
    foreach ($r in $rows) {
        W ('    {0,-34}' -f $r[0]) Gray -NoNewline
        W ('{0,10}' -f (Format-Size $r[1])) Yellow -NoNewline
        W ("   $($r[2])") DarkGray
    }
}

# --------------------------------------------------------------------------------------
#  Safety assertions (defence in depth, checked again right before deleting)
# --------------------------------------------------------------------------------------
function Test-SafeCachePath([string]$P) {
    try { $full = [IO.Path]::GetFullPath($P).TrimEnd('\') } catch { return $false }
    if ($full.Length -lt 8) { return $false }
    $protected = @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:TEMP) |
        Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }
    foreach ($p in $protected) { if ($full -ieq $p) { if ($p -ieq $env:TEMP.TrimEnd('\')) { return $true }; return $false } }
    foreach ($p in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }) {
        if ($full.StartsWith($p.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

function Test-StillSafe($Item, $RuleById) {
    $p = $Item.Path
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { return 'already gone' }
    $attr = [IO.File]::GetAttributes($p)
    if ($attr -band [IO.FileAttributes]::ReparsePoint) { return 'is a link' }
    $name = Split-Path $p -Leaf
    $rule = $RuleById[$Item.RuleId]
    $nameOk = $false
    foreach ($n in $rule.Names) { if ($name -like $n) { $nameOk = $true } }
    if (-not $nameOk) { return 'name does not match rule' }
    $er = New-Object DevSweepCore.Rule
    $er.Id = $rule.Id; $er.Names = [string[]]$rule.Names; $er.Markers = [string[]]$rule.Markers
    $er.Inside = [string[]]$rule.Inside; $er.OnlyExt = [string[]]$rule.OnlyExt
    if (-not [DevSweepCore.Engine]::RuleMatches($Item.Project, $p, $er)) { return 'project marker no longer present' }
    return ''
}

# --------------------------------------------------------------------------------------
#  Report & selection
# --------------------------------------------------------------------------------------
function Get-Groups($Items) {
    $groups = New-Object System.Collections.Generic.List[object]
    foreach ($section in 'project', 'cache') {
        $sectionItems = @($Items | Where-Object { $_.Kind -eq $section -and -not $_.Skip -and $_.Bytes -gt 0 })
        $byGroup = $sectionItems | Group-Object Group
        $list = foreach ($g in $byGroup) {
            $caution = ($g.Group | Where-Object { $_.Caution } | Select-Object -First 1).Caution
            [pscustomobject]@{
                Section = $section; Label = $g.Name; Items = @($g.Group | Sort-Object Bytes -Descending)
                Bytes = [long](($g.Group | Measure-Object Bytes -Sum).Sum); Caution = $caution
            }
        }
        foreach ($g in @($list | Sort-Object Bytes -Descending)) { $groups.Add($g) }
    }
    return $groups
}

function Show-Groups($Groups, $Skipped) {
    $i = 0
    $section = ''
    foreach ($g in $Groups) {
        $i++
        if ($g.Section -ne $section) {
            $section = $g.Section
            W ''
            if ($section -eq 'project') { W '  PROJECT FOLDERS' White -NoNewline; W '   (regenerated by your build tools)' DarkGray }
            else { W '  GLOBAL CACHES' White -NoNewline; W '   (re-downloaded when needed)' DarkGray }
        }
        $sel = @($g.Items | Where-Object { $_.Selected }).Count
        if ($sel -eq 0) { $mark = '[ ]'; $mc = 'DarkGray' } elseif ($sel -eq $g.Items.Count) { $mark = '[x]'; $mc = 'Green' } else { $mark = '[~]'; $mc = 'Yellow' }
        W ('  {0,3} ' -f $i) DarkGray -NoNewline
        W $mark $mc -NoNewline
        $label = $g.Label
        if ($label.Length -gt 50) { $label = $label.Substring(0, 49) + '.' }
        W ('  {0,-50}' -f $label) Gray -NoNewline
        if ($g.Section -eq 'project') { W ('{0,6} ' -f $g.Items.Count) DarkGray -NoNewline } else { W ('       ') -NoNewline }
        $sizeColor = 'Cyan'; if ($g.Bytes -ge 1GB) { $sizeColor = 'Yellow' }
        W ('{0,11}' -f (Format-Size $g.Bytes)) $sizeColor -NoNewline
        $flags = @($g.Items | Where-Object { $_.Flag -and -not $_.Selected }).Count
        if ($g.Caution) { W ("  ! $($g.Caution)") DarkYellow -NoNewline }
        elseif ($flags) { W ("  ! $flags hold release APK/AAB - kept unless you pick them (d$i)") DarkYellow -NoNewline }
        W ''
    }
    $selItems = @($Groups | ForEach-Object { $_.Items } | Where-Object { $_.Selected })
    $selBytes = [long](($selItems | Measure-Object Bytes -Sum).Sum)
    $allBytes = [long](($Groups | Measure-Object Bytes -Sum).Sum)
    W ''
    W '  Selected: ' White -NoNewline
    W (Format-Size $selBytes) Green -NoNewline
    W ("  of $(Format-Size $allBytes) found") DarkGray -NoNewline
    $skipCount = @($Skipped).Count
    if ($skipCount) { W ("   |   $skipCount folder(s) protected") DarkGray } else { W '' }
}

function ConvertTo-Indexes([string]$Text, [int]$Max) {
    $out = @()
    foreach ($part in ($Text -split '[,\s]+' | Where-Object { $_ })) {
        if ($part -match '^(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -gt $b) { $t = $a; $a = $b; $b = $t }
            for ($k = $a; $k -le $b; $k++) { if ($k -ge 1 -and $k -le $Max) { $out += $k } }
        }
        elseif ($part -match '^\d+$') { $k = [int]$part; if ($k -ge 1 -and $k -le $Max) { $out += $k } }
    }
    return $out
}

function Read-Line([string]$Prompt) {
    W $Prompt Cyan -NoNewline
    return [Console]::ReadLine()
}

function Show-GroupDetail($Group) {
    while ($true) {
        W ''
        W "  $($Group.Label)" White
        $i = 0
        foreach ($it in $Group.Items) {
            $i++
            $mark = '[ ]'; $mc = 'DarkGray'
            if ($it.Selected) { $mark = '[x]'; $mc = 'Green' }
            W ('  {0,3} ' -f $i) DarkGray -NoNewline
            W $mark $mc -NoNewline
            W ('{0,11}' -f (Format-Size $it.Bytes)) Cyan -NoNewline
            if ($it.Kind -eq 'project') { W ('  {0,-9}' -f (Format-Age $it.AgeDays)) DarkGray -NoNewline }
            W "  $($it.Path)" Gray -NoNewline
            if ($it.Kind -eq 'cache' -and @($it.Paths).Count -gt 1) { W "  (+$(@($it.Paths).Count - 1) more)" DarkGray -NoNewline }
            if ($it.Flag) { W "  ! $($it.Flag)" DarkYellow -NoNewline }
            W ''
        }
        W '  Toggle with numbers (1,3,5-7), a = all, n = none, Enter = back' DarkGray
        $in = Read-Line '  > '
        if ($null -eq $in -or -not $in.Trim()) { return }
        $t = $in.Trim().ToLowerInvariant()
        if ($t -eq 'a') { foreach ($it in $Group.Items) { $it.Selected = $true }; continue }
        if ($t -eq 'n') { foreach ($it in $Group.Items) { $it.Selected = $false }; continue }
        foreach ($k in ConvertTo-Indexes $t $Group.Items.Count) { $it = $Group.Items[$k - 1]; $it.Selected = -not $it.Selected }
    }
}

function Show-Skipped($Skipped, [int]$Limit = 40) {
    if (-not @($Skipped).Count) { W '  Nothing was protected.' DarkGray; return }
    W ''
    W '  PROTECTED  (found, but DevSweep will not touch them)' White
    $byReason = $Skipped | Group-Object { ($_.Reason -replace ':.*$', '') } | Sort-Object Count -Descending
    foreach ($g in $byReason) {
        W ("    {0}  ({1})" -f $g.Name, $g.Count) Yellow
        $shown = 0
        foreach ($it in $g.Group) {
            if ($shown -ge $Limit) { W ("      ... and {0} more" -f ($g.Count - $shown)) DarkGray; break }
            $extra = ''
            if ($it.Reason -match ':\s*(.+)$') { $extra = "  ($($Matches[1]))" }
            W ("      $($it.Path)$extra") DarkGray
            $shown++
        }
    }
}

function Invoke-Menu($Groups, $Skipped) {
    while ($true) {
        Show-Groups $Groups $Skipped
        W ''
        W '  numbers' Cyan -NoNewline; W ' toggle (1,3,5-7)  ' DarkGray -NoNewline
        W 'd<n>' Cyan -NoNewline; W ' details  ' DarkGray -NoNewline
        W 'a/n' Cyan -NoNewline; W ' all/none  ' DarkGray -NoNewline
        W 'p' Cyan -NoNewline; W ' protected  ' DarkGray -NoNewline
        W 'c' Green -NoNewline; W ' clean  ' DarkGray -NoNewline
        W 'q' Red -NoNewline; W ' quit' DarkGray
        $in = Read-Line '  > '
        if ($null -eq $in) { return $false }
        $t = $in.Trim().ToLowerInvariant()
        if ($t -eq '') { continue }
        if ($t -eq 'q' -or $t -eq 'quit' -or $t -eq 'exit') { return $false }
        if ($t -eq 'c' -or $t -eq 'clean') { return $true }
        if ($t -eq 'a') { foreach ($g in $Groups) { foreach ($it in $g.Items) { $it.Selected = $true } }; continue }
        if ($t -eq 'n') { foreach ($g in $Groups) { foreach ($it in $g.Items) { $it.Selected = $false } }; continue }
        if ($t -eq 'p' -or $t -eq 's') { Show-Skipped $Skipped 1000; continue }
        if ($t -match '^d\s*(\d+)$') {
            $k = [int]$Matches[1]
            if ($k -ge 1 -and $k -le $Groups.Count) { Show-GroupDetail $Groups[$k - 1] }
            continue
        }
        foreach ($k in ConvertTo-Indexes $t $Groups.Count) {
            $g = $Groups[$k - 1]
            $allOn = @($g.Items | Where-Object { -not $_.Selected }).Count -eq 0
            foreach ($it in $g.Items) { $it.Selected = -not $allOn }
        }
    }
}

# --------------------------------------------------------------------------------------
#  Cleaning
# --------------------------------------------------------------------------------------
function Get-FreeSpace {
    $h = @{}
    foreach ($d in [IO.DriveInfo]::GetDrives()) {
        try { if ($d.DriveType -eq 'Fixed' -and $d.IsReady) { $h[$d.Name] = $d.AvailableFreeSpace } } catch { }
    }
    return $h
}

function Invoke-Clean($Selected) {
    $ruleById = @{}
    foreach ($r in Get-ProjectRules) { $ruleById[$r.Id] = $r }
    $logDir = Join-Path $script:HomeDir 'logs'
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $logFile = Join-Path $logDir ("clean-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
    $log = New-Object System.Collections.Generic.List[string]
    $log.Add("$script:AppName $script:AppVersion  $(Get-Date -Format s)")

    $n = 0
    $script:CleanTotal = [long](($Selected | Measure-Object Bytes -Sum).Sum)
    $script:CleanDone = [long]0
    $script:CleanCount = $Selected.Count
    Start-Activity 'Cleaning'
    $onBytes = [Action[long]] {
        param($b)
        $sofar = $script:CleanDone + $b
        Update-Activity -Detail $script:CleanPath -Frac ([double]$sofar / [Math]::Max([double]1, [double]$script:CleanTotal)) -Stats @(
            ((Paint 'Freed  ' 'Gray') + (Bold (Format-Size $sofar) 'Green') + (Paint (' of ' + (Format-Size $script:CleanTotal)) 'Gray') +
             (Paint '      Item  ' 'Gray') + (Bold ('{0} / {1}' -f $script:CleanIndex, $script:CleanCount))))
    }
    foreach ($it in $Selected) {
        $n++
        $script:CleanIndex = $n
        $script:CleanPath = $it.Path
        $onBytes.Invoke(0)
        if ($it.Kind -eq 'project') {
            $why = Test-StillSafe $it $ruleById
            if ($why) { $it.Error = "skipped: $why"; $log.Add("SKIP  $($it.Path)  ($why)"); continue }
            $r = [DevSweepCore.Engine]::DeleteTree($it.Path, $true, [DateTime]::MaxValue, $onBytes)
            $it.Freed = $r.Bytes; $it.Errors = $r.Errors; $it.Error = $r.FirstError
        }
        elseif ($it.Run) {
            $before = $it.Bytes
            try { & $it.Run } catch { $it.Error = $_.Exception.Message }
            if ($it.RuleId -eq 'docker') { $after = [Math]::Max([long]0, [long](Get-DockerBuildCacheBytes)) }
            else {
                $after = [long]0
                foreach ($p in $it.Paths) { $after += ([DevSweepCore.Engine]::Measure($p, $null, $null, [DateTime]::MaxValue, $null)).Bytes }
            }
            $it.Freed = [Math]::Max([long]0, [long]$before - [long]$after)
        }
        else {
            $cutoff = [DateTime]::MaxValue
            if ($it.AgeCutoff -gt 0) { $cutoff = (Get-Date).ToUniversalTime().AddDays(-$it.AgeCutoff) }
            foreach ($p in $it.Paths) {
                if (-not (Test-SafeCachePath $p)) { continue }
                $script:CleanPath = $p
                $r = [DevSweepCore.Engine]::DeleteTree($p, $false, $cutoff, $onBytes)
                $script:CleanDone += $r.Bytes
                $it.Freed += $r.Bytes; $it.Errors += $r.Errors
                if ($r.FirstError -and -not $it.Error) { $it.Error = $r.FirstError }
            }
        }
        if ($it.Kind -ne 'cache' -or $it.Run) { $script:CleanDone += $it.Freed }
        $status = 'OK   '
        if ($it.Errors) { $status = 'PART ' }
        $log.Add(("{0} {1,12}  {2}{3}" -f $status, $it.Freed, $it.Path, $(if ($it.Error) { "  ($($it.Error))" } else { '' })))
    }
    $onBytes.Invoke(0)
    Clear-Status
    try { [IO.File]::WriteAllLines($logFile, $log) } catch { $logFile = '' }
    return $logFile
}

function Show-Results($Selected, $FreeBefore, [string]$LogFile) {
    $freed = [long](($Selected | Measure-Object Freed -Sum).Sum)
    W ''
    W ("  $([char]0x221A) ") Green -NoNewline
    W 'All done!' White
    W ''
    foreach ($g in ($Selected | Group-Object Group | Sort-Object { ($_.Group | Measure-Object Freed -Sum).Sum } -Descending)) {
        $b = [long](($g.Group | Measure-Object Freed -Sum).Sum)
        W ('    {0,-52}' -f $g.Name) Gray -NoNewline
        W ('{0,11}' -f (Format-Size $b)) Cyan
    }
    $partial = @($Selected | Where-Object { $_.Errors -gt 0 })
    $skipped = @($Selected | Where-Object { $_.Error -like 'skipped:*' })
    W ''
    W '  Freed ' White -NoNewline
    W (Format-Size $freed) Green
    $after = Get-FreeSpace
    foreach ($k in ($FreeBefore.Keys | Sort-Object)) {
        if ($after.ContainsKey($k) -and ($after[$k] - $FreeBefore[$k]) -gt 10MB) {
            W ("    {0} free: {1} -> {2}" -f $k.TrimEnd('\'), (Format-Size $FreeBefore[$k]), (Format-Size $after[$k])) DarkGray
        }
    }
    if ($partial.Count) {
        W ("  {0} item(s) were only partly removed - some files are in use. Close editors, dev servers" -f $partial.Count) Yellow
        W '  and emulators (or run "gradlew --stop") and run DevSweep again.' Yellow
    }
    if ($skipped.Count) { W ("  {0} item(s) changed since the scan and were left alone." -f $skipped.Count) Yellow }
    if ($LogFile) { W "  Log: $LogFile" DarkGray }
}

# After a scan: an easy menu - clean everything recommended, one drive, or choose.
# Returns $true when the user confirmed cleaning (selection is in the items' Selected flag).
function Invoke-FancyResults($Groups, $Skipped, [double]$Seconds) {
    $G = $script:G
    $all = @($Groups | ForEach-Object { $_.Items })
    foreach ($it in $all) { Add-Member -InputObject $it -NotePropertyName Recommended -NotePropertyValue $it.Selected -Force }
    $allBytes = [long](($all | Measure-Object Bytes -Sum).Sum)
    $recBytes = [long](($all | Where-Object { $_.Recommended } | Measure-Object Bytes -Sum).Sum)
    $drives = @($all | Group-Object { Get-DriveOf $_ } | Sort-Object { ($_.Group | Measure-Object Bytes -Sum).Sum } -Descending)

    $intro = New-Object Collections.Generic.List[string]
    $intro.Add('')
    $intro.Add('  ' + (Paint $G.Check 'Green') + '  ' + (Bold 'Scan complete') + (Paint (' in {0:N1}s' -f $Seconds) 'Dim'))
    $intro.Add('')
    $intro.Add('  ' + (Paint 'Found ' 'White') + (Bold (Format-Size $allBytes) 'Green') + (Paint ' you can free up' 'White'))
    foreach ($d in $drives) {
        $np = @($d.Group | Where-Object { $_.Kind -eq 'project' }).Count
        $nc = @($d.Group | Where-Object { $_.Kind -eq 'cache' }).Count
        $what = @()
        if ($np) { $what += "$np project folder(s)" }
        if ($nc) { $what += "$nc cache(s)" }
        $intro.Add('     ' + (Paint ('{0,-6}' -f $d.Name) 'Cyan') + (Paint ('{0,10}' -f (Format-Size (($d.Group | Measure-Object Bytes -Sum).Sum))) 'Yellow') + '   ' + (Paint ($what -join ', ') 'Gray'))
    }
    if ($Skipped.Count) { $intro.Add('  ' + (Paint ("{0} folder(s) protected (tracked by git, private files, or can't be verified)" -f $Skipped.Count) 'Dim')) }

    while ($true) {
        $opts = New-Object Collections.Generic.List[object]
        $opts.Add(@{ Id = 'rec'; Label = 'Clean everything recommended'; Right = (Format-Size $recBytes); Hint = 'safe defaults - caution items stay' })
        if ($drives.Count -gt 1) { $opts.Add(@{ Id = 'drive'; Label = 'Clean one drive only'; Right = ''; Hint = 'pick ' + (($drives | ForEach-Object { $_.Name }) -join ', ') }) }
        $opts.Add(@{ Id = 'pick'; Label = 'Let me choose'; Right = ''; Hint = 'tick groups or single folders' })
        if ($Skipped.Count) { $opts.Add(@{ Id = 'prot'; Label = 'Show protected folders'; Right = ''; Hint = 'what DevSweep will not touch, and why' }) }
        $opts.Add(@{ Id = 'exit'; Label = 'Exit without cleaning'; Right = ''; Hint = '' })

        $c = Select-Option 'What would you like to do?' $intro.ToArray() $opts.ToArray()
        if ($c -lt 0) { return $false }
        $id = $opts[$c].Id
        if ($id -eq 'exit') { return $false }
        if ($id -eq 'prot') { Show-ProtectedPage $Skipped; continue }
        if ($id -eq 'rec') { foreach ($it in $all) { $it.Selected = $it.Recommended } }
        if ($id -eq 'drive') {
            $dopts = @(foreach ($d in $drives) {
                $rb = [long](($d.Group | Where-Object { $_.Recommended } | Measure-Object Bytes -Sum).Sum)
                @{ Label = "Drive $($d.Name)"; Right = (Format-Size $rb); Hint = ('{0} item(s) recommended' -f @($d.Group | Where-Object { $_.Recommended }).Count) }
            })
            $k = Select-Option 'Which drive should be cleaned?' $intro.ToArray() $dopts
            if ($k -lt 0) { continue }
            $name = $drives[$k].Name
            foreach ($it in $all) { $it.Selected = $it.Recommended -and ((Get-DriveOf $it) -eq $name) }
        }
        if ($id -eq 'pick') {
            if (-not (Invoke-Picker $Groups)) { continue }
        }
        if ((Confirm-Clean $Groups) -eq 'yes') { return $true }
    }
}

# --------------------------------------------------------------------------------------
#  Install management
# --------------------------------------------------------------------------------------
function Invoke-SelfUpdate {
    W '  Updating DevSweep ...' Cyan
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $code = (New-Object Net.WebClient).DownloadString($script:InstallUrl)
        & ([scriptblock]::Create($code))
    }
    catch { W "  Update failed: $($_.Exception.Message)" Red; exit 1 }
}

function Invoke-Uninstall {
    $bin = Join-Path $script:HomeDir 'bin'
    if (-not $Yes) {
        $a = Read-Line "  Remove DevSweep from $script:HomeDir and your PATH? [y/N] "
        if ($a -notmatch '^(y|yes)$') { W '  Cancelled.' DarkGray; return }
    }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    $cur = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    $parts = @($cur.Split(';') | Where-Object { $_ -and ($_.TrimEnd('\') -ine $bin.TrimEnd('\')) })
    $key.SetValue('Path', ($parts -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
    $key.Close()
    [Environment]::SetEnvironmentVariable('DEVSWEEP_HOME', $null, 'User')
    Remove-Item -LiteralPath $script:HomeDir -Recurse -Force -ErrorAction SilentlyContinue
    W '  DevSweep was removed. Thanks for trying it!' Green
}

# --------------------------------------------------------------------------------------
#  Main
# --------------------------------------------------------------------------------------
function Invoke-Main {
    if ($Version) { Write-Output "$script:AppName $script:AppVersion - Made By $script:Author (github.com/$script:GitHubUser)"; return }

    $isHelp = $Help -or ($Path -and ($Path[0] -in @('help', '/?', '-h', '--help')))
    $interactive = $false
    try { $interactive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected } catch { }
    try { Initialize-Engine; Initialize-Fancy } catch { }
    if ($script:Fancy) {
        if ($NoBanner) { [Console]::Write("$script:E[2J$script:E[H"); Write-Frame @() -Compact } else { Show-Intro }
    }
    elseif (-not $NoBanner -and -not $script:Quiet) { Show-Banner }
    if ($script:Fancy -and ($isHelp -or $Update -or $Uninstall)) { [Console]::Write("$script:E[?25h") }
    if ($isHelp) { Show-Help; return }
    if ($Update) { Invoke-SelfUpdate; return }
    if ($Uninstall) { Invoke-Uninstall; return }

    try { Initialize-Engine }
    catch { W "  Could not start the scan engine: $($_.Exception.Message)" Red; exit 1 }

    $config = Read-Config
    $paths = @(Split-List $Path)
    $excludes = @(Split-List $Exclude)
    if ($config -and $config.exclude) { $excludes += @($config.exclude) }
    if (-not $paths -and $config -and $config.roots) { $paths = @($config.roots) }

    $doProjects = $Projects -or -not $Caches
    $doCaches = $Caches -or (-not $Projects -and -not $Path)

    # Nothing specified on the command line: ask where to look.
    $useMenus = $script:Fancy -and $interactive -and -not $DryRun -and -not $Yes -and -not $Gui
    if ($useMenus -and -not $paths -and -not $Projects -and -not $Caches) {
        $scope = Select-ScanScope
        if (-not $scope) { Write-Frame @(); W '  Nothing was deleted.' DarkGray; Show-Footer; return }
        $paths = @($scope.Paths); $doProjects = $scope.Projects; $doCaches = $scope.Caches
    }

    $roots = @()
    if ($paths) {
        foreach ($p in $paths) {
            if (Test-Path -LiteralPath $p -PathType Container) { $roots += (Resolve-Path -LiteralPath $p).ProviderPath }
            else { W "  ! Folder not found: $p" Yellow }
        }
        if (-not $roots) { exit 1 }
    }
    else { $roots = Get-DefaultRoots }

    if ($doProjects -and -not $script:Fancy) {
        W '  Scanning ' DarkGray -NoNewline; W ($roots -join ', ') White
        if ($excludes) { W ('  Excluding ' + ($excludes -join ', ')) DarkGray }
    }

    $start = Get-Date
    $items = New-Object System.Collections.Generic.List[object]
    if ($doProjects) { foreach ($i in Find-ProjectArtifacts $roots $excludes) { $items.Add($i) } }
    if ($doCaches) { foreach ($i in Find-GlobalCaches) { $items.Add($i) } }
    $elapsed = (Get-Date) - $start

    $skipped = @($items | Where-Object { $_.Skip })
    $usable = @($items | Where-Object { -not $_.Skip -and $_.Bytes -gt 0 })

    if ($Json) {
        $shape = { param($x) [ordered]@{ kind = $x.Kind; group = $x.Group; rule = $x.RuleId; path = $x.Path; paths = @($x.Paths); project = $x.Project;
                    bytes = $x.Bytes; files = $x.Files; lastActiveDays = $(if ($null -ne $x.AgeDays) { [Math]::Round($x.AgeDays, 1) } else { $null });
                    selected = $x.Selected; caution = $x.Caution; flag = $x.Flag; reason = $x.Reason } }
        $report = [ordered]@{
            tool = $script:AppName; version = $script:AppVersion; author = $script:Author; github = $script:GitHubUser
            roots = $roots; seconds = [Math]::Round($elapsed.TotalSeconds, 1)
            totalBytes = [long](($usable | Measure-Object Bytes -Sum).Sum)
            items = @($usable | ForEach-Object { & $shape $_ })
            protected = @($skipped | ForEach-Object { & $shape $_ })
        }
        Write-Output ($report | ConvertTo-Json -Depth 6)
        return
    }

    if ($script:Fancy) { Write-Frame @() }
    $groups = $null
    if ($usable) { $groups = Get-Groups $usable }

    if ($useMenus -and $usable) {
        $go = Invoke-FancyResults $groups $skipped $elapsed.TotalSeconds
        $selected = @($groups | ForEach-Object { $_.Items } | Where-Object { $_.Selected })
        if (-not $go -or -not $selected) {
            Write-Frame @()
            W '  Nothing was deleted.' DarkGray
            if ($doCaches) { Show-Insights }
            Show-Footer
            return
        }
        $before = Get-FreeSpace
        $logFile = Invoke-Clean $selected
        Write-Frame @() -NoClip
        Show-Results $selected $before $logFile
        if ($doCaches) { Show-Insights }
        Show-Footer
        return
    }

    W ("  Scan finished in {0:N1}s" -f $elapsed.TotalSeconds) DarkGray
    if (-not $usable) {
        W ''
        W '  All clean - nothing regenerable was found.' Green
        if ($skipped.Count) { W ("  ({0} folder(s) were protected; run with -Detailed to see why)" -f $skipped.Count) DarkGray }
        if ($doCaches) { Show-Insights }
        Show-Footer
        return
    }

    $proceed = $false
    if ($DryRun -or (-not $interactive -and -not $Yes)) {
        Show-Groups $groups $skipped
        if ($Detailed) {
            foreach ($g in $groups) {
                W ''
                W "  $($g.Label)" White
                foreach ($it in $g.Items) {
                    $m = '   '; if ($it.Selected) { $m = ' x ' }
                    W ("   $m{0,11}  {1,-9}  {2}" -f (Format-Size $it.Bytes), (Format-Age $it.AgeDays), $it.Path) Gray
                }
            }
            Show-Skipped $skipped 1000
        }
        if ($doCaches) { Show-Insights }
        W ''
        if ($DryRun) { W '  Dry run - nothing was deleted.' Cyan } else { W '  Not an interactive terminal - nothing was deleted. Add -Yes to clean.' Cyan }
        Show-Footer
        return
    }
    elseif ($Yes) {
        Show-Groups $groups $skipped
        $proceed = $true
    }
    elseif ($Gui -and (Get-Command Out-GridView -ErrorAction SilentlyContinue)) {
        $all = @($groups | ForEach-Object { $_.Items })
        $picked = $all | Sort-Object Bytes -Descending |
            Select-Object @{ n = 'Size'; e = { Format-Size $_.Bytes } }, @{ n = 'Type'; e = { $_.Group } }, @{ n = 'Last change'; e = { Format-Age $_.AgeDays } },
                          @{ n = 'Path'; e = { $_.Path } }, @{ n = 'Note'; e = { "$($_.Caution)$($_.Flag)" } }, @{ n = 'Bytes'; e = { $_.Bytes } } |
            Out-GridView -Title "$script:AppName - select folders to delete (Ctrl+click), then OK" -OutputMode Multiple
        $chosen = @{}
        foreach ($p in @($picked)) { $chosen[$p.Path] = $true }
        foreach ($it in $all) { $it.Selected = $chosen.ContainsKey($it.Path) }
        Show-Groups $groups $skipped
        $proceed = @($picked).Count -gt 0
    }
    else {
        $proceed = Invoke-Menu $groups $skipped
    }

    $selected = @($groups | ForEach-Object { $_.Items } | Where-Object { $_.Selected })
    if (-not $proceed -or -not $selected) {
        W ''
        W '  Nothing was deleted.' DarkGray
        if ($doCaches) { Show-Insights }
        Show-Footer
        return
    }

    $selBytes = [long](($selected | Measure-Object Bytes -Sum).Sum)
    $nProj = @($selected | Where-Object { $_.Kind -eq 'project' }).Count
    $nCache = @($selected | Where-Object { $_.Kind -eq 'cache' }).Count
    if (-not $Yes) {
        W ''
        W '  About to permanently delete ' White -NoNewline
        W (Format-Size $selBytes) Yellow -NoNewline
        W (" ({0} project folder(s), {1} cache(s))." -f $nProj, $nCache) White
        W '  All of it is regenerable: builds rebuild it, package managers re-download it.' DarkGray
        $a = Read-Line '  Continue? [y/N] '
        if ($a -notmatch '^\s*(y|yes)\s*$') { W '  Cancelled - nothing was deleted.' DarkGray; Show-Footer; return }
    }

    $before = Get-FreeSpace
    $logFile = Invoke-Clean $selected
    if ($script:Fancy) { Write-Frame @() -NoClip }
    Show-Results $selected $before $logFile
    if ($doCaches) { Show-Insights }
    Show-Footer
}

$prevOut = $null
try {
    $prevOut = [Console]::OutputEncoding
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
    $OutputEncoding = New-Object System.Text.UTF8Encoding $false
} catch { }
try { Invoke-Main }
finally {
    if ($script:Fancy) { try { [Console]::Write("$script:E[0m$script:E[?25h") } catch { } }
    if ($prevOut) { try { [Console]::OutputEncoding = $prevOut } catch { } }
}
