<#
.SYNOPSIS
    Watched Status Sync - Keep what you've watched, and where you stopped, the same in Plex, Emby and Jellyfin.

.DESCRIPTION
    PowerShell/WPF tool for keeping watched and part-watched status the same across Plex, Emby and Jellyfin.

    Reads every film and episode in the libraries you pick on two or three of your servers, with your
    watched status and where you stopped (the resume point). Matches them up by IMDb, TMDb or TVDb ids,
    or by title and year (shows by series, season and episode), shows them side by side, and lists exactly
    what would change on which server under the rule you choose. Only the rows you tick are changed, a
    snapshot of how they were is saved first, and Undo last sync puts them back.

    Project layout (house style):
        <project>\Source\               the git repo (this script is in Source\src\)
        <project>\Source\assets\        icon (.ico) and logo (.png)
        <project>\Builds\               "Watched Status Sync v<version>\" release folders, their zips and
                                        "Watched Status Sync.lnk", made by Build.cmd (no exe)
    Settings (with the Plex token and the Emby and Jellyfin keys, encrypted for your Windows account) and the
    before-snapshots of each sync (history\): %APPDATA%\Watched Status Sync

    -Demo starts with three pretend servers full of made-up titles (old public-domain films and made-up
    shows), so you can try everything without touching a real server. Its settings live in a temporary folder.
    -AutoSync is used by the daily scheduled task (only if you turn it on): it reads the servers, syncs
    with your rule, saves the before-snapshot and writes the log, then quits (no window).

.NOTES
    Author:    Jason Rhodes
    Copyright: (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
    Version:   see $script:AppVersion below and CHANGELOG.md
    Runs in Windows PowerShell 5.1 on an STA thread (WPF needs it).
#>

#Requires -Version 5.1
[CmdletBinding()]
param([switch]$Demo, [switch]$AutoSync)

$ErrorActionPreference = 'Stop'

# The version lives here and in CHANGELOG.md; Build.cmd stops if they disagree.
# Two-digit minor: 1.00, 1.01 ... 1.10. The release folder is "Watched Status Sync v<version>".
$script:AppName     = 'Watched Status Sync'
$script:AppVersion  = '1.00'
$script:Description = 'PowerShell/WPF tool for keeping watched and part-watched status the same across Plex, Emby and Jellyfin'
$script:Copyright   = 'Copyright (c) 2026 Jason Rhodes'
$script:RepoUrl     = 'https://github.com/jason4bury/Watched-Status-Sync'
$script:IsPrivate   = $false   # private tools keep their data in <project>\Data, inside the vault
$script:AppId       = 'jason4bury.Watched-Status-Sync'   # taskbar ID; the shortcut made by New-WatchedStatusSyncShortcut.ps1 uses the same one
$script:TaskName    = 'Watched Status Sync - daily'

# The app's one colour, fixed at build time (no colour setting in the app). Change it here only;
# the light and dark shades are worked out from it. tools\Make-Icon.ps1 reads it to draw the icon.
$script:AccentColour = '#2E8B6A'   # Sea green (chosen at build time; no colour setting in the app)
$script:FillColour   = '#246E54'   # a deeper sea green behind white text, so it stays easy to read (6:1)

# WPF needs an STA thread. Started any other way, restart in Windows PowerShell with -STA.
if (-not $AutoSync -and [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    if ($Demo) { $argList += '-Demo' }
    Start-Process -FilePath $ps -ArgumentList $argList
    return
}

# One taskbar button with the tool's own icon (not PowerShell's), and pinning it pins the tool.
if (-not $AutoSync) {
    try {
        Add-Type -Namespace 'HomeTool' -Name 'Shell' -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);'
        [void][HomeTool.Shell]::SetCurrentProcessExplicitAppUserModelID($script:AppId)
    } catch { Write-Verbose "No taskbar ID: $($_.Exception.Message)" }
}

$script:ProgramDir = Split-Path -Parent $PSCommandPath
$script:AssetsDir  = @((Join-Path $script:ProgramDir 'assets'), (Join-Path (Split-Path -Parent $script:ProgramDir) 'assets')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:AssetsDir) { $script:AssetsDir = Join-Path $script:ProgramDir 'assets' }

function Get-DataDir {
    <# Public tools: %APPDATA%\<App Name>. Never inside Source\ or a release folder. WSS_DATA_DIR overrides
       it (for tests); -Demo uses a temporary folder so your own settings are never touched. #>
    if ($env:WSS_DATA_DIR) { return $env:WSS_DATA_DIR }
    if ($Demo) { return (Join-Path $env:TEMP "$($script:AppName) demo") }
    if (-not $script:IsPrivate) { return (Join-Path $env:APPDATA $script:AppName) }
    $up = Split-Path -Parent $script:ProgramDir
    if (@('Source', 'Builds') -contains (Split-Path -Leaf $up)) { return (Join-Path (Split-Path -Parent $up) 'Data') }
    return (Join-Path $script:ProgramDir 'Data')
}
$script:DataDir      = Get-DataDir
$script:TestMode     = [bool]$env:WSS_DATA_DIR   # tests: only servers on this PC (127.0.0.1), and no real scheduled task
$script:DemoMode     = [bool]$Demo
if ($script:DemoMode -and -not $env:WSS_DATA_DIR -and (Test-Path -LiteralPath $script:DataDir)) { Remove-Item -LiteralPath $script:DataDir -Recurse -Force }   # a fresh demo every time (only the demo's own temporary folder)
$script:HistoryDir   = Join-Path $script:DataDir 'history'
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:LogPath      = Join-Path $script:DataDir "$($script:AppName).log"
foreach ($d in $script:DataDir, $script:HistoryDir) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

# ---------------------------------------------------------------------------
#  The engine (C#): talking to Plex, Emby and Jellyfin, matching titles across
#  them, working out what should change (the rule), and doing it in the
#  background with a before-snapshot. tools\Test-Engine.ps1 loads this same text.
# ---------------------------------------------------------------------------
$script:EngineSource = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;

namespace Wss {
    /// <summary>Reading and writing JSON (the servers' answers and the snapshots).</summary>
    public static class Json {
        public static object Parse(string s) {
            JavaScriptSerializer js = new JavaScriptSerializer(); js.MaxJsonLength = int.MaxValue; js.RecursionLimit = 256;
            return js.DeserializeObject(s);
        }
        public static string Write(object o) {
            JavaScriptSerializer js = new JavaScriptSerializer(); js.MaxJsonLength = int.MaxValue; js.RecursionLimit = 256;
            return js.Serialize(o);
        }
        public static object Get(object o, string key) {
            IDictionary<string, object> d = o as IDictionary<string, object>;
            if (d == null) return null;
            object v;
            if (d.TryGetValue(key, out v)) return v;
            foreach (KeyValuePair<string, object> kv in d) if (string.Equals(kv.Key, key, StringComparison.OrdinalIgnoreCase)) return kv.Value;
            return null;
        }
        public static string Str(object o, string key) {
            object v = Get(o, key);
            return v == null ? "" : Convert.ToString(v, CultureInfo.InvariantCulture);
        }
        public static long Num(object o, string key) {
            object v = Get(o, key);
            if (v == null) return 0;
            try { return Convert.ToInt64(v, CultureInfo.InvariantCulture); }
            catch (Exception) {
                double r;
                return double.TryParse(Convert.ToString(v, CultureInfo.InvariantCulture), NumberStyles.Any, CultureInfo.InvariantCulture, out r) ? (long)r : 0;
            }
        }
        public static bool Bool(object o, string key) {
            object v = Get(o, key);
            if (v is bool) return (bool)v;
            string s = Convert.ToString(v, CultureInfo.InvariantCulture);
            return s == "1" || string.Equals(s, "true", StringComparison.OrdinalIgnoreCase);
        }
        public static object[] Arr(object o, string key) {
            object v = key == null ? o : Get(o, key);
            object[] a = v as object[];
            if (a != null) return a;
            ArrayList al = v as ArrayList;
            if (al != null) return al.ToArray();
            return new object[0];
        }
        public static DateTime? Date(string s) {
            if (string.IsNullOrEmpty(s)) return null;
            DateTime d;
            if (DateTime.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out d)) {
                if (d.Year < 1971) return null;   // "0001-01-01": never played
                return DateTime.SpecifyKind(d, DateTimeKind.Utc);
            }
            return null;
        }
        public static string Iso(DateTime? d) { return d.HasValue ? d.Value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss.fffZ", CultureInfo.InvariantCulture) : ""; }
    }

    public static class Text {
        public static string Fold(string s) {
            string d = (s ?? "").Normalize(NormalizationForm.FormD);
            StringBuilder b = new StringBuilder(d.Length);
            foreach (char c in d) if (CharUnicodeInfo.GetUnicodeCategory(c) != UnicodeCategory.NonSpacingMark) b.Append(char.ToLowerInvariant(c));
            return b.ToString();
        }
        /// <summary>A title for matching: no accents, case, punctuation or a leading "The".</summary>
        public static string Norm(string s) {
            string f = " " + Fold(s).Replace("&", " and ") + " ";
            f = Regex.Replace(f, "[^a-z0-9]+", " ").Trim();
            if (f.StartsWith("the ")) f = f.Substring(4);
            return f.Replace(" ", "");
        }
        public static string Clock(long ms) {
            long t = Math.Max(0, ms / 1000);
            if (t >= 3600) return string.Format(CultureInfo.InvariantCulture, "{0}:{1:00}:{2:00}", t / 3600, (t / 60) % 60, t % 60);
            return string.Format(CultureInfo.InvariantCulture, "{0}:{1:00}", t / 60, t % 60);
        }
        public static string Day(DateTime? d) { return d.HasValue ? d.Value.ToLocalTime().ToString("d MMM yyyy", CultureInfo.InvariantCulture) : ""; }
        public static string Plural(int n, string one, string many) { return n == 1 ? "1 " + one : n.ToString("N0", CultureInfo.InvariantCulture) + " " + many; }
    }

    /// <summary>The Plex token and the Emby and Jellyfin keys, kept encrypted for this Windows account (DPAPI).</summary>
    public static class Secret {
        public static string Protect(string plain) {
            if (string.IsNullOrEmpty(plain)) return "";
            return Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(plain), null, DataProtectionScope.CurrentUser));
        }
        public static string Unprotect(string kept) {
            if (string.IsNullOrEmpty(kept)) return "";
            try { return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(kept), null, DataProtectionScope.CurrentUser)); }
            catch (Exception) { return ""; /* saved on another PC or Windows account: treated as not saved */ }
        }
    }

    /// <summary>One copy of a title on one server, with your status there.</summary>
    public class Copy {
        public string Server = "";
        public string Id = "";
        public string Library = "";
        public bool Watched;
        public long PosMs;
        public long DurMs;
        public DateTime? Last;
        public int Plays;
    }

    /// <summary>A film or episode as a server lists it.</summary>
    public class RawItem : Copy {
        public string Kind = "Film";   // Film or Episode
        public string Title = "";
        public string Show = "";
        public string Imdb = "", Tmdb = "", Tvdb = "";
        public string SImdb = "", STmdb = "", STvdb = "";   // the show's ids, for episodes
        public int Year;
        public int Season = -1, Episode = -1;
    }

    /// <summary>Watched, part-watched (with where you stopped) or not watched.</summary>
    public class State {
        public bool Has;
        public bool Watched;
        public long PosMs;
        public long DurMs;
        public DateTime? Last;
        public string Source = "";
        public bool Part { get { return !Watched && PosMs > 0; } }
        public static State Of(IList<Copy> copies) {
            State s = new State();
            if (copies == null) return s;
            foreach (Copy c in copies) {
                s.Has = true;
                if (c.Watched) s.Watched = true;
                if (c.PosMs > s.PosMs) s.PosMs = c.PosMs;
                if (c.DurMs > s.DurMs) s.DurMs = c.DurMs;
                if (c.Last.HasValue && (!s.Last.HasValue || c.Last.Value > s.Last.Value)) s.Last = c.Last;
            }
            if (s.Watched) s.PosMs = 0;
            return s;
        }
        public static State From(Copy c) { return Of(new List<Copy> { c }); }
        public string Describe() {
            if (!Has) return "not there";
            if (Watched) return "watched" + (Last.HasValue ? " " + Text.Day(Last) : "");
            if (PosMs > 0) return "stopped at " + Text.Clock(PosMs) + (DurMs > 0 ? " of " + Text.Clock(DurMs) : "");
            return "not watched";
        }
    }

    /// <summary>What one column shows: a tick, a bar with the time, an empty circle or a dash.</summary>
    public class Cell {
        public string State { get; set; }    // Watched, Part, None, Missing
        public double Percent { get; set; }
        public string Text { get; set; }
        public string Tip { get; set; }
    }

    /// <summary>One film or episode, matched across the servers.</summary>
    public class Entry : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        void Changed(string n) { PropertyChangedEventHandler h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }

        public string Kind { get; set; }
        public string Name { get; set; }
        public string Show { get; set; }
        public int Year { get; set; }
        public int Season { get; set; }
        public int Episode { get; set; }
        public string ShowYear = "";
        public Dictionary<string, List<Copy>> Copies = new Dictionary<string, List<Copy>>(StringComparer.OrdinalIgnoreCase);
        public string Label {
            get {
                if (Kind == "Film") return Year > 0 ? Year.ToString(CultureInfo.InvariantCulture) : "";
                if (Season < 0 || Episode < 0) return "";
                return string.Format(CultureInfo.InvariantCulture, "S{0:00}E{1:00}", Season, Episode);
            }
        }
        public string Display {
            get {
                if (Kind == "Film") return Name + (Year > 0 ? " (" + Year.ToString(CultureInfo.InvariantCulture) + ")" : "");
                return Show + (Label != "" ? "  " + Label : "") + (string.IsNullOrEmpty(Name) ? "" : "  " + Name);
            }
        }
        public string Search { get { return Text.Fold(Display + " " + Show); } }
        bool differs;
        public bool Differs { get { return differs; } set { differs = value; Changed("Differs"); } }
        int servers;
        public int OnServers { get { return servers; } set { servers = value; Changed("OnServers"); Changed("OneOnly"); } }
        public bool OneOnly { get { return servers == 1; } }
        public Cell Plex { get { return CellFor("Plex"); } }
        public Cell Emby { get { return CellFor("Emby"); } }
        public Cell Jellyfin { get { return CellFor("Jellyfin"); } }
        public void Refresh() { Changed("Plex"); Changed("Emby"); Changed("Jellyfin"); }
        public State StateOn(string server) { List<Copy> c; return Copies.TryGetValue(server, out c) ? State.Of(c) : new State(); }
        public Cell CellFor(string server) {
            Cell c = new Cell();
            State s = StateOn(server);
            if (!s.Has) { c.State = "Missing"; c.Text = "not there"; c.Tip = "Not on " + server + " (or not in the libraries picked in Settings)."; return c; }
            List<Copy> copies = Copies[server];
            string more = copies.Count > 1 ? " (" + copies.Count + " copies)" : "";
            if (s.Watched) {
                c.State = "Watched"; c.Text = Text.Day(s.Last); c.Percent = 100;
                c.Tip = "Watched on " + server + (s.Last.HasValue ? ", last played " + Text.Day(s.Last) : "") + more;
            } else if (s.PosMs > 0) {
                c.State = "Part"; c.Text = Text.Clock(s.PosMs);
                c.Percent = s.DurMs > 0 ? Math.Min(100.0, 100.0 * s.PosMs / s.DurMs) : 50;
                c.Tip = "Part-watched on " + server + ": stopped at " + Text.Clock(s.PosMs) + (s.DurMs > 0 ? " of " + Text.Clock(s.DurMs) : "") + (s.Last.HasValue ? ", " + Text.Day(s.Last) : "") + more;
            } else { c.State = "None"; c.Text = ""; c.Tip = "Not watched on " + server + more; }
            return c;
        }
    }

    /// <summary>Matches the same title across servers.</summary>
    public static class Matcher {
        /// <summary>The keys to match on, best first: films by IMDb, TMDb, then title and year; episodes by
        /// the show's TVDb, TMDb or IMDb id with season and episode, then the show's title with SxxEyy.</summary>
        public static List<string> Keys(RawItem i) {
            List<string> k = new List<string>();
            if (i.Kind == "Film") {
                if (i.Imdb != "") k.Add("f:imdb:" + i.Imdb.ToLowerInvariant());
                if (i.Tmdb != "") k.Add("f:tmdb:" + i.Tmdb);
                string t = Text.Norm(i.Title);
                if (t != "" && i.Year > 0) k.Add("f:t:" + t + "|" + i.Year.ToString(CultureInfo.InvariantCulture));
                return k;
            }
            if (i.Season >= 0 && i.Episode >= 0) {
                string se = "|" + i.Season.ToString(CultureInfo.InvariantCulture) + "|" + i.Episode.ToString(CultureInfo.InvariantCulture);
                if (i.STvdb != "") k.Add("e:tvdb:" + i.STvdb + se);
                if (i.STmdb != "") k.Add("e:tmdb:" + i.STmdb + se);
                if (i.SImdb != "") k.Add("e:imdb:" + i.SImdb.ToLowerInvariant() + se);
                string s = Text.Norm(i.Show);
                if (s != "") k.Add("e:t:" + s + se);
            }
            if (i.Tvdb != "") k.Add("e:own:tvdb:" + i.Tvdb);
            if (i.Imdb != "") k.Add("e:own:imdb:" + i.Imdb.ToLowerInvariant());
            return k;
        }

        public static List<Entry> Match(IEnumerable<RawItem> items) {
            Dictionary<string, Entry> byKey = new Dictionary<string, Entry>();
            List<Entry> all = new List<Entry>();
            foreach (RawItem it in items) {
                List<string> keys = Keys(it);
                Entry e = null;
                foreach (string k in keys) { Entry f; if (byKey.TryGetValue(k, out f)) { e = f; break; } }
                if (e == null) {
                    e = new Entry();
                    e.Kind = it.Kind; e.Name = it.Title; e.Show = it.Show; e.Year = it.Year; e.Season = it.Season; e.Episode = it.Episode;
                    all.Add(e);
                } else if (e.Year <= 0 && it.Year > 0) e.Year = it.Year;
                List<Copy> list;
                if (!e.Copies.TryGetValue(it.Server, out list)) { list = new List<Copy>(); e.Copies[it.Server] = list; }
                list.Add(it);
                foreach (string k in keys) if (!byKey.ContainsKey(k)) byKey[k] = e;
            }
            foreach (Entry e in all) e.OnServers = e.Copies.Count;
            all.Sort(delegate(Entry a, Entry b) {
                int c = (a.Kind == "Film" ? 0 : 1).CompareTo(b.Kind == "Film" ? 0 : 1);
                if (c != 0) return c;
                if (a.Kind == "Film") {
                    c = string.Compare(Text.Fold(a.Name), Text.Fold(b.Name), StringComparison.Ordinal);
                    return c != 0 ? c : a.Year.CompareTo(b.Year);
                }
                c = string.Compare(Text.Fold(a.Show), Text.Fold(b.Show), StringComparison.Ordinal);
                if (c != 0) return c;
                c = a.Season.CompareTo(b.Season);
                return c != 0 ? c : a.Episode.CompareTo(b.Episode);
            });
            return all;
        }
    }

    /// <summary>One change on one server: what it is now, what it becomes, and how it went.</summary>
    public class Change : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        void Changed(string n) { PropertyChangedEventHandler h = PropertyChanged; if (h != null) h(this, new PropertyChangedEventArgs(n)); }

        public Entry Entry;
        public string Title { get; set; }
        public string Server { get; set; }
        public string ItemId = "";
        public State Before = new State();   // as read; replaced by a fresh read just before writing
        public bool ToWatched;
        public long ToPosMs;
        public DateTime? ToLast;
        public string Action { get; set; }
        public string Why { get; set; }
        public bool Done;
        bool ticked = true;
        public bool Ticked { get { return ticked; } set { if (ticked != value) { ticked = value; Changed("Ticked"); } } }
        string status = "";
        public string Status { get { return status; } set { status = value; Changed("Status"); } }
        string tone = "Soft";
        public string StatusTone { get { return tone; } set { tone = value; Changed("StatusTone"); } }
        public string Search { get { return Text.Fold(Title + " " + Server + " " + Action); } }

        public static string ActionFor(State now, bool toWatched, long toPos) {
            if (toWatched) return "Mark watched";
            if (now.Watched) return toPos > 0 ? "Mark not watched, stopped at " + Text.Clock(toPos) : "Mark not watched";
            if (toPos > 0) return (now.PosMs > 0 ? "Move the resume point to " : "Set the resume point to ") + Text.Clock(toPos);
            return "Clear the resume point";
        }
    }

    /// <summary>Works out what should change, under the rule chosen.</summary>
    public static class Planner {
        public const long Tolerance = 30000;   // resume points within 30 seconds count as the same

        /// <summary>
        /// What the title should be everywhere. "recent": the server where you played it last wins.
        /// "anywhere": watched on any server counts as watched; otherwise the latest resume point.
        /// "master": the master server's status (titles not on the master are left alone).
        /// </summary>
        public static State Target(Entry e, IList<string> servers, string rule, string master) {
            List<State> st = new List<State>();
            foreach (string s in servers) { State x = e.StateOn(s); if (x.Has) { x.Source = s; st.Add(x); } }
            if (st.Count == 0) return null;
            if (rule == "master") {
                State m = st.FirstOrDefault(x => string.Equals(x.Source, master, StringComparison.OrdinalIgnoreCase));
                return m;
            }
            if (rule == "recent") {
                State best = null;
                foreach (State x in st) {
                    if (!x.Last.HasValue) continue;
                    if (best == null || x.Last.Value > best.Last.Value || (x.Last.Value == best.Last.Value && x.Watched && !best.Watched)) best = x;
                }
                if (best != null) return best;
            }
            // Watched anywhere counts as watched (and "recent" when no server says when).
            State w = null;
            foreach (State x in st) if (x.Watched && (w == null || (x.Last.HasValue && (!w.Last.HasValue || x.Last.Value > w.Last.Value)))) w = x;
            if (w != null) return w;
            State p = null;
            foreach (State x in st) {
                if (x.PosMs <= 0) continue;
                if (p == null) { p = x; continue; }
                bool newer = x.Last.HasValue && (!p.Last.HasValue || x.Last.Value > p.Last.Value);
                bool sameDate = x.Last == p.Last;
                if (newer || (sameDate && x.PosMs > p.PosMs)) p = x;
            }
            if (p != null) return p;
            return st[0];
        }

        public static bool Same(State a, State b) {
            if (a.Watched != b.Watched) return false;
            if (a.Watched) return true;
            return Math.Abs(a.PosMs - b.PosMs) <= Tolerance;
        }

        public static List<Change> Plan(IList<Entry> entries, IList<string> servers, string rule, string master, bool copyPos, bool allowUnwatch) {
            List<Change> changes = new List<Change>();
            bool mayUnwatch = allowUnwatch && rule != "anywhere";
            foreach (Entry e in entries) {
                // Differs: the servers it's on don't all agree.
                State first = null; bool differs = false; int on = 0;
                foreach (string s in servers) {
                    State x = e.StateOn(s);
                    if (!x.Has) continue;
                    on++;
                    if (first == null) first = x; else if (!Same(first, x)) differs = true;
                }
                e.Differs = differs;
                e.OnServers = on;
                if (on < 2) continue;
                State t = Target(e, servers, rule, master);
                if (t == null) continue;
                foreach (string s in servers) {
                    List<Copy> copies;
                    if (!e.Copies.TryGetValue(s, out copies)) continue;
                    foreach (Copy c in copies) {
                        State now = State.From(c);
                        bool toW = false; long toPos = 0; bool make = false;
                        if (t.Watched) { if (!now.Watched) { make = true; toW = true; } }
                        else if (now.Watched) {
                            if (mayUnwatch) { make = true; toW = false; toPos = copyPos ? t.PosMs : 0; }
                        } else if (copyPos && t.PosMs > 0) {
                            if (Math.Abs(now.PosMs - t.PosMs) > Tolerance) { make = true; toPos = t.PosMs; }
                        } else if (t.PosMs == 0 && now.PosMs > 0 && mayUnwatch) { make = true; toPos = 0; }
                        if (!make) continue;
                        Change ch = new Change();
                        ch.Entry = e; ch.Title = e.Display; ch.Server = s; ch.ItemId = c.Id;
                        ch.Before = now; ch.ToWatched = toW; ch.ToPosMs = toPos;
                        ch.ToLast = t.Last;
                        ch.Action = Change.ActionFor(now, toW, toPos);
                        string why = rule == "master" ? "the master" : rule == "recent" ? "played last" : "watched anywhere";
                        ch.Why = "Now " + now.Describe() + " on " + s + ".  " + t.Source + " (" + why + "): " + t.Describe() + ".";
                        changes.Add(ch);
                    }
                }
            }
            return changes;
        }
    }

    public class Library { public string Id = ""; public string Name = ""; public string Kind = ""; }
    public class User { public string Id = ""; public string Name = ""; public bool Admin; }
    public class TestResult {
        public string ServerName = ""; public string Version = ""; public string Account = ""; public string Note = "";
        public List<User> Users = new List<User>();
        public List<Library> Libraries = new List<Library>();
    }

    public class ServerException : Exception {
        public string Detail;
        public ServerException(string message, string detail) : base(message) { Detail = detail; }
    }

    /// <summary>One server. Plex, Emby and Jellyfin each have their own kind below.</summary>
    public abstract class Client {
        public static bool TestMode;   // tests: only servers on 127.0.0.1
        public static bool ReadOnly;   // nothing is ever written (a safety switch for trying it on real servers)
        public static string AppName = "Watched Status Sync", AppId = "Watched-Status-Sync", AppVersion = "1.00";
        public static int QuickSec = 15, PageSec = 30;
        public string Kind = "", SecretName = "API key";
        public string Url = "", Secret = "", UserId = "", Version = "";
        public List<string> Libraries = new List<string>();
        public List<string> Log = new List<string>();

        protected abstract void AddHeaders(HttpWebRequest r);
        public abstract TestResult Test();
        public abstract List<RawItem> Read(Job job);
        public abstract State Get(string id);
        public abstract void Set(string id, bool watched, long posMs, DateTime? last, State now);

        protected static string PathOnly(string p) { int q = p.IndexOf('?'); return q < 0 ? p : p.Substring(0, q); }

        public string Send(string method, string path, string body, int seconds) {
            string url = (Url ?? "").Trim().TrimEnd('/');
            if (url == "") throw new ServerException(Kind + "'s address isn't set (Settings).", "");
            if (!Regex.IsMatch(url, "^https?://", RegexOptions.IgnoreCase)) url = "http://" + url;
            Uri uri = new Uri(url + path);
            if (TestMode && uri.Host != "127.0.0.1" && uri.Host != "localhost") throw new ServerException("Tests only talk to servers on this PC (127.0.0.1), not " + uri.Host + ".", "");
            if (ReadOnly && (method != "GET" || path.StartsWith("/:/"))) throw new ServerException("Read-only: " + Kind + " was not changed.", method + " " + PathOnly(path));
            HttpWebRequest r = (HttpWebRequest)WebRequest.Create(uri);
            r.Method = method; r.Timeout = seconds * 1000; r.ReadWriteTimeout = seconds * 1000;
            r.Accept = "application/json"; r.UserAgent = AppName + "/" + AppVersion;
            r.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            AddHeaders(r);
            if (body != null) {
                byte[] b = Encoding.UTF8.GetBytes(body);
                r.ContentType = "application/json"; r.ContentLength = b.Length;
                using (Stream s = r.GetRequestStream()) s.Write(b, 0, b.Length);
            } else if (method != "GET") r.ContentLength = 0;
            try {
                using (HttpWebResponse resp = (HttpWebResponse)r.GetResponse())
                using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) return sr.ReadToEnd();
            } catch (WebException e) {
                if (e.Status == WebExceptionStatus.Timeout)
                    throw new ServerException(Kind + " didn't answer within " + seconds + " seconds. Check that " + Kind + " is on and its address in Settings is right, then try again.", method + " " + PathOnly(path) + ": " + e.Message);
                HttpWebResponse hr = e.Response as HttpWebResponse;
                if (hr != null) {
                    int code = (int)hr.StatusCode;
                    string detail = "";
                    try { using (StreamReader sr = new StreamReader(hr.GetResponseStream())) detail = sr.ReadToEnd(); }
                    catch (Exception x) { detail = "(no details: " + x.Message + ")"; }
                    if (detail.Length > 400) detail = detail.Substring(0, 400);
                    if (code == 401 || code == 403) throw new ServerException(Kind + " said no: the " + SecretName + " isn't right (" + code + ").", method + " " + PathOnly(path));
                    throw new ServerException(Kind + " answered with an error (" + code + ") for " + PathOnly(path) + ".", method + " " + PathOnly(path) + ": " + detail);
                }
                throw new ServerException("Couldn't reach " + Kind + " at " + url + ": " + e.Message, e.ToString());
            }
        }

        public object Call(string method, string path, string body, int seconds) {
            string s = Send(method, path, body, seconds);
            if (string.IsNullOrWhiteSpace(s)) return null;
            string t = s.TrimStart();
            if (!t.StartsWith("{") && !t.StartsWith("[")) return null;   // Plex answers some calls with nothing or XML
            return Json.Parse(s);
        }

        public static bool AtLeast(string version, int major, int minor) {
            Match m = Regex.Match(version ?? "", @"^(\d+)\.(\d+)");
            if (!m.Success) return false;
            int a = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture), b = int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture);
            return a > major || (a == major && b >= minor);
        }
    }

    public class PlexClient : Client {
        static readonly DateTime Epoch = new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc);
        const string Ident = "&identifier=com.plexapp.plugins.library";
        public PlexClient() { Kind = "Plex"; SecretName = "token"; }

        protected override void AddHeaders(HttpWebRequest r) {
            r.Headers["X-Plex-Token"] = Secret;
            r.Headers["X-Plex-Product"] = AppName;
            r.Headers["X-Plex-Version"] = AppVersion;
            r.Headers["X-Plex-Client-Identifier"] = AppId;
        }

        public override TestResult Test() {
            object mc = Json.Get(Call("GET", "/", null, QuickSec), "MediaContainer");
            TestResult t = new TestResult();
            t.ServerName = Json.Str(mc, "friendlyName"); t.Version = Json.Str(mc, "version"); Version = t.Version;
            try { t.Account = Json.Str(Json.Get(Call("GET", "/myplex/account", null, QuickSec), "MyPlex"), "username"); }
            catch (Exception e) { Log.Add("Plex account name not read: " + e.Message); }
            t.Libraries = Sections();
            return t;
        }

        List<Library> Sections() {
            List<Library> list = new List<Library>();
            foreach (object d in Json.Arr(Json.Get(Call("GET", "/library/sections", null, QuickSec), "MediaContainer"), "Directory")) {
                string type = Json.Str(d, "type");
                if (type != "movie" && type != "show") continue;
                Library l = new Library(); l.Id = Json.Str(d, "key"); l.Name = Json.Str(d, "title"); l.Kind = type == "movie" ? "Films" : "TV";
                list.Add(l);
            }
            return list;
        }

        IEnumerable<object> Page(string key, int type, Job job) {
            int start = 0; const int size = 300;
            while (true) {
                if (job != null && job.Cancel) yield break;
                object mc = Json.Get(Call("GET", "/library/sections/" + key + "/all?type=" + type + "&includeGuids=1&X-Plex-Container-Start=" + start + "&X-Plex-Container-Size=" + size, null, PageSec), "MediaContainer");
                object[] md = Json.Arr(mc, "Metadata");
                foreach (object m in md) yield return m;
                long total = Json.Num(mc, "totalSize");
                start += md.Length;
                if (md.Length == 0 || (total > 0 && start >= total) || (total == 0 && md.Length < size)) yield break;
                if (job != null) job.Status = "Reading Plex... " + start.ToString("N0", CultureInfo.InvariantCulture) + (total > 0 ? " of " + total.ToString("N0", CultureInfo.InvariantCulture) : "");
            }
        }

        public static void TakeGuid(string g, ref string imdb, ref string tmdb, ref string tvdb) {
            if (string.IsNullOrEmpty(g)) return;
            Match x = Regex.Match(g, @"^(?:com\.plexapp\.agents\.)?(imdb|tmdb|themoviedb|tvdb|thetvdb)://([^/?]+)", RegexOptions.IgnoreCase);
            if (!x.Success) return;
            string k = x.Groups[1].Value.ToLowerInvariant(), v = x.Groups[2].Value;
            if (k == "imdb") { if (imdb == "" && v.StartsWith("tt")) imdb = v; }
            else if (k == "tmdb" || k == "themoviedb") { if (tmdb == "") tmdb = v; }
            else if (tvdb == "") tvdb = v;
        }

        static void Ids(object m, out string imdb, out string tmdb, out string tvdb) {
            imdb = ""; tmdb = ""; tvdb = "";
            foreach (object g in Json.Arr(m, "Guid")) TakeGuid(Json.Str(g, "id"), ref imdb, ref tmdb, ref tvdb);
            TakeGuid(Json.Str(m, "guid"), ref imdb, ref tmdb, ref tvdb);
        }

        void Fill(Copy c, object m) {
            long vc = Json.Num(m, "viewCount");
            c.Watched = vc > 0; c.Plays = (int)vc;
            c.PosMs = c.Watched ? 0 : Json.Num(m, "viewOffset");
            c.DurMs = Json.Num(m, "duration");
            long lv = Json.Num(m, "lastViewedAt");
            c.Last = lv > 0 ? (DateTime?)Epoch.AddSeconds(lv) : null;
        }

        public override List<RawItem> Read(Job job) {
            if (Version == "") Version = Json.Str(Json.Get(Call("GET", "/", null, QuickSec), "MediaContainer"), "version");
            List<RawItem> list = new List<RawItem>();
            foreach (Library lib in Sections()) {
                if (!Libraries.Contains(lib.Id)) continue;
                if (job != null) job.Status = "Reading Plex: " + lib.Name + "...";
                if (lib.Kind == "Films") {
                    foreach (object m in Page(lib.Id, 1, job)) {
                        RawItem it = new RawItem(); it.Server = Kind; it.Library = lib.Name; it.Kind = "Film";
                        it.Id = Json.Str(m, "ratingKey"); it.Title = Json.Str(m, "title"); it.Year = (int)Json.Num(m, "year");
                        Ids(m, out it.Imdb, out it.Tmdb, out it.Tvdb);
                        Fill(it, m);
                        list.Add(it);
                    }
                } else {
                    Dictionary<string, string[]> shows = new Dictionary<string, string[]>();
                    foreach (object m in Page(lib.Id, 2, job)) {
                        string a, b, c; Ids(m, out a, out b, out c);
                        shows[Json.Str(m, "ratingKey")] = new string[] { a, b, c, Json.Str(m, "title") };
                    }
                    foreach (object m in Page(lib.Id, 4, job)) {
                        RawItem it = new RawItem(); it.Server = Kind; it.Library = lib.Name; it.Kind = "Episode";
                        it.Id = Json.Str(m, "ratingKey"); it.Title = Json.Str(m, "title"); it.Show = Json.Str(m, "grandparentTitle");
                        it.Season = Json.Get(m, "parentIndex") == null ? -1 : (int)Json.Num(m, "parentIndex");
                        it.Episode = Json.Get(m, "index") == null ? -1 : (int)Json.Num(m, "index");
                        Ids(m, out it.Imdb, out it.Tmdb, out it.Tvdb);
                        string[] s;
                        if (shows.TryGetValue(Json.Str(m, "grandparentRatingKey"), out s)) { it.SImdb = s[0]; it.STmdb = s[1]; it.STvdb = s[2]; if (it.Show == "") it.Show = s[3]; }
                        Fill(it, m);
                        list.Add(it);
                    }
                }
                if (job != null && job.Cancel) break;
            }
            return list;
        }

        public override State Get(string id) {
            object m = Json.Arr(Json.Get(Call("GET", "/library/metadata/" + Uri.EscapeDataString(id), null, QuickSec), "MediaContainer"), "Metadata").FirstOrDefault();
            if (m == null) throw new ServerException("Plex doesn't have that item any more.", id);
            Copy c = new Copy(); Fill(c, m);
            return State.From(c);
        }

        public override void Set(string id, bool watched, long posMs, DateTime? last, State now) {
            string key = "?key=" + Uri.EscapeDataString(id) + Ident;
            if (watched) { if (!now.Watched) Send("GET", "/:/scrobble" + key, null, QuickSec); return; }
            if (now.Watched || (posMs == 0 && now.PosMs > 0)) Send("GET", "/:/unscrobble" + key, null, QuickSec);   // not watched (and no resume point)
            if (posMs > 0) Send("GET", "/:/progress" + key + "&time=" + posMs.ToString(CultureInfo.InvariantCulture) + "&state=stopped", null, QuickSec);
        }
    }

    /// <summary>Emby and Jellyfin (Jellyfin grew out of Emby, so most calls are the same).</summary>
    public class EmbyClient : Client {
        public bool Jelly;
        public bool NewApi;   // Jellyfin 10.9 and later: /UserItems and /UserPlayedItems
        public EmbyClient(bool jellyfin) { Jelly = jellyfin; Kind = jellyfin ? "Jellyfin" : "Emby"; SecretName = "API key"; }

        protected override void AddHeaders(HttpWebRequest r) {
            if (Jelly) r.Headers["Authorization"] = "MediaBrowser Client=\"" + AppName + "\", Device=\"Windows\", DeviceId=\"" + AppId + "\", Version=\"" + AppVersion + "\", Token=\"" + Secret + "\"";
            else r.Headers["X-Emby-Token"] = Secret;
        }

        void Info() {
            object i = Call("GET", "/System/Info", null, QuickSec);
            Version = Json.Str(i, "Version");
            NewApi = Jelly && AtLeast(Version, 10, 9);
        }

        public List<User> Users() {
            List<User> list = new List<User>();
            foreach (object u in Json.Arr(Call("GET", "/Users", null, QuickSec), null)) {
                User x = new User(); x.Id = Json.Str(u, "Id"); x.Name = Json.Str(u, "Name"); x.Admin = Json.Bool(Json.Get(u, "Policy"), "IsAdministrator");
                list.Add(x);
            }
            return list;
        }

        public List<Library> Views(string uid) {
            List<Library> list = new List<Library>();
            object r = Call("GET", NewApi ? "/UserViews?userId=" + Uri.EscapeDataString(uid) : "/Users/" + Uri.EscapeDataString(uid) + "/Views", null, QuickSec);
            foreach (object v in Json.Arr(r, "Items")) {
                string ct = Json.Str(v, "CollectionType").ToLowerInvariant();
                string kind = ct == "movies" || ct == "homevideos" ? "Films" : ct == "tvshows" ? "TV" : ct == "" || ct == "mixed" ? "Mixed" : "";
                if (kind == "") continue;   // music, books, photos, playlists, live TV...
                Library l = new Library(); l.Id = Json.Str(v, "Id"); l.Name = Json.Str(v, "Name"); l.Kind = kind;
                list.Add(l);
            }
            return list;
        }

        public override TestResult Test() {
            object i = Call("GET", "/System/Info", null, QuickSec);
            TestResult t = new TestResult();
            t.ServerName = Json.Str(i, "ServerName"); t.Version = Json.Str(i, "Version");
            Version = t.Version; NewApi = Jelly && AtLeast(Version, 10, 9);
            t.Users = Users();
            string uid = UserId;
            if (uid == "" || !t.Users.Any(u => u.Id == uid)) { User pick = t.Users.FirstOrDefault(u => u.Admin) ?? t.Users.FirstOrDefault(); uid = pick == null ? "" : pick.Id; }
            if (uid != "") t.Libraries = Views(uid);
            if (Jelly) t.Note = NewApi ? "Uses Jellyfin's newer calls (UserItems, UserPlayedItems)." : "Uses Jellyfin's older calls (Users/.../Items).";
            return t;
        }

        string ItemsPath(string query) {
            if (NewApi) return "/Items?userId=" + Uri.EscapeDataString(UserId) + "&" + query;
            return "/Users/" + Uri.EscapeDataString(UserId) + "/Items?" + query;
        }

        IEnumerable<object> Page(string parent, string types, string fields, Job job, string libName) {
            int start = 0; const int size = 500;
            while (true) {
                if (job != null && job.Cancel) yield break;
                object r = Call("GET", ItemsPath("ParentId=" + Uri.EscapeDataString(parent) + "&Recursive=true&IncludeItemTypes=" + types + "&Fields=" + fields + "&EnableUserData=true&EnableImages=false&StartIndex=" + start + "&Limit=" + size), null, PageSec);
                object[] items = Json.Arr(r, "Items");
                foreach (object m in items) yield return m;
                long total = Json.Num(r, "TotalRecordCount");
                start += items.Length;
                if (items.Length == 0 || start >= total) yield break;
                if (job != null) job.Status = "Reading " + Kind + ": " + libName + "... " + start.ToString("N0", CultureInfo.InvariantCulture) + " of " + total.ToString("N0", CultureInfo.InvariantCulture);
            }
        }

        static string Pid(object m, string name) { return Json.Str(Json.Get(m, "ProviderIds"), name).Trim(); }

        static void Fill(Copy c, object ud, long runTicks) {
            c.Watched = Json.Bool(ud, "Played");
            c.PosMs = c.Watched ? 0 : Json.Num(ud, "PlaybackPositionTicks") / 10000;
            c.Last = Json.Date(Json.Str(ud, "LastPlayedDate"));
            c.Plays = (int)Json.Num(ud, "PlayCount");
            c.DurMs = runTicks / 10000;
        }

        public override List<RawItem> Read(Job job) {
            Info();
            if (UserId == "") throw new ServerException("No " + Kind + " user is picked (Settings).", "");
            List<RawItem> list = new List<RawItem>();
            foreach (Library lib in Views(UserId)) {
                if (!Libraries.Contains(lib.Id)) continue;
                if (job != null) job.Status = "Reading " + Kind + ": " + lib.Name + "...";
                Dictionary<string, string[]> shows = new Dictionary<string, string[]>();
                if (lib.Kind != "Films")
                    foreach (object s in Page(lib.Id, "Series", "ProviderIds", job, lib.Name))
                        shows[Json.Str(s, "Id")] = new string[] { Pid(s, "Imdb"), Pid(s, "Tmdb"), Pid(s, "Tvdb") };
                foreach (object m in Page(lib.Id, "Movie,Episode", "ProviderIds,ProductionYear", job, lib.Name)) {
                    RawItem it = new RawItem(); it.Server = Kind; it.Library = lib.Name;
                    it.Kind = Json.Str(m, "Type") == "Episode" ? "Episode" : "Film";
                    it.Id = Json.Str(m, "Id"); it.Title = Json.Str(m, "Name"); it.Year = (int)Json.Num(m, "ProductionYear");
                    it.Imdb = Pid(m, "Imdb"); it.Tmdb = Pid(m, "Tmdb"); it.Tvdb = Pid(m, "Tvdb");
                    if (it.Kind == "Episode") {
                        it.Show = Json.Str(m, "SeriesName");
                        it.Season = Json.Get(m, "ParentIndexNumber") == null ? -1 : (int)Json.Num(m, "ParentIndexNumber");
                        it.Episode = Json.Get(m, "IndexNumber") == null ? -1 : (int)Json.Num(m, "IndexNumber");
                        string[] s;
                        if (shows.TryGetValue(Json.Str(m, "SeriesId"), out s)) { it.SImdb = s[0]; it.STmdb = s[1]; it.STvdb = s[2]; }
                    }
                    Fill(it, Json.Get(m, "UserData"), Json.Num(m, "RunTimeTicks"));
                    list.Add(it);
                }
                if (job != null && job.Cancel) break;
            }
            return list;
        }

        string UserDataPath(string id) {
            if (NewApi) return "/UserItems/" + Uri.EscapeDataString(id) + "/UserData?userId=" + Uri.EscapeDataString(UserId);
            return "/Users/" + Uri.EscapeDataString(UserId) + "/Items/" + Uri.EscapeDataString(id) + "/UserData";
        }

        IDictionary<string, object> RawUserData(string id, out long runTicks) {
            runTicks = 0;
            if (NewApi) return Call("GET", UserDataPath(id), null, QuickSec) as IDictionary<string, object>;
            object item = Call("GET", "/Users/" + Uri.EscapeDataString(UserId) + "/Items/" + Uri.EscapeDataString(id), null, QuickSec);
            runTicks = Json.Num(item, "RunTimeTicks");
            return Json.Get(item, "UserData") as IDictionary<string, object>;
        }

        public override State Get(string id) {
            if (Version == "") Info();
            long rt;
            IDictionary<string, object> ud = RawUserData(id, out rt);
            if (ud == null) throw new ServerException(Kind + " didn't give the item's watched status.", id);
            Copy c = new Copy(); Fill(c, ud, rt);
            return State.From(c);
        }

        public override void Set(string id, bool watched, long posMs, DateTime? last, State now) {
            if (Version == "") Info();
            string played = NewApi ? "/UserPlayedItems/" + Uri.EscapeDataString(id) + "?userId=" + Uri.EscapeDataString(UserId)
                                   : "/Users/" + Uri.EscapeDataString(UserId) + "/PlayedItems/" + Uri.EscapeDataString(id);
            if (watched) {
                if (now.Watched) return;
                string date = "";
                if (last.HasValue) {
                    string sep = played.Contains("?") ? "&" : "?";
                    date = Jelly ? sep + "datePlayed=" + Uri.EscapeDataString(Json.Iso(last))
                                 : sep + "DatePlayed=" + last.Value.ToUniversalTime().ToString("yyyyMMddHHmmss", CultureInfo.InvariantCulture);
                }
                Send("POST", played + date, null, QuickSec);
                return;
            }
            if (now.Watched) Send("DELETE", played, null, QuickSec);
            long rt;
            IDictionary<string, object> ud = RawUserData(id, out rt);   // read again: the change above changed it
            if (ud == null) throw new ServerException(Kind + " didn't give the item's watched status.", id);
            if (Math.Abs(Json.Num(ud, "PlaybackPositionTicks") / 10000 - posMs) <= 1000 && !Json.Bool(ud, "Played")) return;
            Dictionary<string, object> body = new Dictionary<string, object>(ud);
            body["PlaybackPositionTicks"] = posMs * 10000;
            body["Played"] = false;
            if (posMs > 0 && last.HasValue) body["LastPlayedDate"] = Json.Iso(last);
            body.Remove("PlayedPercentage");
            Send("POST", UserDataPath(id), Json.Write(body), QuickSec);
        }
    }

    /// <summary>Pretend servers with made-up titles, for -Demo. Changes stay in memory.</summary>
    public class DemoClient : Client {
        static Dictionary<string, List<RawItem>> data;
        public DemoClient(string kind) { Kind = kind; SecretName = kind == "Plex" ? "token" : "API key"; }
        protected override void AddHeaders(HttpWebRequest r) { }

        static DateTime Ago(double days) { return DateTime.UtcNow.Date.AddHours(20).AddDays(-days); }

        static void Make() {
            data = new Dictionary<string, List<RawItem>>(StringComparer.OrdinalIgnoreCase);
            foreach (string s in new string[] { "Plex", "Emby", "Jellyfin" }) data[s] = new List<RawItem>();
            // Old films that are free to watch (public domain), with made-up viewing.
            //  title, year, imdb, minutes, then per server (Plex, Emby, Jellyfin): "w:days" watched, "p:minutes:days" part, "-" not watched, "x" not there
            string[][] films = {
                new string[] { "Night of the Living Dead", "1968", "tt0063350", "96", "w:12", "-", "w:12" },
                new string[] { "His Girl Friday", "1940", "tt0032599", "92", "p:41:2", "-", "p:18:9" },
                new string[] { "Nosferatu", "1922", "tt0013442", "94", "-", "w:30", "-" },
                new string[] { "The General", "1926", "tt0017925", "78", "w:60", "w:60", "w:60" },
                new string[] { "Metropolis", "1927", "tt0017136", "153", "p:72:5", "p:72:5", "-" },
                new string[] { "Plan 9 from Outer Space", "1957", "tt0052077", "79", "-", "-", "-" },
                new string[] { "Charade", "1963", "tt0056923", "113", "w:3", "p:64:20", "x" },
                new string[] { "The Kid", "1921", "tt0012349", "68", "-", "w:44", "w:44" },
                new string[] { "Sherlock Jr.", "1924", "tt0015324", "45", "w:90", "-", "w:2" },
                new string[] { "Detour", "1945", "tt0037638", "68", "p:30:1", "w:200", "-" },
                new string[] { "D.O.A.", "1950", "", "83", "-", "-", "w:15" },
                new string[] { "The Little Shop of Horrors", "1960", "tt0054033", "72", "w:7", "w:7", "w:7" },
                new string[] { "Carnival of Souls", "1962", "tt0055830", "78", "x", "p:22:4", "-" },
                new string[] { "The Last Man on Earth", "1964", "tt0058700", "86", "-", "-", "x" },
                new string[] { "Reefer Madness", "1936", "tt0028346", "66", "w:400", "-", "-" },
                new string[] { "The Phantom of the Opera", "1925", "tt0016220", "93", "-", "w:6", "p:50:1" },
                new string[] { "My Man Godfrey", "1936", "tt0028010", "94", "-", "-", "-" },
                new string[] { "The Hitch-Hiker", "1953", "tt0045877", "71", "p:12:3", "x", "p:12:3" },
            };
            int n = 1;
            foreach (string[] f in films) {
                for (int s = 0; s < 3; s++) {
                    string spec = f[4 + s];
                    if (spec == "x") continue;
                    RawItem it = new RawItem();
                    it.Server = s == 0 ? "Plex" : s == 1 ? "Emby" : "Jellyfin"; it.Kind = "Film"; it.Title = f[0];
                    it.Year = int.Parse(f[1], CultureInfo.InvariantCulture); it.Imdb = s == 0 && it.Year == 1950 ? "" : f[2];
                    it.Id = "demo-" + it.Server.ToLowerInvariant() + "-" + (n * 10 + s); it.Library = "Films";
                    it.DurMs = long.Parse(f[3], CultureInfo.InvariantCulture) * 60000;
                    Apply(it, spec);
                    data[it.Server].Add(it);
                }
                n++;
            }
            // Made-up shows.
            string[][] eps = {
                new string[] { "Harbour Lights", "1", "1", "Low Tide", "w:20", "w:20", "w:20" },
                new string[] { "Harbour Lights", "1", "2", "The Lighthouse Keeper", "w:19", "w:19", "-" },
                new string[] { "Harbour Lights", "1", "3", "Fog Bank", "w:4", "-", "-" },
                new string[] { "Harbour Lights", "1", "4", "Mackerel Sky", "p:21:1", "-", "-" },
                new string[] { "Harbour Lights", "1", "5", "Spring Tide", "-", "-", "-" },
                new string[] { "Harbour Lights", "1", "6", "Home Port", "-", "-", "-" },
                new string[] { "The Allotment", "1", "1", "Seed Potatoes", "w:50", "w:50", "w:50" },
                new string[] { "The Allotment", "1", "2", "Slugs", "w:49", "w:49", "w:49" },
                new string[] { "The Allotment", "1", "3", "The Prize Marrow", "w:48", "-", "w:48" },
                new string[] { "The Allotment", "2", "1", "New Neighbours", "-", "w:10", "-" },
                new string[] { "The Allotment", "2", "2", "Frost", "-", "p:14:8", "-" },
                new string[] { "Copper Street Station", "1", "1", "Night Shift", "w:3", "x", "-" },
                new string[] { "Copper Street Station", "1", "2", "The Lost Umbrella", "-", "x", "w:1" },
                new string[] { "Copper Street Station", "1", "3", "Overtime", "-", "x", "-" },
            };
            n = 1;
            foreach (string[] e in eps) {
                for (int s = 0; s < 3; s++) {
                    string spec = e[4 + s];
                    if (spec == "x") continue;
                    RawItem it = new RawItem();
                    it.Server = s == 0 ? "Plex" : s == 1 ? "Emby" : "Jellyfin"; it.Kind = "Episode"; it.Show = e[0]; it.Title = e[3];
                    it.Season = int.Parse(e[1], CultureInfo.InvariantCulture); it.Episode = int.Parse(e[2], CultureInfo.InvariantCulture);
                    it.Id = "demo-" + it.Server.ToLowerInvariant() + "-e" + (n * 10 + s); it.Library = "TV";
                    it.DurMs = 29 * 60000;
                    Apply(it, spec);
                    data[it.Server].Add(it);
                }
                n++;
            }
        }

        static void Apply(RawItem it, string spec) {
            string[] p = spec.Split(':');
            if (p[0] == "w") { it.Watched = true; it.Plays = 1; it.Last = Ago(double.Parse(p[1], CultureInfo.InvariantCulture)); }
            else if (p[0] == "p") { it.PosMs = long.Parse(p[1], CultureInfo.InvariantCulture) * 60000 + 17000; it.Last = Ago(double.Parse(p[2], CultureInfo.InvariantCulture)); }
        }

        public static void Reset() { data = null; }

        public override TestResult Test() {
            if (data == null) Make();
            TestResult t = new TestResult();
            t.ServerName = "Pretend " + Kind; t.Version = Kind == "Plex" ? "1.0 (demo)" : "10.0 (demo)"; Version = t.Version;
            if (Kind == "Plex") t.Account = "demo";
            else { User u = new User(); u.Id = "demo-user"; u.Name = "Demo"; u.Admin = true; t.Users.Add(u); }
            Library f = new Library(); f.Id = "films"; f.Name = "Films"; f.Kind = "Films"; t.Libraries.Add(f);
            Library v = new Library(); v.Id = "tv"; v.Name = "TV"; v.Kind = "TV"; t.Libraries.Add(v);
            return t;
        }

        public override List<RawItem> Read(Job job) {
            if (data == null) Make();
            List<RawItem> list = new List<RawItem>();
            foreach (RawItem i in data[Kind]) {
                if (!Libraries.Contains(i.Library == "Films" ? "films" : "tv")) continue;
                RawItem c = (RawItem)i.MemberwiseCloneItem();
                list.Add(c);
            }
            Thread.Sleep(250);
            return list;
        }

        RawItem Find(string id) {
            if (data == null) Make();
            RawItem i = data[Kind].FirstOrDefault(x => x.Id == id);
            if (i == null) throw new ServerException("The pretend " + Kind + " doesn't have that item.", id);
            return i;
        }
        public override State Get(string id) { return State.From(Find(id)); }
        public override void Set(string id, bool watched, long posMs, DateTime? last, State now) {
            RawItem i = Find(id);
            Thread.Sleep(40);
            i.Watched = watched; i.PosMs = watched ? 0 : posMs;
            if (watched || posMs > 0) i.Last = last.HasValue ? last : DateTime.UtcNow;
        }
    }

    public static class CloneHelp {
        public static RawItem MemberwiseCloneItem(this RawItem i) {
            RawItem c = new RawItem();
            c.Server = i.Server; c.Id = i.Id; c.Library = i.Library; c.Watched = i.Watched; c.PosMs = i.PosMs; c.DurMs = i.DurMs; c.Last = i.Last; c.Plays = i.Plays;
            c.Kind = i.Kind; c.Title = i.Title; c.Show = i.Show; c.Imdb = i.Imdb; c.Tmdb = i.Tmdb; c.Tvdb = i.Tvdb;
            c.SImdb = i.SImdb; c.STmdb = i.STmdb; c.STvdb = i.STvdb; c.Year = i.Year; c.Season = i.Season; c.Episode = i.Episode;
            return c;
        }
    }

    /// <summary>Searching the lists.</summary>
    public static class Filter {
        static string[] Words(string search) { return Text.Fold(search ?? "").Split(new char[] { ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries); }
        public static List<Entry> Entries(IList<Entry> all, string kind, string search, string show) {
            string[] w = Words(search);
            List<Entry> o = new List<Entry>();
            foreach (Entry e in all) {
                if (e.Kind != kind) continue;
                if (show == "Different" && !e.Differs) continue;
                if (show == "One" && !e.OneOnly) continue;
                string h = e.Search; bool ok = true;
                foreach (string x in w) if (!h.Contains(x)) { ok = false; break; }
                if (ok) o.Add(e);
            }
            return o;
        }
        public static List<Change> Changes(IList<Change> all, string search) {
            string[] w = Words(search);
            List<Change> o = new List<Change>();
            foreach (Change c in all) {
                string h = c.Search; bool ok = true;
                foreach (string x in w) if (!h.Contains(x)) { ok = false; break; }
                if (ok) o.Add(c);
            }
            return o;
        }
    }

    /// <summary>Reading the servers, or making the changes, in the background.</summary>
    public class Job {
        public List<Client> Clients = new List<Client>();
        public List<Change> Changes = new List<Change>();
        public List<RawItem> Items = new List<RawItem>();
        public List<Entry> Entries = new List<Entry>();
        public List<string> Errors = new List<string>();
        public List<string> Failed = new List<string>();   // servers that couldn't be read
        public List<string> Log = new List<string>();
        public string Mode = "read";        // read or apply
        public string HistoryPath = "";     // apply: the before-snapshot is written here first
        public string HistoryKind = "sync"; // sync or undo
        public string Rule = "";
        public string UndoOf = "";          // undo: the snapshot it puts back (marked as undone afterwards)
        public volatile bool Cancel, Finished;
        public volatile int Done, Total, Good, Bad;
        public volatile string Status = "";
        Thread thread;

        public void Start() { thread = new Thread(Run); thread.IsBackground = true; thread.Start(); }

        Client Find(string kind) { return Clients.FirstOrDefault(c => string.Equals(c.Kind, kind, StringComparison.OrdinalIgnoreCase)); }

        public void Run() {
            try {
                if (Mode == "read") RunRead(); else RunApply();
            } catch (Exception e) {
                Errors.Add(e.Message); Log.Add("Job error: " + e);
            } finally {
                foreach (Client c in Clients) { lock (Log) Log.AddRange(c.Log); c.Log.Clear(); }
                Finished = true;
            }
        }

        void RunRead() {
            Total = Clients.Count;
            foreach (Client c in Clients) {
                if (Cancel) break;
                Status = "Reading " + c.Kind + "...";
                try {
                    List<RawItem> got = c.Read(this);
                    Items.AddRange(got);
                    Log.Add("Read " + c.Kind + " " + c.Version + ": " + got.Count + " items");
                } catch (Exception e) {
                    Failed.Add(c.Kind);
                    Errors.Add(c.Kind + ": " + e.Message);
                    ServerException se = e as ServerException;
                    Log.Add("Couldn't read " + c.Kind + ": " + e.Message + (se != null && se.Detail != "" ? " [" + se.Detail + "]" : ""));
                }
                Done++;
            }
            Status = "Matching...";
            Entries = Matcher.Match(Items);
        }

        static Dictionary<string, object> StateDict(State s) {
            Dictionary<string, object> d = new Dictionary<string, object>();
            d["Watched"] = s.Watched; d["PosMs"] = s.PosMs; d["Last"] = Json.Iso(s.Last);
            return d;
        }

        void WriteHistory(bool finished) {
            if (HistoryPath == "") return;
            Dictionary<string, object> h = new Dictionary<string, object>();
            h["App"] = Client.AppName + " " + Client.AppVersion;
            h["When"] = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture);
            h["Kind"] = HistoryKind; h["Rule"] = Rule; h["Finished"] = finished; h["Undone"] = false;
            if (UndoOf != "") h["UndoOf"] = Path.GetFileName(UndoOf);
            List<object> list = new List<object>();
            foreach (Change c in Changes) {
                if (!c.Ticked) continue;
                Dictionary<string, object> d = new Dictionary<string, object>();
                d["Server"] = c.Server; d["Id"] = c.ItemId; d["Title"] = c.Title; d["Action"] = c.Action;
                d["Before"] = StateDict(c.Before);
                Dictionary<string, object> to = new Dictionary<string, object>();
                to["Watched"] = c.ToWatched; to["PosMs"] = c.ToPosMs; to["Last"] = Json.Iso(c.ToLast);
                d["After"] = to;
                d["Done"] = c.Done; d["Result"] = c.Status;
                list.Add(d);
            }
            h["Changes"] = list;
            File.WriteAllText(HistoryPath, Json.Write(h), new UTF8Encoding(false));
        }

        void RunApply() {
            List<Change> todo = Changes.Where(c => c.Ticked).ToList();
            Total = todo.Count * 2;
            // 1. How each one is right now, saved before anything is written.
            foreach (Change c in todo) {
                if (Cancel) break;
                Status = "Checking " + (Done + 1) + " of " + todo.Count + "...";
                Client cl = Find(c.Server);
                try {
                    if (cl == null) throw new ServerException(c.Server + " isn't set up (Settings).", "");
                    c.Before = cl.Get(c.ItemId);
                    c.Action = Change.ActionFor(c.Before, c.ToWatched, c.ToPosMs);
                } catch (Exception e) {
                    c.Status = "Not changed: " + e.Message; c.StatusTone = "Bad"; c.Ticked = false; Bad++;
                    ServerException se = e as ServerException;
                    Log.Add("Check " + c.Server + " " + c.ItemId + " (" + c.Title + "): " + e.Message + (se != null && se.Detail != "" ? " [" + se.Detail + "]" : ""));
                }
                Done++;
            }
            todo = todo.Where(c => c.Ticked).ToList();
            Total = Done + todo.Count;
            WriteHistory(false);
            Log.Add("Before-snapshot saved: " + HistoryPath);
            // 2. The changes, each checked afterwards.
            foreach (Change c in todo) {
                if (Cancel) { c.Status = "Not changed: stopped"; c.StatusTone = "Soft"; continue; }
                Status = "Changing " + (Good + Bad + 1) + " of " + (todo.Count + Bad) + ": " + c.Title;
                Client cl = Find(c.Server);
                try {
                    if (Planner.Same(c.Before, new State { Has = true, Watched = c.ToWatched, PosMs = c.ToPosMs }) && (c.ToWatched || c.ToPosMs > 0 || c.Before.PosMs == 0)) {
                        c.Status = "Already like that"; c.StatusTone = "Good"; c.Done = true; Good++; Done++; continue;
                    }
                    cl.Set(c.ItemId, c.ToWatched, c.ToPosMs, c.ToLast, c.Before);
                    State after = cl.Get(c.ItemId);
                    State want = new State(); want.Has = true; want.Watched = c.ToWatched; want.PosMs = c.ToPosMs;
                    if (!Planner.Same(after, want)) throw new ServerException(c.Server + " didn't keep it (it now says " + after.Describe() + ").", "");
                    c.Status = "Changed"; c.StatusTone = "Good"; c.Done = true; Good++;
                    Log.Add(HistoryKind + " " + c.Server + " " + c.ItemId + " (" + c.Title + "): " + c.Action);
                } catch (Exception e) {
                    c.Status = "Failed: " + e.Message; c.StatusTone = "Bad"; Bad++;
                    ServerException se = e as ServerException;
                    Log.Add("Failed " + c.Server + " " + c.ItemId + " (" + c.Title + "): " + e.Message + (se != null && se.Detail != "" ? " [" + se.Detail + "]" : ""));
                }
                Done++;
            }
            WriteHistory(true);
            if (UndoOf != "" && File.Exists(UndoOf)) {
                IDictionary<string, object> old = Json.Parse(File.ReadAllText(UndoOf, Encoding.UTF8)) as IDictionary<string, object>;
                if (old != null) { old["Undone"] = true; File.WriteAllText(UndoOf, Json.Write(old), new UTF8Encoding(false)); }
            }
            Status = "Done";
        }
    }
}
'@
if (-not ('Wss.Entry' -as [type])) { Add-Type -TypeDefinition $script:EngineSource -ReferencedAssemblies System.Web.Extensions, System.Security }
[Wss.Client]::AppName = $script:AppName; [Wss.Client]::AppId = $script:AppId; [Wss.Client]::AppVersion = $script:AppVersion
[Wss.Client]::TestMode = $script:TestMode
[Wss.Client]::ReadOnly = [bool]$env:WSS_READONLY   # a safety switch: nothing is ever written

# ---------------------------------------------------------------------------
#  Small helpers and settings
# ---------------------------------------------------------------------------
$script:Dot = [string][char]0x00B7

function Write-AppLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8 }
    catch { Write-Verbose "Couldn't write the log: $($_.Exception.Message)" }
}

function Get-Plural([int]$Count, [string]$One, [string]$Many) { return [Wss.Text]::Plural($Count, $One, $Many) }

$script:Servers = @(
    @{ Name = 'Plex'; Hint = 'such as http://192.168.1.10:32400'; SecretName = 'token'; SecretLabel = 'Plex token' }
    @{ Name = 'Emby'; Hint = 'such as http://192.168.1.10:8096'; SecretName = 'API key'; SecretLabel = 'API key' }
    @{ Name = 'Jellyfin'; Hint = 'such as http://192.168.1.10:8096'; SecretName = 'API key'; SecretLabel = 'API key' }
)
$script:Rules = [ordered]@{ recent = 'Most recently played wins'; anywhere = 'Watched anywhere counts as watched'; master = 'Use one server as the master' }

function New-ServerSetting { return [ordered]@{ On = $false; Url = ''; Secret = ''; UserId = ''; UserName = ''; Libraries = @(); Version = '' } }

function Get-AppSetting {
    <# Settings from settings.json in the data folder, with the defaults for anything unset. #>
    $s = [ordered]@{
        Look          = 'System'    # Light, Dark or System (the same as Windows)
        Rule          = 'recent'    # recent, anywhere or master
        Master        = 'Plex'
        CopyPositions = $true       # copy part-watched resume points too
        AllowUnwatch  = $false      # never mark anything not watched unless this is on
        AutoTask      = $false      # the daily scheduled task
        AutoTime      = '04:00'
        LastSync      = ''
        Plex          = New-ServerSetting
        Emby          = New-ServerSetting
        Jellyfin      = New-ServerSetting
        Window        = ''          # where the window was last: left,top,width,height,maximised
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $j = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if (-not $s.Contains($p.Name)) { continue }
                if ($p.Name -in 'CopyPositions', 'AllowUnwatch', 'AutoTask') { $s[$p.Name] = [bool]$p.Value; continue }
                if ($p.Name -in 'Plex', 'Emby', 'Jellyfin') {
                    $srv = New-ServerSetting
                    foreach ($q in $p.Value.PSObject.Properties) {
                        if (-not $srv.Contains($q.Name)) { continue }
                        if ($q.Name -eq 'On') { $srv.On = [bool]$q.Value }
                        elseif ($q.Name -eq 'Libraries') { $srv.Libraries = @($q.Value | Where-Object { $_ } | ForEach-Object { [ordered]@{ Id = [string]$_.Id; Name = [string]$_.Name; Kind = [string]$_.Kind; On = [bool]$_.On } }) }
                        else { $srv[$q.Name] = [string]$q.Value }
                    }
                    $s[$p.Name] = $srv
                    continue
                }
                $s[$p.Name] = [string]$p.Value
            }
        } catch { Write-AppLog "settings.json couldn't be read: $($_.Exception.Message)" }
    }
    if (-not $script:Rules.Contains($s.Rule)) { $s.Rule = 'recent' }
    if ($s.Master -notin 'Plex', 'Emby', 'Jellyfin') { $s.Master = 'Plex' }
    if ($s.AutoTime -notmatch '^\d{2}:\d{2}$') { $s.AutoTime = '04:00' }
    return $s
}

function Save-AppSetting {
    try { ConvertTo-Json -InputObject ([pscustomobject]$script:Settings) -Depth 6 | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8 }
    catch { Write-AppLog "settings.json couldn't be saved: $($_.Exception.Message)" }
}

$script:Settings = Get-AppSetting
if ($script:DemoMode) {
    # Three pretend servers, all switched on, with both pretend libraries.
    foreach ($n in 'Plex', 'Emby', 'Jellyfin') {
        $script:Settings[$n].On = $true; $script:Settings[$n].Url = "demo://$($n.ToLowerInvariant())"
        $script:Settings[$n].UserId = $(if ($n -eq 'Plex') { '' } else { 'demo-user' }); $script:Settings[$n].UserName = $(if ($n -eq 'Plex') { '' } else { 'Demo' })
        $script:Settings[$n].Libraries = @([ordered]@{ Id = 'films'; Name = 'Films'; Kind = 'Films'; On = $true }, [ordered]@{ Id = 'tv'; Name = 'TV'; Kind = 'TV'; On = $true })
    }
    [Wss.DemoClient]::Reset()
    Save-AppSetting
}

function Get-ServerSecret([string]$Name) { return [Wss.Secret]::Unprotect($script:Settings[$Name].Secret) }

function New-Client {
    <# A client for one server, from the settings (or the given boxes, for Test). #>
    param([Parameter(Mandatory)][string]$Name, [string]$Url, [string]$Secret, [string]$UserId, [switch]$FromBoxes)
    $cfg = $script:Settings[$Name]
    if (-not $FromBoxes) { $Url = $cfg.Url; $Secret = Get-ServerSecret $Name; $UserId = $cfg.UserId }
    $c = if ($script:DemoMode) { New-Object Wss.DemoClient $Name } elseif ($Name -eq 'Plex') { New-Object Wss.PlexClient } else { New-Object Wss.EmbyClient ($Name -eq 'Jellyfin') }
    $c.Url = [string]$Url; $c.Secret = [string]$Secret; $c.UserId = [string]$UserId
    foreach ($l in @($cfg.Libraries)) { if ($l.On) { $c.Libraries.Add([string]$l.Id) } }
    return $c
}

function Get-UsedServers { return @($script:Servers | Where-Object { $script:Settings[$_.Name].On } | ForEach-Object { $_.Name }) }

function Write-JobLog($Job) {
    foreach ($line in @($Job.Log)) { Write-AppLog $line }
    $Job.Log.Clear()
}

function New-HistoryPath {
    $name = (Get-Date).ToString('yyyy-MM-dd HH-mm-ss')
    $p = Join-Path $script:HistoryDir "$name.json"
    $k = 1
    while (Test-Path -LiteralPath $p) { $k++; $p = Join-Path $script:HistoryDir "$name ($k).json" }
    return $p
}

function Get-LastSync {
    <# The newest sync's before-snapshot that hasn't been undone, or $null. #>
    foreach ($f in @(Get-ChildItem -LiteralPath $script:HistoryDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        try {
            $h = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($h.Kind -eq 'undo') { continue }
            if ($h.Undone) { return $null }
            if (@($h.Changes | Where-Object { $_.Done }).Count) { return @{ Path = $f.FullName; Data = $h } }
        } catch { Write-AppLog "Couldn't read the snapshot $($f.Name): $($_.Exception.Message)" }
    }
    return $null
}

function ConvertTo-UtcDate([string]$Text) {
    if (-not $Text) { return $null }
    try { return [datetime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal') }
    catch { Write-AppLog "Not a date: $Text"; return $null }
}

# ---------------------------------------------------------------------------
#  The daily sync: a scheduled task (only when you turn it on) that runs this
#  script with -AutoSync. It never runs when the app starts. Tests write a
#  pretend task instead.
# ---------------------------------------------------------------------------
function Get-TaskCommand {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    return @{ Exe = (Join-Path $env:SystemRoot 'System32\conhost.exe'); Args = "--headless `"$ps`" -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -AutoSync" }
}

function Test-AutoTask {
    if ($script:TestMode -or $script:DemoMode) { return (Test-Path -LiteralPath (Join-Path $script:DataDir 'pretend-task.txt')) }
    return [bool](Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue)
}

function Set-AutoTask([bool]$On, [string]$At) {
    $cmd = Get-TaskCommand
    if ($script:TestMode -or $script:DemoMode) {
        $f = Join-Path $script:DataDir 'pretend-task.txt'
        if ($On) { Set-Content -LiteralPath $f -Value "$At  $($cmd.Exe) $($cmd.Args)" -Encoding UTF8 } else { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue }
        return
    }
    if ($On) {
        $action = New-ScheduledTaskAction -Execute $cmd.Exe -Argument $cmd.Args
        $trigger = New-ScheduledTaskTrigger -Daily -At $At
        $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
        Register-ScheduledTask -TaskName $script:TaskName -Action $action -Trigger $trigger -Settings $set -Description 'Watched Status Sync: syncs watched and part-watched status between your Plex, Emby and Jellyfin servers once a day, with the rule chosen in the app.' -Force | Out-Null
        Write-AppLog "Scheduled task made: $script:TaskName at $At"
    } else {
        Unregister-ScheduledTask -TaskName $script:TaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-AppLog "Scheduled task taken away: $script:TaskName"
    }
}

function Update-AutoTaskPath {
    <# A new version runs from a new folder: point the task there (it's yours already, so this doesn't ask). #>
    if ($script:TestMode -or $script:DemoMode -or -not $script:Settings.AutoTask) { return }
    try {
        $t = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
        if ($t -and @($t.Actions)[0].Arguments -ne (Get-TaskCommand).Args) { Set-AutoTask $true $script:Settings.AutoTime }
    } catch { Write-AppLog "Couldn't check the scheduled task: $($_.Exception.Message)" }
}

function Invoke-AutoSync {
    <# The daily task: read, plan with the saved rule, change everything planned, keep the snapshot. #>
    $used = Get-UsedServers
    if ($used.Count -lt 2) { Write-AppLog "AutoSync: fewer than two servers are used; nothing to do."; return }
    $job = New-Object Wss.Job
    foreach ($n in $used) { $job.Clients.Add((New-Client $n)) }
    $job.Run()
    Write-JobLog $job
    if ($job.Failed.Count) { Write-AppLog "AutoSync: stopped, couldn't read $($job.Errors -join '; ')"; return }
    $changes = [Wss.Planner]::Plan($job.Entries, [string[]]$used, $script:Settings.Rule, $script:Settings.Master, $script:Settings.CopyPositions, $script:Settings.AllowUnwatch)
    if (-not $changes.Count) { Write-AppLog 'AutoSync: everything already matches.'; return }
    $apply = New-Object Wss.Job
    $apply.Mode = 'apply'; $apply.Rule = $script:Settings.Rule; $apply.HistoryPath = New-HistoryPath
    foreach ($c in $job.Clients) { $apply.Clients.Add($c) }
    foreach ($c in $changes) { $apply.Changes.Add($c) }
    $apply.Run()
    Write-JobLog $apply
    $script:Settings.LastSync = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    Save-AppSetting
    Write-AppLog "AutoSync: $($apply.Good) changed, $($apply.Bad) failed. Snapshot: $($apply.HistoryPath)"
}

if ($AutoSync) {
    try { Invoke-AutoSync } catch { Write-AppLog "AutoSync error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)" }
    return
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

function Get-AssetImage {
    <# A frozen image for a WPF Image or window Icon, or $null if the asset is missing. #>
    param([string]$Name)
    $path = Join-Path $script:AssetsDir $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if ($Name -like '*.ico') { return [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))), 'None', 'OnLoad') }   # every size of the .ico, so the taskbar and title bar get a sharp, full-size icon
    $img = New-Object Windows.Media.Imaging.BitmapImage
    $img.BeginInit()
    $img.StreamSource = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))
    $img.CacheOption = 'OnLoad'
    $img.EndInit(); $img.Freeze()
    return $img
}

# ---------------------------------------------------------------------------
#  Look: Light, Dark or System (follow Windows, the default), used from the next start.
#  The colour is $script:AccentColour at the top; there is no colour setting.
# ---------------------------------------------------------------------------
function Test-DarkLook {
    switch ($script:Settings.Look) {
        'Dark' { return $true }
        'Light' { return $false }
        default {
            try { return ([int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) }
            catch { return $false }   # no Windows look setting to read: use the light look
        }
    }
}
$script:Dark = Test-DarkLook
if ($env:WSS_LOOK -eq 'Dark') { $script:Dark = $true } elseif ($env:WSS_LOOK -eq 'Light') { $script:Dark = $false }   # only for tests and screenshots
function Get-Mix([string]$A, [string]$B, [double]$Part) {
    <# Colour A mixed with colour B: Part 0 is all B, 1 is all A. #>
    $ca = [Windows.Media.ColorConverter]::ConvertFromString($A); $cb = [Windows.Media.ColorConverter]::ConvertFromString($B)
    $m = { param($x, $y) [byte][Math]::Round($x * $Part + $y * (1 - $Part)) }
    return '#{0:X2}{1:X2}{2:X2}' -f (& $m $ca.R $cb.R), (& $m $ca.G $cb.G), (& $m $ca.B $cb.B)
}
$tint = if ($script:Dark) {
    @{ Accent = '#5FD1A5'; Select = (Get-Mix $script:AccentColour '#0E1412' 0.42); Hover = (Get-Mix $script:AccentColour '#0E1412' 0.16); Band = (Get-Mix $script:AccentColour '#0E1412' 0.08) }
} else {
    @{ Accent = $script:FillColour; Select = (Get-Mix $script:AccentColour '#FFFFFF' 0.22); Hover = (Get-Mix $script:AccentColour '#FFFFFF' 0.08); Band = (Get-Mix $script:AccentColour '#FFFFFF' 0.05) }
}
$script:Palette = if ($script:Dark) {
    @{ Page = '#0E1412'; Card = '#16201C'; Line = '#2C3A34'; ScrollThumb = '#2C3A34'; Ink = '#ECF3EF'; Soft = '#B4C4BC'; AccentInk = '#FFFFFF'
       Field = '#0B110F'; Good = '#5CC79A'; Warn = '#E8B04E'; Bad = '#F07178'; Ring = '#7F928A' }
} else {
    @{ Page = '#EEF4F1'; Card = '#FFFFFF'; Line = '#D3E2DB'; ScrollThumb = '#7F8C86'; Ink = '#0F1A16'; Soft = '#4A5953'; AccentInk = '#FFFFFF'
       Field = '#FFFFFF'; Good = '#1F7A4D'; Warn = '#9A5B00'; Bad = '#B3261E'; Ring = '#8A9A93' }
}
foreach ($k in $tint.Keys) { $script:Palette[$k] = $tint[$k] }
$script:Palette['Fill'] = $script:FillColour   # buttons, ticks and bars: white text on it stays readable in both looks
$script:BrushConv = New-Object Windows.Media.BrushConverter
function Get-Brush([string]$Key) { return $script:BrushConv.ConvertFromString($script:Palette[$Key]) }

function Set-TitleBar([Windows.Window]$Window) {
    <# A dark title bar in the dark look (Windows 10 20H1 and later; older Windows ignores it). #>
    if (-not $script:Dark) { return }
    try {
        if (-not ('WssDwm' -as [type])) { Add-Type -Namespace '' -Name 'WssDwm' -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper $Window).EnsureHandle()
        $on = 1; [void][WssDwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)
    } catch { Write-Verbose 'no dark title bar' }
}

function Expand-Xaml([string]$Xaml) {
    <# Puts the look's colours into a window's XAML ({Page}, {Ink} ...) and the shared styles in place of STYLES. #>
    $Xaml = $Xaml.Replace('STYLES', $script:Styles)
    foreach ($k in $script:Palette.Keys) { $Xaml = $Xaml.Replace("{$k}", $script:Palette[$k]) }
    return $Xaml
}

function New-XamlWindow {
    param([Parameter(Mandatory)][string]$Xaml, [Windows.Window]$Owner)
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](Expand-Xaml $Xaml))))
    if ($Owner) { $w.Owner = $Owner; $w.Icon = $Owner.Icon }
    elseif ($script:AppIcon) { $w.Icon = $script:AppIcon }
    $w.Add_SourceInitialized({ Set-TitleBar $this })
    return $w
}
$script:AppIcon = Get-AssetImage 'Watched-Status-Sync.ico'

# Shared styles: rounded buttons, slim scroll bars (as the Home Launcher's), text boxes, tick boxes,
# round choice buttons, drop-downs, list rows, menus and progress bars.
$script:Styles = @'
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Padding" Value="14,6"/><Setter Property="Margin" Value="0,0,8,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Select}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{Fill}"/><Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="BorderBrush" Value="{Fill}"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderThickness="0" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Opacity" Value="0.7"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Small" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="10,4"/><Setter Property="Margin" Value="0,0,6,0"/><Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="TabOff" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Padding" Value="16,7"/><Setter Property="Background" Value="Transparent"/><Setter Property="BorderBrush" Value="Transparent"/>
    </Style>
    <Style x:Key="BuThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border x:Name="T" CornerRadius="4" Background="{ScrollThumb}"/>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="{Soft}"/></Trigger>
          <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/><Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Vertical">
          <Setter Property="Width" Value="12"/><Setter Property="MinWidth" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Width="6" HorizontalAlignment="Center" Margin="0,3">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Width" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="12"/><Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" Height="6" VerticalAlignment="Center" Margin="3,0">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Height" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="6"/><Setter Property="Minimum" Value="0"/><Setter Property="Maximum" Value="100"/><Setter Property="Foreground" Value="{Fill}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid>
          <Border x:Name="PART_Track" CornerRadius="3" Background="{Line}"/>
          <Border x:Name="PART_Indicator" CornerRadius="3" Background="{TemplateBinding Foreground}" HorizontalAlignment="Left"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="PasswordBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="PasswordBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBox"><Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="Transparent"/><Setter Property="BorderThickness" Value="0"/></Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Padding" Value="0"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,6" CornerRadius="6" Margin="0,0,0,1"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="RadioButton">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,8,0,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Ring" Width="18" Height="18" CornerRadius="9" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" VerticalAlignment="Center">
            <Ellipse x:Name="Dot" Width="8" Height="8" Fill="{AccentInk}" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Ring" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Ring" Property="Background" Value="{Fill}"/><Setter TargetName="Ring" Property="BorderBrush" Value="{Fill}"/>
            <Setter TargetName="Dot" Property="Visibility" Value="Visible"/>
          </Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <StackPanel Orientation="Horizontal" Background="Transparent">
          <Border x:Name="Box" Width="18" Height="18" CornerRadius="4" Background="{Field}" BorderBrush="{Ring}" BorderThickness="1" VerticalAlignment="Center">
            <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="{AccentInk}" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="8,0,0,0" VerticalAlignment="Center" TextElement.Foreground="{TemplateBinding Foreground}"/>
        </StackPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{Fill}"/><Setter TargetName="Box" Property="BorderBrush" Value="{Fill}"/>
            <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="ComboToggle" TargetType="ToggleButton">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Border x:Name="B" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6">
          <TextBlock Text="&#xE70D;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Height" Value="34"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Style="{StaticResource ComboToggle}" Focusable="False" ClickMode="Press"
                        IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"/>
          <ContentPresenter Content="{TemplateBinding SelectionBoxItem}" Margin="11,0,32,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
            <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,4,0,0"
                    MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
              <ScrollViewer MaxHeight="360" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
      <Style.Triggers><Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger></Style.Triggers>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="4"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="8"/>
    </Style>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontSize" Value="13"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{Accent}"/><Setter Property="Margin" Value="0,18,0,6"/>
    </Style>
    <Style x:Key="Head" TargetType="TextBlock">
      <Setter Property="FontSize" Value="12.5"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{Soft}"/><Setter Property="VerticalAlignment" Value="Center"/>
    </Style>
    <Style x:Key="IconText" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/><Setter Property="FontSize" Value="13"/><Setter Property="VerticalAlignment" Value="Center"/><Setter Property="Margin" Value="0,1,8,0"/>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="{Card}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
    </Style>
'@

#region MESSAGES
# ---------------------------------------------------------------------------
#  Messages and questions in the app's own look (not Windows' grey MessageBox)
# ---------------------------------------------------------------------------
$script:MessageXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="640" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22,18,22,16">
    <ScrollViewer MaxHeight="520" VerticalScrollBarVisibility="Auto"><TextBlock x:Name="MsgText" TextWrapping="Wrap" LineHeight="21"/></ScrollViewer>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="MsgYes" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
      <Button x:Name="MsgNo" MinWidth="84" Margin="0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

function Show-AppMessage {
    <# A message, or a question (with -NoText: $true for the first button). #>
    param([Parameter(Mandatory)][string]$Text, [string]$Title = $script:AppName, [string]$YesText = 'OK', [string]$NoText, [Windows.Window]$Owner = $script:Window)
    if ($script:TestMode -and $env:WSS_AUTO_ANSWER) { Write-AppLog "TEST message answered '$($env:WSS_AUTO_ANSWER)': $Text"; return ($env:WSS_AUTO_ANSWER -eq 'yes') }   # tests only
    $w = New-XamlWindow $script:MessageXaml $Owner
    if (-not $Owner) { $w.WindowStartupLocation = 'CenterScreen' }
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText
    if ($NoText) { $no.Content = $NoText } else { $no.Visibility = 'Collapsed'; $yes.Margin = '0'; $yes.IsCancel = $true }
    $script:MsgChoice = 'no'
    $yes.Add_Click({ $script:MsgChoice = 'yes'; [Windows.Window]::GetWindow($this).Close() })
    $no.Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
    return ($script:MsgChoice -eq 'yes')
}
#endregion MESSAGES

#region ABOUT-BOX
# ---------------------------------------------------------------------------
#  About box (house style): logo, name, version, the one-line description,
#  the copyright and MIT licence, the repo link and where settings live.
# ---------------------------------------------------------------------------
$script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="24" MaxWidth="640">
    <StackPanel Orientation="Horizontal">
      <Image x:Name="AboutLogo" Width="64" Height="64" Margin="0,0,16,0" RenderOptions.BitmapScalingMode="HighQuality"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="AboutName" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
        <TextBlock x:Name="AboutVersion" Foreground="{Soft}"/>
      </StackPanel>
    </StackPanel>
    <TextBlock x:Name="AboutDescription" TextWrapping="Wrap" Margin="0,14,0,0"/>
    <TextBlock x:Name="AboutWhat" TextWrapping="Wrap" Margin="0,10,0,0"/>
    <TextBlock x:Name="AboutData" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="{Soft}"/>
    <TextBlock Margin="0,10,0,0"><Hyperlink x:Name="AboutRepo" Foreground="{Accent}"><Run x:Name="AboutRepoText"/></Hyperlink></TextBlock>
    <TextBlock x:Name="AboutCopyright" Margin="0,4,0,0" Foreground="{Soft}"/>
    <Button x:Name="AboutClose" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,16,0,0" IsDefault="True" IsCancel="True"/>
  </StackPanel>
</Window>
'@

function Show-About {
    param([Windows.Window]$Owner)
    $w = New-XamlWindow $script:AboutXaml $Owner
    $w.Title = "About $script:AppName"
    $w.FindName('AboutLogo').Source       = Get-AssetImage 'Watched-Status-Sync.png'
    $w.FindName('AboutName').Text         = $script:AppName
    $w.FindName('AboutVersion').Text      = "Version $script:AppVersion"
    $w.FindName('AboutDescription').Text  = "$script:Description."
    $w.FindName('AboutWhat').Text         = 'Reads your films and episodes from two or three of Plex, Emby and Jellyfin, matches them up and shows what you have watched on each, and where you stopped. Under the rule you choose it lists exactly what would change on which server; only the rows you tick are changed, a snapshot is saved first, and Undo last sync puts them back. Nothing is ever marked not watched unless you allow it.'
    $w.FindName('AboutData').Text         = "Your settings (the Plex token and the Emby and Jellyfin keys are encrypted for your Windows account) and the before-snapshot of each sync: $script:DataDir`nNothing is sent anywhere except to the servers you set up, and nothing on a server changes until you click Sync ticked (or the daily task you turned on runs)."
    $w.FindName('AboutRepoText').Text     = $script:RepoUrl
    $w.FindName('AboutRepo').NavigateUri  = [Uri]$script:RepoUrl
    $w.FindName('AboutRepo').Add_RequestNavigate({ param($s, $e) $e.Handled = $true; Invoke-Safely { Start-Process $e.Uri.AbsoluteUri } })
    $w.FindName('AboutCopyright').Text    = "$script:Copyright  $script:Dot  MIT licence"
    $w.FindName('AboutClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}
#endregion ABOUT-BOX

# ---------------------------------------------------------------------------
#  Help
# ---------------------------------------------------------------------------
$script:HelpText = @'
=== Getting started
## What it does
Watched Status Sync keeps what you've watched the same on your Plex, Emby and Jellyfin servers: which films and episodes are watched, and where you stopped in the ones you're part-way through (the resume point).
Nothing changes on a server until you tick the changes you want and click Sync ticked.
## First time
1. Click Settings. Tick "Use this server" for two or three of Plex, Emby and Jellyfin, and fill in each one's address and token or API key (the Plex, Emby and Jellyfin pages of this Help say where to find them).
2. Click Test beside each server. It shows the server's name and version, and fills in the users and libraries.
3. For Emby and Jellyfin, pick your user. Untick any libraries you don't want (such as home videos).
4. Click Save, then Close. The servers are read.
5. Look at the Films and Episodes pages to see your status on each server, then go to Differences.
6. Check the rule (who wins), untick anything you don't want changed, and click Sync ticked.
## Try it without a server
Start the app with -Demo (from the folder: powershell -File Watched-Status-Sync.ps1 -Demo) to see three pretend servers with made-up titles. Nothing real is touched, and its settings are thrown away.

=== The lists
## Films and Episodes
- Each row is a film or an episode, matched across your servers. Episodes are grouped by show.
- There's a column for each server you use:
- A filled circle with a tick: watched, with the date it was last played.
- A bar and a time: part-watched, stopped at that time.
- An empty circle: not watched.
- A dash: not on that server (or not in the libraries you picked).
- Hover over a column to see the details, such as "stopped at 0:41:17 of 1:32:00".
## Finding things
- Search finds titles and shows by name. Clear (or Esc) empties the box. Ctrl+F goes to the box.
- Show: All, Different (the servers don't agree) or On one server only (couldn't be matched with another server).
- The buttons along the top, Films, Episodes and Differences, change the page. Each shows how many there are.
## How titles are matched
- Films: by their IMDb id, then their TMDb id, then the title and year.
- Episodes: by the show's TVDb, TMDb or IMDb id with the season and episode number, then the show's title with SxxEyy.
- Capital letters, accents, punctuation and a leading "The" don't matter.
- The line under the buttons says how many couldn't be matched. A film with a different year on each server, or a library that has no ids (such as a Plex library with no agent), may not match: give it the same title and year on each server.
## Read servers
Read servers (F5) reads every server again. Reading happens in the background; Cancel stops it.

=== Who wins
## The rule
On the Differences page, "Who wins" decides what each title should be everywhere:
- Most recently played wins (the usual): the server where you played it last is copied to the others.
- Watched anywhere counts as watched: watched on any server means watched on all of them. It never marks anything not watched.
- Use one server as the master: everything is copied from the server you pick beside it. Titles that aren't on the master are left alone.
## Part-watched
- Copy part-watched positions too: where you stopped is copied as well, so you can carry on from the same place on any server. Untick it to copy only watched.
- Resume points within 30 seconds of each other count as the same.
## Never un-watching by mistake
- Nothing is ever marked not watched (and no resume point is cleared) unless the rule says so and "Allow un-watching" is ticked. It's off until you tick it.
- With "Watched anywhere counts as watched", nothing is ever un-watched.

=== Syncing
## Differences
- Differences lists exactly what would change, one row for each title on each server: the change (such as Mark watched, or Set the resume point to 0:42:10), and underneath, what it is now and which server it comes from.
- Untick any row you don't want. Select all ticks every row shown; Unselect all unticks them.
- Changing the rule or the tick boxes above the list works the list out again straight away.
## Sync ticked
1. Click Sync ticked and say yes.
2. First, each ticked title is read again, and how it is now is saved as a snapshot (see Undo).
3. Then each change is made and read back to check the server kept it.
4. Each row says Changed, or Failed with the reason. The summary says how many changed and how many failed.
- Cancel (in the bottom bar) stops after the change it's making.
- Afterwards, the servers are read again so the lists are up to date.
## Not working?
- A row says "said no": the token or API key isn't right, or the key's user can't change that user's status. Make a new key and Test it.
- A row says "didn't answer within 15 seconds": the server is off or busy. Try again.
- A row says "didn't keep it": the server took the change but reads back something else. Some servers mark a film watched when the resume point is near the end.

=== Undo
## Undo last sync
1. Click Undo last sync.
2. Say yes. Every title the last sync changed is put back the way the snapshot says it was, including un-watching what the sync marked watched.
- Undo works for the last sync that hasn't been undone, from the app or the daily task.
- The snapshots are kept in the history folder (About shows where): one file for each sync, named by the date and time.

=== Plex
## Set it up
1. Settings > Plex > tick "Use this server".
2. Address: Plex's address and port, such as http://192.168.1.10:32400 (or http://localhost:32400 if Plex is on this PC).
3. Plex token: click "How do I find my Plex token?" for Plex's own steps. In short: in Plex Web, open any film > ... > Get Info > View XML, and copy the part after X-Plex-Token= in the address bar.
4. Click Test. When it's right it says "Found <your server> (Plex <version>)" and lists your film and TV libraries.
5. Untick any libraries you don't want, and click Save.
## Good to know
- The status is that of the Plex account the token belongs to (usually the server's owner). Other Plex Home users aren't changed.
- Marking watched in Plex sets the date to now (Plex doesn't take a date).
- A Plex library with no agent (Other Videos, "Personal Media") has no IMDb or TMDb ids, so its films match by title and year only.

=== Emby
## Set it up
1. Settings > Emby > tick "Use this server".
2. Address: Emby's address and port, such as http://192.168.1.10:8096.
3. API key: in Emby, Settings > Advanced > API Keys > New API Key. Give it a name (such as Watched Status Sync) and copy the key.
4. Click Test. It shows "Found <your server> (Emby <version>)" and fills in the users and libraries.
5. Pick your user (whose watched status is synced), untick any libraries you don't want, and click Save.
## Good to know
- Watched is set with Emby's played items call, with the date it was played on the other server. Resume points are set with Emby's user data call; your favourites and ratings are kept as they are.

=== Jellyfin
## Set it up
1. Settings > Jellyfin > tick "Use this server".
2. Address: Jellyfin's address and port, such as http://192.168.1.10:8096.
3. API key: in Jellyfin, Dashboard > API Keys > + . Give it a name and copy the key.
4. Click Test. It shows "Found <your server> (Jellyfin <version>)", which calls it will use, and fills in the users and libraries.
5. Pick your user, untick any libraries you don't want, and click Save.
## Good to know
- Jellyfin 10.9 and later use the newer calls (UserItems and UserPlayedItems); older Jellyfin uses the Users/.../Items calls. Test says which.
- Your favourites and ratings are kept as they are.

=== Every day
## Sync by itself once a day
1. In Settings, tick "Sync by itself once a day" and pick a time.
2. Say yes when it asks. It makes a Windows scheduled task for your Windows account.
- It reads your servers, makes every change the rule (on the Differences page) gives, with the same tick boxes, and saves the snapshot, so Undo last sync works for it too.
- If a server can't be read, it changes nothing that day.
- It never runs when you start the app. What it did is written in the log (About shows where).
- Untick it to take the task away.

=== More
## Keyboard
- F1: this Help
- F5: read the servers again
- Ctrl+F: the search box. Esc in a box: clear it.
## Settings
- Each server: Use this server, the address and token or key (each with Clear), the user (Emby and Jellyfin), Test, the libraries and Setup help (opens that server's Help page).
- The look: Light, Dark or the same as Windows (used from the next start).
- Save keeps Settings open; Close shuts it. The servers are read again when it closes, if they changed.
## Where things are kept
- Your settings: %APPDATA%\Watched Status Sync\settings.json. The Plex token and the Emby and Jellyfin keys are kept encrypted for your Windows account.
- The snapshots: %APPDATA%\Watched Status Sync\history.
- About shows the full paths, and has Close.
'@

function Show-Help {
    <# Help, one page per topic (buttons along the top). -Topic opens a page, such as Plex. #>
    param([string]$Topic = 'Getting started', $Owner = $script:Window)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1100" Height="880" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14.5" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="24,18,24,16">
    <WrapPanel x:Name="HelpTabs" DockPanel.Dock="Top" Margin="0,0,0,14"/>
    <Button x:Name="HelpClose" DockPanel.Dock="Bottom" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,14,0,0" IsCancel="True" IsDefault="True"/>
    <Border BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="0,10,0,0">
      <ScrollViewer x:Name="HelpScroll" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="HelpHost" Margin="0,0,14,0" MaxWidth="880" HorizontalAlignment="Left"/></ScrollViewer>
    </Border>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow $x $Owner
    $w.Title = "$script:AppName Help"
    $pages = [ordered]@{}
    $name = ''
    foreach ($line in ($script:HelpText -split "`r?`n")) {
        if ($line -match '^=== (.+)$') { $name = $Matches[1]; $pages[$name] = New-Object System.Collections.Generic.List[string]; continue }
        if ($name) { $pages[$name].Add($line) }
    }
    $state = @{ Window = $w; Pages = $pages; Host = $w.FindName('HelpHost'); Scroll = $w.FindName('HelpScroll'); Tabs = $w.FindName('HelpTabs'); Buttons = @{} }
    $state.Show = {
        param($st, [string]$Page)
        $hostPanel = $st.Host
        $hostPanel.Children.Clear()
        foreach ($k in $st.Buttons.Keys) {
            $b = $st.Buttons[$k]
            if ($k -eq $Page) { $b.Style = $st.Window.FindResource('Accent') } else { $b.ClearValue([Windows.FrameworkElement]::StyleProperty) }
        }
        $title = New-Object Windows.Controls.TextBlock
        $title.Text = $Page; $title.FontSize = 22; $title.FontWeight = 'SemiBold'; $title.Margin = '0,0,0,4'
        [void]$hostPanel.Children.Add($title)
        foreach ($line in $st.Pages[$Page]) {
            if (-not $line.Trim()) { continue }
            $tb = New-Object Windows.Controls.TextBlock
            $tb.TextWrapping = 'Wrap'; $tb.LineHeight = 22
            if ($line -match '^## (.+)$') {
                $tb.Text = $Matches[1]; $tb.FontWeight = 'SemiBold'; $tb.FontSize = 16; $tb.Foreground = Get-Brush 'Accent'; $tb.Margin = '0,16,0,6'
                [void]$hostPanel.Children.Add($tb); continue
            }
            $mark = ''
            if ($line -match '^(\d+)\. (.+)$') { $mark = "$($Matches[1])."; $line = $Matches[2] }
            elseif ($line -match '^- (.+)$') { $mark = [string][char]0x2022; $line = $Matches[1] }
            if ($mark) {
                $row = New-Object Windows.Controls.DockPanel
                $row.Margin = '6,2,0,4'
                $m = New-Object Windows.Controls.TextBlock
                $m.Text = $mark; $m.Width = 26; $m.Foreground = Get-Brush 'Accent'; $m.FontWeight = 'SemiBold'; $m.LineHeight = 22
                [Windows.Controls.DockPanel]::SetDock($m, 'Left')
                $tb.Text = $line
                [void]$row.Children.Add($m); [void]$row.Children.Add($tb)
                [void]$hostPanel.Children.Add($row); continue
            }
            $tb.Text = $line; $tb.Margin = '0,0,0,6'
            [void]$hostPanel.Children.Add($tb)
        }
        $st.Scroll.ScrollToTop()
    }
    foreach ($p in $pages.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $p; $b.Margin = '0,0,8,8'; $b.MinWidth = 90; $b.Tag = @{ St = $state; Page = $p }
        $b.Add_Click({ & $this.Tag.St.Show $this.Tag.St $this.Tag.Page })
        $state.Buttons[$p] = $b
        [void]$state.Tabs.Children.Add($b)
    }
    if (-not $pages.Contains($Topic)) { $Topic = @($pages.Keys)[0] }
    & $state.Show $state $Topic
    $w.FindName('HelpClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}

#region FORMS
# ---------------------------------------------------------------------------
#  Settings: each server (use it, address, token or key, user, Test,
#  libraries), the daily task and the look. Stays open after Save.
# ---------------------------------------------------------------------------
$script:ServerSectionXaml = @'
        <DockPanel><TextBlock DockPanel.Dock="Right" VerticalAlignment="Bottom" FontSize="12.5" Margin="0,0,0,4"><Hyperlink x:Name="HelpSRV" Foreground="{Accent}">Setup help</Hyperlink></TextBlock><TextBlock Text="SRV" Style="{StaticResource Section}"/></DockPanel>
        <CheckBox x:Name="ChkSRV" Content="Use this server" Margin="0,2,0,8"/>
        <Grid x:Name="GridSRV">
          <Grid.ColumnDefinitions><ColumnDefinition Width="150"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <Grid.RowDefinitions><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/><RowDefinition/></Grid.RowDefinitions>
          <TextBlock Text="Address" VerticalAlignment="Center"/>
          <Grid Grid.Column="1" Margin="0,4">
            <TextBox x:Name="TxtUrlSRV" Height="34"/>
            <TextBlock x:Name="HintUrlSRV" Foreground="{Soft}" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          </Grid>
          <Button x:Name="ClrUrlSRV" Grid.Column="2" Content="Clear" Style="{StaticResource Small}" Margin="8,4,0,4"/>
          <TextBlock x:Name="LblKeySRV" Grid.Row="1" VerticalAlignment="Center"/>
          <PasswordBox x:Name="PwdSRV" Grid.Row="1" Grid.Column="1" Height="34" Margin="0,4"/>
          <Button x:Name="ClrKeySRV" Grid.Row="1" Grid.Column="2" Content="Clear" Style="{StaticResource Small}" Margin="8,4,0,4"/>
          <TextBlock Grid.Row="2" Grid.Column="1" Margin="0,0,0,6" FontSize="12.5"><Hyperlink x:Name="LnkSRV" Foreground="{Accent}"><Run x:Name="LnkTextSRV"/></Hyperlink></TextBlock>
          <TextBlock x:Name="LblUserSRV" Grid.Row="3" Text="User" VerticalAlignment="Center"/>
          <ComboBox x:Name="CmbUserSRV" Grid.Row="3" Grid.Column="1" Margin="0,4"/>
          <DockPanel Grid.Row="4" Grid.Column="1" Grid.ColumnSpan="2" Margin="0,6,0,0">
            <Button x:Name="BtnTestSRV" DockPanel.Dock="Left" Content="Test" Style="{StaticResource Small}" VerticalAlignment="Top"/>
            <TextBlock x:Name="TxtTestSRV" FontSize="12.5" TextWrapping="Wrap" Margin="6,4,0,0"/>
          </DockPanel>
          <TextBlock Grid.Row="5" Text="Libraries" VerticalAlignment="Top" Margin="0,12,0,0"/>
          <StackPanel Grid.Row="5" Grid.Column="1" Grid.ColumnSpan="2" Margin="0,12,0,0">
            <WrapPanel x:Name="LibsSRV"/>
            <TextBlock x:Name="TxtLibsSRV" Foreground="{Soft}" FontSize="12.5" TextWrapping="Wrap"/>
          </StackPanel>
        </Grid>
'@

function Show-LibraryBoxes($c) {
    <# The library tick boxes for one server, from $c.Libs. #>
    $c.Libs.Children.Clear()
    foreach ($l in $c.LibList) {
        $cb = New-Object Windows.Controls.CheckBox
        $cb.Content = $(if ($l.Name -eq $l.Kind -or ($l.Kind -eq 'TV' -and $l.Name -match '\bTV\b')) { $l.Name } else { "$($l.Name)  ($($l.Kind))" }); $cb.IsChecked = [bool]$l.On; $cb.Margin = '0,4,22,4'; $cb.Tag = $l
        $cb.Add_Click({ $this.Tag.On = [bool]$this.IsChecked })
        [void]$c.Libs.Children.Add($cb)
    }
    $c.TxtLibs.Text = if ($c.LibList.Count) { '' } else { 'Click Test to list the libraries.' }
}

function Show-Settings {
    $sections = ($script:Servers | ForEach-Object { $script:ServerSectionXaml.Replace('SRV', $_.Name) }) -join "`n"
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="900" Height="900" MinWidth="760" MinHeight="600" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="22,14,22,16">
    <DockPanel DockPanel.Dock="Bottom" Margin="0,14,0,0">
      <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
        <Button x:Name="BtnSave" Content="Save" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
        <Button x:Name="BtnClose" Content="Close" MinWidth="84" Margin="0" IsCancel="True"/>
      </StackPanel>
      <TextBlock x:Name="TxtSaved" Foreground="{Good}" VerticalAlignment="Center" TextWrapping="Wrap"/>
    </DockPanel>
    <ScrollViewer VerticalScrollBarVisibility="Auto">
      <StackPanel Margin="0,0,10,0">
        <TextBlock TextWrapping="Wrap" Foreground="{Soft}" FontSize="12.5" Margin="0,4,0,0" Text="Use two or three servers. Test only reads; nothing on a server changes until you click Sync ticked on the Differences page."/>
SECTIONS
        <TextBlock Text="Every day" Style="{StaticResource Section}"/>
        <StackPanel Orientation="Horizontal">
          <CheckBox x:Name="ChkAuto" Content="Sync by itself once a day, at" VerticalAlignment="Center"/>
          <ComboBox x:Name="CmbAutoTime" Width="100" Margin="12,0,0,0"/>
        </StackPanel>
        <TextBlock Text="A Windows scheduled task, with the rule and tick boxes on the Differences page. It keeps a snapshot, so Undo last sync works for it. It never runs when the app starts." Foreground="{Soft}" FontSize="12.5" TextWrapping="Wrap" Margin="0,6,0,0"/>
        <TextBlock Text="Look" Style="{StaticResource Section}"/>
        <StackPanel Orientation="Horizontal">
          <RadioButton x:Name="RbSystem" Content="Same as Windows" GroupName="Look" Margin="0,8,24,0"/>
          <RadioButton x:Name="RbLight" Content="Light" GroupName="Look" Margin="0,8,24,0"/>
          <RadioButton x:Name="RbDark" Content="Dark" GroupName="Look"/>
        </StackPanel>
        <TextBlock Text="Used from the next start." Foreground="{Soft}" FontSize="12.5" Margin="0,6,0,0"/>
      </StackPanel>
    </ScrollViewer>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow ($x.Replace('SECTIONS', $sections)) $script:Window
    $w.Title = "Settings - $script:AppName"
    $f = @{ Window = $w; Dirty = $false }
    foreach ($n in 'RbSystem', 'RbLight', 'RbDark', 'BtnSave', 'BtnClose', 'TxtSaved', 'ChkAuto', 'CmbAutoTime') { $f[$n] = $w.FindName($n) }
    switch ($script:Settings.Look) { 'Light' { $f.RbLight.IsChecked = $true } 'Dark' { $f.RbDark.IsChecked = $true } default { $f.RbSystem.IsChecked = $true } }
    for ($h = 0; $h -lt 24; $h++) { foreach ($m in '00', '30') { [void]$f.CmbAutoTime.Items.Add(('{0:00}:{1}' -f $h, $m)) } }
    $f.CmbAutoTime.SelectedItem = $script:Settings.AutoTime
    if ($f.CmbAutoTime.SelectedIndex -lt 0) { $f.CmbAutoTime.SelectedItem = '04:00' }
    $f.ChkAuto.IsChecked = [bool]$script:Settings.AutoTask -and (Test-AutoTask)
    foreach ($srv in $script:Servers) {
        $n = $srv.Name
        $c = @{ Name = $n; Info = $srv }
        foreach ($p in 'Chk', 'Grid', 'TxtUrl', 'HintUrl', 'ClrUrl', 'LblKey', 'Pwd', 'ClrKey', 'Lnk', 'LnkText', 'LblUser', 'CmbUser', 'BtnTest', 'TxtTest', 'Libs', 'TxtLibs') { $c[$p] = $w.FindName("$p$n") }
        $cfg = $script:Settings[$n]
        $c.Chk.IsChecked = [bool]$cfg.On
        $c.TxtUrl.Text = $cfg.Url; $c.HintUrl.Text = $srv.Hint
        $c.LblKey.Text = $srv.SecretLabel
        $c.Pwd.Password = Get-ServerSecret $n
        $c.LnkText.Text = switch ($n) { 'Plex' { 'How do I find my Plex token?' } 'Jellyfin' { 'In Jellyfin: Dashboard > API Keys > +' } default { 'In Emby: Settings > Advanced > API Keys > New API Key' } }
        if ($n -eq 'Plex') {
            $c.Lnk.NavigateUri = [Uri]'https://support.plex.tv/articles/204059436-finding-an-authentication-token-x-plex-token/'
            $c.Lnk.Add_RequestNavigate({ param($s, $e) $e.Handled = $true; Invoke-Safely { Start-Process $e.Uri.AbsoluteUri } })
            $c.LblUser.Text = 'Account'
            $c.CmbUser.Visibility = 'Collapsed'
            $acct = New-Object Windows.Controls.TextBlock
            $acct.Text = "The token's own account (usually the server's owner)"; $acct.Foreground = Get-Brush 'Soft'; $acct.VerticalAlignment = 'Center'; $acct.Margin = '0,8'
            [Windows.Controls.Grid]::SetRow($acct, 3); [Windows.Controls.Grid]::SetColumn($acct, 1)
            [void]$c.Grid.Children.Add($acct)
        } else { $c.Lnk.IsEnabled = $false; $c.Lnk.Foreground = Get-Brush 'Soft' }
        if ($cfg.UserId) { $item = New-Object Windows.Controls.ComboBoxItem; $item.Content = $(if ($cfg.UserName) { $cfg.UserName } else { $cfg.UserId }); $item.Tag = $cfg.UserId; [void]$c.CmbUser.Items.Add($item); $c.CmbUser.SelectedIndex = 0 }
        $c.LibList = New-Object System.Collections.ArrayList
        foreach ($l in @($cfg.Libraries)) { [void]$c.LibList.Add([ordered]@{ Id = $l.Id; Name = $l.Name; Kind = $l.Kind; On = [bool]$l.On }) }
        Show-LibraryBoxes $c
        $help = $w.FindName("Help$n"); $help.Tag = $n
        $help.Add_Click({ Invoke-Safely { Show-Help -Topic $this.Tag -Owner ([Windows.Window]::GetWindow($this)) } })
        $f[$n] = $c
        $refresh = {
            param($c)
            $c.HintUrl.Visibility = if ($c.TxtUrl.Text) { 'Collapsed' } else { 'Visible' }
            $c.ClrUrl.IsEnabled = [bool]$c.TxtUrl.Text
            $c.ClrKey.IsEnabled = [bool]$c.Pwd.Password
            $c.Grid.IsEnabled = [bool]$c.Chk.IsChecked
        }
        $c.Refresh = $refresh
        & $refresh $c
        $c.TxtUrl.Tag = $c
        $c.TxtUrl.Add_TextChanged({ & $this.Tag.Refresh $this.Tag })
        $c.TxtUrl.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $s.Text) { $s.Clear(); $e.Handled = $true } })
        $c.Pwd.Tag = $c; $c.Pwd.Add_PasswordChanged({ & $this.Tag.Refresh $this.Tag })
        $c.Pwd.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $s.Password) { $s.Clear(); $e.Handled = $true } })
        $c.Chk.Tag = $c; $c.Chk.Add_Click({ & $this.Tag.Refresh $this.Tag })
        $c.ClrUrl.Tag = $c; $c.ClrUrl.Add_Click({ $this.Tag.TxtUrl.Clear(); [void]$this.Tag.TxtUrl.Focus() })
        $c.ClrKey.Tag = $c; $c.ClrKey.Add_Click({ $this.Tag.Pwd.Clear(); [void]$this.Tag.Pwd.Focus() })
        $c.BtnTest.Tag = $c
        $c.BtnTest.Add_Click({ Invoke-Safely { Test-SettingsServer $this.Tag } })
    }
    $f.BtnSave.Add_Click({ Invoke-Safely { Save-SettingsForm $f } })
    $f.BtnClose.Add_Click({ $w.Close() })
    $script:SetForm = $f
    if ($script:TestSettingsHook) { & $script:TestSettingsHook $w $f }   # tests only
    [void]$w.ShowDialog()
    return $f.Dirty
}

function Test-SettingsServer($c) {
    <# Test: reads the server's name, version, users and libraries. Changes nothing. #>
    $c.TxtTest.Text = 'Testing...'; $c.TxtTest.Foreground = Get-Brush 'Soft'
    $c.TxtTest.Dispatcher.Invoke([Action] {}, 'Render')
    try {
        if (-not $script:DemoMode) {
            if (-not $c.TxtUrl.Text.Trim()) { throw "Type $($c.Name)'s address first." }
            if (-not $c.Pwd.Password) { throw "Type the $($c.Info.SecretName) first." }
        }
        $uid = if ($c.CmbUser.SelectedItem) { [string]$c.CmbUser.SelectedItem.Tag } else { '' }
        $cl = New-Client $c.Name -Url $c.TxtUrl.Text.Trim() -Secret $c.Pwd.Password -UserId $uid -FromBoxes
        $t = $cl.Test()
        foreach ($line in $cl.Log) { Write-AppLog $line }
        $msg = "Found $($t.ServerName) ($($c.Name) $($t.Version))."
        if ($t.Account) { $msg += " Account: $($t.Account)." }
        if ($t.Note) { $msg += " $($t.Note)" }
        if ($c.Name -ne 'Plex') {
            $keep = $uid
            $c.CmbUser.Items.Clear()
            foreach ($u in $t.Users) {
                $item = New-Object Windows.Controls.ComboBoxItem
                $item.Content = $u.Name + $(if ($u.Admin) { '  (administrator)' } else { '' }); $item.Tag = $u.Id
                [void]$c.CmbUser.Items.Add($item)
                if ($u.Id -eq $keep) { $c.CmbUser.SelectedItem = $item }
            }
            if ($c.CmbUser.SelectedIndex -lt 0 -and $c.CmbUser.Items.Count) {
                $pick = @($t.Users | Where-Object { $_.Admin })[0]; if (-not $pick) { $pick = $t.Users[0] }
                foreach ($item in $c.CmbUser.Items) { if ($item.Tag -eq $pick.Id) { $c.CmbUser.SelectedItem = $item } }
            }
            $msg += " $(Get-Plural $t.Users.Count 'user' 'users'): pick whose status to sync."
        }
        # The libraries: ones already known keep their tick; new film and TV ones start ticked.
        $old = @{}; foreach ($l in $c.LibList) { $old[$l.Id] = $l.On }
        $c.LibList.Clear()
        foreach ($l in $t.Libraries) { [void]$c.LibList.Add([ordered]@{ Id = $l.Id; Name = $l.Name; Kind = $l.Kind; On = $(if ($old.ContainsKey($l.Id)) { [bool]$old[$l.Id] } else { $true }) }) }
        Show-LibraryBoxes $c
        if (-not $t.Libraries.Count) { $msg += ' No film or TV libraries were found.' }
        $c.TxtTest.Text = $msg; $c.TxtTest.Foreground = Get-Brush 'Good'
    } catch {
        $c.TxtTest.Text = $_.Exception.Message; $c.TxtTest.Foreground = Get-Brush 'Bad'
        if ($_.Exception -is [Wss.ServerException] -and $_.Exception.Detail) { Write-AppLog "Test $($c.Name) detail: $($_.Exception.Detail)" }
    }
    Write-AppLog "Test $($c.Name): $($c.TxtTest.Text)"
}

function Save-SettingsForm($f) {
    $look = if ($f.RbLight.IsChecked) { 'Light' } elseif ($f.RbDark.IsChecked) { 'Dark' } else { 'System' }
    $lookChanged = $look -ne $script:Settings.Look
    $script:Settings.Look = $look
    $notes = @()
    foreach ($srv in $script:Servers) {
        $c = $f[$srv.Name]; $cfg = $script:Settings[$srv.Name]
        $before = ConvertTo-Json -InputObject ([pscustomobject]$cfg) -Depth 5 -Compress
        $cfg.On = [bool]$c.Chk.IsChecked
        $cfg.Url = $c.TxtUrl.Text.Trim()
        $cfg.Secret = [Wss.Secret]::Protect($c.Pwd.Password)
        if ($c.CmbUser.SelectedItem) { $cfg.UserId = [string]$c.CmbUser.SelectedItem.Tag; $cfg.UserName = ([string]$c.CmbUser.SelectedItem.Content) -replace '\s+\(administrator\)$', '' }
        $cfg.Libraries = @($c.LibList | ForEach-Object { [ordered]@{ Id = $_.Id; Name = $_.Name; Kind = $_.Kind; On = [bool]$_.On } })
        $after = ConvertTo-Json -InputObject ([pscustomobject]$cfg) -Depth 5 -Compress
        # The key is encrypted afresh each time, so compare everything else.
        if (($before -replace '"Secret":"[^"]*"', '') -ne ($after -replace '"Secret":"[^"]*"', '') -or [Wss.Secret]::Unprotect(($before | ConvertFrom-Json).Secret) -ne $c.Pwd.Password) { $f.Dirty = $true }
        if ($cfg.On -and $srv.Name -ne 'Plex' -and -not $cfg.UserId) { $notes += "Pick a $($srv.Name) user (click Test)." }
        if ($cfg.On -and -not @($cfg.Libraries | Where-Object { $_.On }).Count) { $notes += "No $($srv.Name) libraries are ticked (click Test)." }
    }
    # The daily task.
    $at = [string]$f.CmbAutoTime.SelectedItem
    $want = [bool]$f.ChkAuto.IsChecked
    if ($want -ne [bool]$script:Settings.AutoTask -or ($want -and $at -ne $script:Settings.AutoTime)) {
        $ok = $true
        if ($want -and -not $script:Settings.AutoTask) {
            $ok = Show-AppMessage "Make a Windows scheduled task that syncs by itself every day at $at?`n`nIt runs for your Windows account only, reads your servers and makes every change the rule on the Differences page gives (with its tick boxes), and saves a snapshot so Undo last sync works. It never runs when the app starts. Untick the box to take it away." -YesText 'Make the task' -NoText 'Cancel' -Owner $f.Window
        }
        if ($ok) {
            try { Set-AutoTask $want $at; $script:Settings.AutoTask = $want; $script:Settings.AutoTime = $at }
            catch { $notes += "Couldn't change the scheduled task: $($_.Exception.Message)"; Write-AppLog "Scheduled task: $($_.Exception.Message)" }
        } else { $f.ChkAuto.IsChecked = $false }
    } else { $script:Settings.AutoTime = $at }
    Save-AppSetting
    $f.TxtSaved.Foreground = Get-Brush $(if ($notes.Count) { 'Warn' } else { 'Good' })
    $f.TxtSaved.Text = (@('Saved.') + $notes + $(if ($lookChanged) { 'The look changes from the next start.' } else { @() })) -join ' '
}
#endregion FORMS

#region SCREEN
# ---------------------------------------------------------------------------
#  Main window: Films, Episodes and Differences pages, with the servers side by side
# ---------------------------------------------------------------------------
$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1500" Height="960" MinWidth="1100" MinHeight="680" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <Grid>
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

    <!-- Top bar -->
    <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="18,12">
      <DockPanel>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnRead" Style="{StaticResource Accent}" Margin="0,0,16,0" ToolTip="Read every server again (F5)">
            <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE72C;" Style="{StaticResource IconText}"/><TextBlock Text="Read servers"/></StackPanel>
          </Button>
          <Button x:Name="BtnSettings" Content="Settings" ToolTip="Plex, Emby, Jellyfin, the daily sync and the look"/>
          <Button x:Name="BtnHelp" Content="Help" ToolTip="How it works (F1)"/>
          <Button x:Name="BtnAbout" Content="About" Margin="0"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal">
          <Image x:Name="ImgLogo" Width="40" Height="40" Margin="0,0,12,0" RenderOptions.BitmapScalingMode="HighQuality"/>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="Watched Status Sync" FontSize="20" FontWeight="SemiBold"/>
            <TextBlock x:Name="TxtSub" Text="Watched and part-watched, the same in Plex, Emby and Jellyfin" Foreground="{Soft}" FontSize="12"/>
          </StackPanel>
        </StackPanel>
      </DockPanel>
    </Border>

    <Border Grid.Row="1" Style="{StaticResource Card}" Margin="16,14,16,10">
      <DockPanel Margin="14,12,8,10">
        <!-- Pages and search -->
        <DockPanel DockPanel.Dock="Top" Margin="0,0,8,6">
          <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
            <Grid Width="300">
              <TextBox x:Name="TxtSearch" Height="34"/>
              <TextBlock x:Name="TxtSearchHint" Text="Search titles and shows" Foreground="{Soft}" Margin="10,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
            </Grid>
            <Button x:Name="BtnClearSearch" Content="Clear" Style="{StaticResource Small}" Margin="6,0,12,0" IsEnabled="False"/>
            <TextBlock x:Name="LblShow" Text="Show" VerticalAlignment="Center" Margin="0,0,8,0" Foreground="{Soft}"/>
            <ComboBox x:Name="CmbShow" Width="190">
              <ComboBoxItem Content="All" Tag="All" IsSelected="True"/><ComboBoxItem Content="Different" Tag="Different"/><ComboBoxItem Content="On one server only" Tag="One"/>
            </ComboBox>
          </StackPanel>
          <StackPanel Orientation="Horizontal">
            <Button x:Name="TabFilms" Tag="Films" Style="{StaticResource TabOff}"/>
            <Button x:Name="TabEpisodes" Tag="Episodes" Style="{StaticResource TabOff}"/>
            <Button x:Name="TabDiff" Tag="Differences" Style="{StaticResource TabOff}"/>
          </StackPanel>
        </DockPanel>
        <TextBlock x:Name="TxtSummary" DockPanel.Dock="Top" Foreground="{Soft}" FontSize="12.5" Margin="4,0,8,8" TextWrapping="Wrap"/>

        <Grid>
          <!-- Films and Episodes -->
          <DockPanel x:Name="PanelList">
            <DockPanel DockPanel.Dock="Bottom" Margin="4,8,8,0">
              <StackPanel Orientation="Horizontal">
                <Grid Width="18" Height="18" Margin="0,0,6,0"><Ellipse Fill="{Fill}"/><TextBlock Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center"/></Grid>
                <TextBlock Text="watched" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center" Margin="0,0,20,0"/>
                <ProgressBar Width="36" Value="55" VerticalAlignment="Center" Margin="0,0,6,0"/>
                <TextBlock Text="part-watched, stopped at the time shown" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center" Margin="0,0,20,0"/>
                <Ellipse Width="18" Height="18" Stroke="{Ring}" StrokeThickness="1.5" Margin="0,0,6,0"/>
                <TextBlock Text="not watched" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center" Margin="0,0,20,0"/>
                <TextBlock Text="&#x2013;" Foreground="{Soft}" FontSize="16" VerticalAlignment="Center" Margin="2,-2,8,0"/>
                <TextBlock Text="not on that server" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center"/>
              </StackPanel>
            </DockPanel>
            <Border x:Name="ListHead" DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="10,6,22,6"/>
            <ListBox x:Name="LstItems" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling" VirtualizingPanel.IsVirtualizingWhenGrouping="True"
                     ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
          </DockPanel>

          <!-- Differences -->
          <DockPanel x:Name="PanelDiff" Visibility="Collapsed">
            <Border DockPanel.Dock="Top" Background="{Band}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="14,10" Margin="4,0,8,10">
              <StackPanel>
                <StackPanel Orientation="Horizontal">
                  <TextBlock Text="Who wins" FontWeight="SemiBold" VerticalAlignment="Center" Margin="0,0,12,0"/>
                  <ComboBox x:Name="CmbRule" Width="300"/>
                  <TextBlock x:Name="LblMaster" Text="Master" VerticalAlignment="Center" Margin="16,0,8,0"/>
                  <ComboBox x:Name="CmbMaster" Width="130"/>
                </StackPanel>
                <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
                  <CheckBox x:Name="ChkCopyPos" Content="Copy part-watched positions too" Margin="0,0,28,0"/>
                  <CheckBox x:Name="ChkUnwatch" Content="Allow un-watching"/>
                </StackPanel>
                <TextBlock x:Name="TxtRuleNote" Foreground="{Soft}" FontSize="12.5" TextWrapping="Wrap" Margin="0,8,0,0"/>
              </StackPanel>
            </Border>
            <DockPanel DockPanel.Dock="Bottom" Margin="4,10,8,0">
              <Button x:Name="BtnUndo" DockPanel.Dock="Right" Margin="0" ToolTip="Put back everything the last sync changed, from its snapshot">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE7A7;" Style="{StaticResource IconText}"/><TextBlock Text="Undo last sync"/></StackPanel>
              </Button>
              <Button x:Name="BtnAll" Content="Select all" Style="{StaticResource Small}"/>
              <Button x:Name="BtnNone" Content="Unselect all" Style="{StaticResource Small}" Margin="0,0,16,0"/>
              <Button x:Name="BtnSync" Style="{StaticResource Accent}" Padding="18,8" HorizontalAlignment="Left" ToolTip="Make the ticked changes (a snapshot is saved first)">
                <StackPanel Orientation="Horizontal"><TextBlock Text="&#xE895;" Style="{StaticResource IconText}"/><TextBlock x:Name="TxtSyncButton" Text="Sync ticked"/></StackPanel>
              </Button>
              <TextBlock x:Name="TxtDiffNote" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center" TextWrapping="Wrap" Margin="8,0,12,0"/>
            </DockPanel>
            <Border DockPanel.Dock="Top" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="10,6,22,6">
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="34"/><ColumnDefinition Width="*"/><ColumnDefinition Width="110"/><ColumnDefinition Width="300"/><ColumnDefinition Width="260"/></Grid.ColumnDefinitions>
                <TextBlock Grid.Column="1" Text="Title" Style="{StaticResource Head}"/>
                <TextBlock Grid.Column="2" Text="Server" Style="{StaticResource Head}"/>
                <TextBlock Grid.Column="3" Text="Change" Style="{StaticResource Head}"/>
                <TextBlock Grid.Column="4" Text="How it went" Style="{StaticResource Head}"/>
              </Grid>
            </Border>
            <Grid>
              <ListBox x:Name="LstDiff" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.VirtualizationMode="Recycling" ScrollViewer.HorizontalScrollBarVisibility="Disabled">
                <ListBox.ItemTemplate>
                  <DataTemplate>
                    <Grid>
                      <Grid.ColumnDefinitions><ColumnDefinition Width="34"/><ColumnDefinition Width="*"/><ColumnDefinition Width="110"/><ColumnDefinition Width="300"/><ColumnDefinition Width="260"/></Grid.ColumnDefinitions>
                      <CheckBox IsChecked="{Binding Ticked, Mode=TwoWay, UpdateSourceTrigger=PropertyChanged}" VerticalAlignment="Center" ToolTip="Tick to make this change"/>
                      <StackPanel Grid.Column="1" Margin="0,0,12,0">
                        <TextBlock Text="{Binding Title}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                        <TextBlock Text="{Binding Why}" Foreground="{Soft}" FontSize="12" TextTrimming="CharacterEllipsis" ToolTip="{Binding Why}"/>
                      </StackPanel>
                      <TextBlock Grid.Column="2" Text="{Binding Server}" VerticalAlignment="Center"/>
                      <TextBlock Grid.Column="3" Text="{Binding Action}" VerticalAlignment="Center" TextWrapping="Wrap" Margin="0,0,10,0"/>
                      <TextBlock x:Name="St" Grid.Column="4" Text="{Binding Status}" VerticalAlignment="Center" TextWrapping="Wrap" Foreground="{Soft}" FontSize="13" ToolTip="{Binding Status}"/>
                    </Grid>
                    <DataTemplate.Triggers>
                      <DataTrigger Binding="{Binding StatusTone}" Value="Good"><Setter TargetName="St" Property="Foreground" Value="{Good}"/></DataTrigger>
                      <DataTrigger Binding="{Binding StatusTone}" Value="Bad"><Setter TargetName="St" Property="Foreground" Value="{Bad}"/></DataTrigger>
                    </DataTemplate.Triggers>
                  </DataTemplate>
                </ListBox.ItemTemplate>
              </ListBox>
              <TextBlock x:Name="TxtDiffEmpty" TextWrapping="Wrap" TextAlignment="Center" Foreground="{Soft}" FontSize="15" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="560" Visibility="Collapsed"/>
            </Grid>
          </DockPanel>

          <!-- Nothing to show yet -->
          <StackPanel x:Name="PanelEmpty" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="560" Visibility="Collapsed">
            <Image x:Name="ImgBig" Width="96" Height="96" Opacity="0.95"/>
            <TextBlock x:Name="TxtEmpty" TextWrapping="Wrap" TextAlignment="Center" Margin="0,14,0,14" FontSize="15"/>
            <Button x:Name="BtnEmpty" Style="{StaticResource Accent}" HorizontalAlignment="Center" Margin="0"/>
          </StackPanel>
        </Grid>
      </DockPanel>
    </Border>

    <!-- Status bar -->
    <Border Grid.Row="2" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="18,7">
      <DockPanel>
        <StackPanel x:Name="PanelBusy" DockPanel.Dock="Right" Orientation="Horizontal" Visibility="Collapsed" Margin="16,0,0,0">
          <ProgressBar x:Name="BarBusy" Width="200" VerticalAlignment="Center" Margin="0,0,10,0"/>
          <Button x:Name="BtnCancel" Content="Cancel" Style="{StaticResource Small}" Margin="0" ToolTip="Stop reading or syncing"/>
        </StackPanel>
        <TextBlock x:Name="TxtLast" DockPanel.Dock="Right" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center" Margin="16,0,0,0"/>
        <TextBlock x:Name="TxtStatus" Foreground="{Soft}" FontSize="13" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
      </DockPanel>
    </Border>
  </Grid>
</Window>
'@

function Set-Status([string]$Text, [string]$Tone = 'Soft') {
    $script:UI.TxtStatus.Text = $Text
    $script:UI.TxtStatus.Foreground = Get-Brush $Tone
    $script:UI.TxtStatus.ToolTip = $Text
}

function Invoke-Safely([scriptblock]$Action) {
    <# Every click and key goes through this: if something goes wrong the app says so and writes the log, instead of closing. #>
    try { & $Action }
    catch {
        Write-AppLog "Error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        if ($script:UI) { Set-Status "Something went wrong: $($_.Exception.Message)" 'Bad' }
        else { [void](Show-AppMessage "Something went wrong:`n`n$($_.Exception.Message)") }
    }
}

function Test-Busy { return [bool]($script:Job -and -not $script:Job.Finished) }

$script:Entries = New-Object 'System.Collections.Generic.List[Wss.Entry]'
$script:Changes = New-Object 'System.Collections.Generic.List[Wss.Change]'
$script:Page = 'Films'

function Get-CellXaml([string]$Server) {
    <# One server's column: a tick in a filled circle, a bar with the time, an empty circle or a dash. #>
    return @"
<Grid Grid.Column="COL" ToolTip="{Binding $Server.Tip}" Background="Transparent">
  <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
    <Grid x:Name="Mark$Server" Width="20" Height="20" Margin="0,0,8,0">
      <Ellipse x:Name="Ring$Server" Stroke="{Ring}" StrokeThickness="1.5"/>
      <Ellipse x:Name="Dot$Server" Fill="{Fill}" Visibility="Collapsed"/>
      <TextBlock x:Name="Tick$Server" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
      <TextBlock x:Name="Dash$Server" Text="&#x2013;" FontSize="16" Foreground="{Soft}" HorizontalAlignment="Center" VerticalAlignment="Center" Margin="0,-3,0,0" Visibility="Collapsed"/>
    </Grid>
    <ProgressBar x:Name="Bar$Server" Width="56" Value="{Binding $Server.Percent, Mode=OneWay}" VerticalAlignment="Center" Margin="0,0,8,0" Visibility="Collapsed"/>
    <TextBlock x:Name="Txt$Server" Text="{Binding $Server.Text}" Foreground="{Soft}" FontSize="12.5" VerticalAlignment="Center"/>
  </StackPanel>
</Grid>
"@
}

function Get-CellTriggers([string]$Server) {
    return @"
<DataTrigger Binding="{Binding $Server.State}" Value="Watched"><Setter TargetName="Ring$Server" Property="Visibility" Value="Collapsed"/><Setter TargetName="Dot$Server" Property="Visibility" Value="Visible"/><Setter TargetName="Tick$Server" Property="Visibility" Value="Visible"/></DataTrigger>
<DataTrigger Binding="{Binding $Server.State}" Value="Part"><Setter TargetName="Mark$Server" Property="Visibility" Value="Collapsed"/><Setter TargetName="Bar$Server" Property="Visibility" Value="Visible"/><Setter TargetName="Txt$Server" Property="Foreground" Value="{Ink}"/></DataTrigger>
<DataTrigger Binding="{Binding $Server.State}" Value="Missing"><Setter TargetName="Ring$Server" Property="Visibility" Value="Collapsed"/><Setter TargetName="Dash$Server" Property="Visibility" Value="Visible"/></DataTrigger>
"@
}

function Update-ListTemplate {
    <# The Films and Episodes rows, with a column for each server that's used. #>
    $ui = $script:UI
    $used = Get-UsedServers
    $cols = '<ColumnDefinition Width="*"/><ColumnDefinition Width="90"/>' + (($used | ForEach-Object { '<ColumnDefinition Width="190"/>' }) -join '')
    $cells = ''; $triggers = ''; $heads = ''
    $k = 2
    foreach ($s in $used) {
        $cells += (Get-CellXaml $s).Replace('COL', [string]$k)
        $triggers += Get-CellTriggers $s
        $heads += "<TextBlock Grid.Column=""$k"" Text=""$s"" Style=""{StaticResource Head}""/>"
        $k++
    }
    $first = if ($script:Page -eq 'Episodes') { 'Episode' } else { 'Film' }
    $second = if ($script:Page -eq 'Episodes') { 'Number' } else { 'Year' }
    $ns = 'xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"'
    $nameBinding = if ($script:Page -eq 'Episodes') { 'Name' } else { 'Name' }
    $tpl = @"
<DataTemplate $ns>
  <Grid>
    <Grid.ColumnDefinitions>$cols</Grid.ColumnDefinitions>
    <TextBlock Text="{Binding $nameBinding}" VerticalAlignment="Center" TextTrimming="CharacterEllipsis" Margin="0,0,12,0" ToolTip="{Binding Display}"/>
    <TextBlock Grid.Column="1" Text="{Binding Label}" Foreground="{Soft}" VerticalAlignment="Center"/>
    $cells
  </Grid>
  <DataTemplate.Triggers>$triggers</DataTemplate.Triggers>
</DataTemplate>
"@
    $ui.LstItems.ItemTemplate = [Windows.Markup.XamlReader]::Parse((Expand-Xaml $tpl))
    $head = "<Grid $ns><Grid.ColumnDefinitions>$cols</Grid.ColumnDefinitions><TextBlock Text=""$first"" FontSize=""12.5"" FontWeight=""SemiBold"" Foreground=""{Soft}""/><TextBlock Grid.Column=""1"" Text=""$second"" FontSize=""12.5"" FontWeight=""SemiBold"" Foreground=""{Soft}""/>$($heads.Replace('Style=""{StaticResource Head}""', 'FontSize="12.5" FontWeight="SemiBold" Foreground="{Soft}"'))</Grid>"
    $head = $head.Replace('Style="{StaticResource Head}"', 'FontSize="12.5" FontWeight="SemiBold" Foreground="{Soft}"')
    $ui.ListHead.Child = [Windows.Markup.XamlReader]::Parse((Expand-Xaml $head))
    if (-not $script:GroupStyle) {
        $gs = New-Object Windows.Controls.GroupStyle
        $gs.HeaderTemplate = [Windows.Markup.XamlReader]::Parse((Expand-Xaml "<DataTemplate $ns><DockPanel Margin=""4,14,0,4""><TextBlock DockPanel.Dock=""Right"" Text=""{Binding ItemCount, StringFormat='{}{0} episodes'}"" Foreground=""{Soft}"" FontSize=""12.5"" Margin=""0,0,18,0"" VerticalAlignment=""Center""/><TextBlock Text=""{Binding Name}"" FontSize=""15"" FontWeight=""SemiBold"" Foreground=""{Accent}""/></DockPanel></DataTemplate>"))
        $script:GroupStyle = $gs
    }
}

function Update-Tabs {
    $ui = $script:UI
    $films = @($script:Entries | Where-Object { $_.Kind -eq 'Film' }).Count
    $eps = $script:Entries.Count - $films
    $ui.TabFilms.Content = "Films ($('{0:N0}' -f $films))"
    $ui.TabEpisodes.Content = "Episodes ($('{0:N0}' -f $eps))"
    $ticked = @($script:Changes | Where-Object { $_.Ticked -and -not $_.Done }).Count
    $ui.TabDiff.Content = "Differences ($('{0:N0}' -f $script:Changes.Count))"
    foreach ($t in $ui.TabFilms, $ui.TabEpisodes, $ui.TabDiff) {
        $t.Style = $script:Window.FindResource($(if ($t.Tag -eq $script:Page) { 'Accent' } else { 'TabOff' }))
    }
    $ui.TxtSyncButton.Text = if ($ticked) { "Sync ticked ($('{0:N0}' -f $ticked))" } else { 'Sync ticked' }
}

function Update-Lists {
    <# Fills the page that's showing, with the search and Show. #>
    $ui = $script:UI
    $used = Get-UsedServers
    $search = $ui.TxtSearch.Text
    $ready = $used.Count -ge 2 -and $script:HaveRead
    $ui.PanelEmpty.Visibility = 'Collapsed'
    $ui.PanelList.Visibility = 'Collapsed'; $ui.PanelDiff.Visibility = 'Collapsed'
    $ui.CmbShow.Visibility = if ($script:Page -eq 'Differences') { 'Collapsed' } else { 'Visible' }
    $ui.LblShow.Visibility = $ui.CmbShow.Visibility
    if ($used.Count -lt 2) {
        $ui.TxtEmpty.Text = 'Set up two or three of your servers (Plex, Emby and Jellyfin) in Settings: the address, the token or API key, and Test. Then their films and episodes are read and matched up here.'
        $ui.BtnEmpty.Content = 'Open Settings'; $ui.BtnEmpty.Tag = 'settings'; $ui.BtnEmpty.Visibility = 'Visible'
        $ui.PanelEmpty.Visibility = 'Visible'
        $ui.TxtSummary.Text = ''
        Update-Tabs
        return
    }
    if (-not $ready) {
        $ui.TxtEmpty.Text = if (Test-Busy) { 'Reading your servers...' } else { 'Click Read servers to read your films and episodes.' }
        $ui.BtnEmpty.Content = 'Read servers'; $ui.BtnEmpty.Tag = 'read'; $ui.BtnEmpty.Visibility = $(if (Test-Busy) { 'Collapsed' } else { 'Visible' })
        $ui.PanelEmpty.Visibility = 'Visible'
        Update-Tabs
        return
    }
    if ($script:Page -eq 'Differences') {
        $ui.PanelDiff.Visibility = 'Visible'
        $list = [Wss.Filter]::Changes($script:Changes, $search)
        $ui.LstDiff.ItemsSource = $list
        $ui.TxtDiffEmpty.Visibility = if ($list.Count) { 'Collapsed' } else { 'Visible' }
        $ui.TxtDiffEmpty.Text = if ($script:Changes.Count) { 'Nothing matches the search. Clear it to see them all.' } else { 'Nothing to change: with this rule, your servers already agree.' }
    } else {
        $ui.PanelList.Visibility = 'Visible'
        $kind = if ($script:Page -eq 'Films') { 'Film' } else { 'Episode' }
        $show = [string]$ui.CmbShow.SelectedItem.Tag
        $list = [Wss.Filter]::Entries($script:Entries, $kind, $search, $show)
        $view = [Windows.Data.ListCollectionView]::new($list)
        if ($kind -eq 'Episode') {
            [void]$view.GroupDescriptions.Add((New-Object Windows.Data.PropertyGroupDescription 'Show'))
            if (-not $ui.LstItems.GroupStyle.Count) { $ui.LstItems.GroupStyle.Add($script:GroupStyle) }
        } else { $ui.LstItems.GroupStyle.Clear() }
        if ($script:TemplateFor -ne "$($script:Page)|$($used -join ',')") { Update-ListTemplate; $script:TemplateFor = "$($script:Page)|$($used -join ',')" }
        $ui.LstItems.ItemsSource = $view
        if (-not $list.Count) {
            $ui.TxtEmpty.Text = if (@($script:Entries | Where-Object { $_.Kind -eq $kind }).Count) { 'Nothing matches. Clear the search or show All.' } else { "No $($script:Page.ToLowerInvariant()) were found in the libraries you picked." }
            $ui.BtnEmpty.Content = 'Show all'; $ui.BtnEmpty.Tag = 'all'; $ui.BtnEmpty.Visibility = 'Visible'
            $ui.PanelEmpty.Visibility = 'Visible'; $ui.PanelList.Visibility = 'Collapsed'
        }
    }
    Update-Tabs
    Update-Summary
}

function Update-Summary {
    $ui = $script:UI
    $used = Get-UsedServers
    $parts = @()
    foreach ($s in $used) {
        $f = 0; $e = 0
        foreach ($x in $script:Entries) { if ($x.Copies.ContainsKey($s)) { if ($x.Kind -eq 'Film') { $f++ } else { $e++ } } }
        $tag = if ($script:ReadFailed -contains $s) { " (couldn't be read)" } else { '' }
        $parts += "$s`: $(Get-Plural $f 'film' 'films'), $(Get-Plural $e 'episode' 'episodes')$tag"
    }
    $one = @($script:Entries | Where-Object { $_.OneOnly }).Count
    $diff = @($script:Entries | Where-Object { $_.Differs }).Count
    $ui.TxtSummary.Text = ($parts -join "   $script:Dot   ") + "   $script:Dot   $(Get-Plural $diff 'title differs' 'titles differ')   $script:Dot   $(Get-Plural $one 'title is' 'titles are') on one server only (not matched)"
}

function Update-Plan {
    <# Works out the Differences again from what was read, with the rule and tick boxes. #>
    $ui = $script:UI
    $used = Get-UsedServers
    $script:Changes.Clear()
    if ($script:HaveRead -and $used.Count -ge 2) {
        $usable = [string[]]@($used | Where-Object { $script:ReadFailed -notcontains $_ })
        if ($usable.Count -ge 2) {
            foreach ($c in [Wss.Planner]::Plan($script:Entries, $usable, $script:Settings.Rule, $script:Settings.Master, $script:Settings.CopyPositions, $script:Settings.AllowUnwatch)) { $script:Changes.Add($c) }
        }
    }
    $ui.LblMaster.Visibility = if ($script:Settings.Rule -eq 'master') { 'Visible' } else { 'Collapsed' }
    $ui.CmbMaster.Visibility = $ui.LblMaster.Visibility
    $ui.ChkUnwatch.IsEnabled = $script:Settings.Rule -ne 'anywhere'
    $ui.TxtRuleNote.Text = switch ($script:Settings.Rule) {
        'recent' { 'The server where you played each title last is copied to the others.' }
        'anywhere' { 'Watched on any server means watched on all of them. Nothing is ever marked not watched with this rule.' }
        default { "Everything is copied from $($script:Settings.Master). Titles that aren't on $($script:Settings.Master) are left alone." }
    }
    if ($script:Settings.Rule -ne 'anywhere') {
        $ui.TxtRuleNote.Text += $(if ($script:Settings.AllowUnwatch) { ' Un-watching is allowed: titles can be marked not watched, and resume points cleared.' } else { ' Nothing is marked not watched (Allow un-watching is off).' })
    }
    if ($script:ReadFailed.Count) { $ui.TxtRuleNote.Text += " $($script:ReadFailed -join ' and ') couldn't be read, so $(if ($script:ReadFailed.Count -eq 1) { 'it is' } else { 'they are' }) left out." }
    Update-DiffButtons
}

function Update-DiffButtons {
    $ui = $script:UI
    $busy = Test-Busy
    $open = @($script:Changes | Where-Object { -not $_.Done })
    $ticked = @($open | Where-Object { $_.Ticked }).Count
    $ui.BtnSync.IsEnabled = $ticked -gt 0 -and -not $busy
    $ui.BtnAll.IsEnabled = $open.Count -gt 0 -and -not $busy
    $ui.BtnNone.IsEnabled = $ui.BtnAll.IsEnabled
    $ui.BtnUndo.IsEnabled = -not $busy -and [bool](Get-LastSync)
    $ui.BtnRead.IsEnabled = -not $busy
    $ui.CmbRule.IsEnabled = -not $busy; $ui.CmbMaster.IsEnabled = -not $busy; $ui.ChkCopyPos.IsEnabled = -not $busy
    $ui.ChkUnwatch.IsEnabled = -not $busy -and $script:Settings.Rule -ne 'anywhere'
    $ui.TxtDiffNote.Text = if ($script:Changes.Count) { "$ticked of $(Get-Plural $open.Count 'change' 'changes') ticked." } else { '' }
    $ui.TxtLast.Text = if ($script:Settings.LastSync) { "Last sync $($script:Settings.LastSync)" } else { '' }
    Update-Tabs
}

# ---------------------------------------------------------------------------
#  Reading and syncing in the background
# ---------------------------------------------------------------------------
function Start-Read {
    if (Test-Busy) { return }
    $used = Get-UsedServers
    if ($used.Count -lt 2) { Update-Lists; return }
    $job = New-Object Wss.Job
    foreach ($n in $used) { $job.Clients.Add((New-Client $n)) }
    $script:Job = $job
    $script:JobKind = 'read'
    $job.Start()
    $script:UI.PanelBusy.Visibility = 'Visible'; $script:UI.BarBusy.Value = 0
    Set-Status "Reading $($used -join ', ')..."
    Update-Lists
    Update-DiffButtons
}

function Watch-Job {
    $job = $script:Job
    if (-not $job -or $script:JobSeen -eq $job) { return }
    $ui = $script:UI
    if (-not $job.Finished) {
        $ui.BarBusy.Value = if ($job.Total) { 100.0 * $job.Done / $job.Total } else { 0 }
        if ($job.Status) { Set-Status $job.Status }
        return
    }
    $script:JobSeen = $job
    $ui.PanelBusy.Visibility = 'Collapsed'
    Write-JobLog $job
    if ($script:JobKind -eq 'read') {
        $script:Entries.Clear()
        foreach ($e in $job.Entries) { $script:Entries.Add($e) }
        $script:ReadFailed = @($job.Failed)
        $script:HaveRead = $true
        Update-Plan
        Update-Lists
        if ($job.Cancel) { Set-Status 'Stopped reading: the lists show what was read before you cancelled.' 'Warn' }
        elseif ($job.Errors.Count) { Set-Status "Not every server could be read: $($job.Errors -join '  ')" 'Bad' }
        else {
            $msg = "Read $(Get-Plural $job.Items.Count 'item' 'items') from $($job.Clients.Count) servers. $(Get-Plural $script:Changes.Count 'change is' 'changes are') suggested on Differences."
            if ($script:AfterSync) { $msg = "$($script:AfterSync)  $msg" }
            Set-Status $msg $(if ($script:AfterSyncTone) { $script:AfterSyncTone } else { 'Good' })
        }
        $script:AfterSync = ''; $script:AfterSyncTone = ''
    } else {
        $what = if ($script:JobKind -eq 'undo') { 'Undo' } else { 'Sync' }
        $msg = "$what finished: $(Get-Plural $job.Good 'changed' 'changed'), $(Get-Plural $job.Bad 'failed' 'failed')$(if ($job.Cancel) { ' (stopped)' })."
        if ($job.Bad) { $msg += ' The rows say why.' }
        if ($job.Errors.Count) { $msg += " $($job.Errors -join ' ')" }
        Write-AppLog "$msg Snapshot: $($job.HistoryPath)"
        if ($script:JobKind -eq 'sync') { $script:Settings.LastSync = (Get-Date).ToString('yyyy-MM-dd HH:mm'); Save-AppSetting }
        $tone = if ($job.Bad) { 'Warn' } else { 'Good' }
        if ($job.Bad -and $script:JobKind -eq 'sync') {
            # Show how each row went before the lists are read again.
            Set-Status $msg $tone
            Update-DiffButtons
            [void](Show-AppMessage "$msg`n`nThe servers are read again now, so the lists are up to date. What happened to each title is in the log, and the snapshot is in:`n$($job.HistoryPath)")
        }
        $script:AfterSync = $msg; $script:AfterSyncTone = $tone
        $script:Job = $null
        Start-Read
        return
    }
    Update-DiffButtons
}

function Invoke-Sync {
    if (Test-Busy) { return }
    $todo = @($script:Changes | Where-Object { $_.Ticked -and -not $_.Done })
    if (-not $todo.Count) { return }
    $byServer = $todo | Group-Object Server | ForEach-Object { "$($_.Name): $(Get-Plural $_.Count 'change' 'changes')" }
    $unwatch = @($todo | Where-Object { $_.Before.Watched -and -not $_.ToWatched }).Count
    $text = "Make $(Get-Plural $todo.Count 'change' 'changes')?`n`n$($byServer -join "`n")"
    if ($unwatch) { $text += "`n`n$(Get-Plural $unwatch 'title is' 'titles are') marked NOT watched." }
    $text += "`n`nHow each one is now is saved first, so Undo last sync can put them back."
    if (-not (Show-AppMessage $text -YesText 'Sync' -NoText 'Cancel')) { return }
    $job = New-Object Wss.Job
    $job.Mode = 'apply'; $job.Rule = $script:Settings.Rule; $job.HistoryPath = New-HistoryPath
    foreach ($n in @($todo | ForEach-Object { $_.Server } | Sort-Object -Unique)) { $job.Clients.Add((New-Client $n)) }
    foreach ($c in $todo) { $c.Status = 'Waiting...'; $c.StatusTone = 'Soft'; $job.Changes.Add($c) }
    $script:Job = $job; $script:JobKind = 'sync'
    Write-AppLog "Sync: $($todo.Count) changes ($($byServer -join '; ')), rule $($script:Settings.Rule), snapshot $($job.HistoryPath)"
    $job.Start()
    $script:UI.PanelBusy.Visibility = 'Visible'; $script:UI.BarBusy.Value = 0
    Set-Status 'Saving the snapshot...'
    Update-DiffButtons
}

function Invoke-Undo {
    if (Test-Busy) { return }
    $last = Get-LastSync
    if (-not $last) { Set-Status 'There is no sync to undo.' 'Warn'; return }
    $done = @($last.Data.Changes | Where-Object { $_.Done })
    $byServer = $done | Group-Object Server | ForEach-Object { "$($_.Name): $(Get-Plural $_.Count 'title' 'titles')" }
    if (-not (Show-AppMessage "Put back the $(Get-Plural $done.Count 'title' 'titles') the last sync ($($last.Data.When)) changed, the way they were before it?`n`n$($byServer -join "`n")`n`nThis can mark titles NOT watched again, if the sync marked them watched." -YesText 'Put them back' -NoText 'Cancel')) { return }
    $job = New-Object Wss.Job
    $job.Mode = 'apply'; $job.HistoryKind = 'undo'; $job.Rule = 'undo'; $job.HistoryPath = New-HistoryPath; $job.UndoOf = $last.Path
    $missing = @()
    foreach ($n in @($done | ForEach-Object { [string]$_.Server } | Sort-Object -Unique)) {
        if ($script:Settings[$n].On -or $script:DemoMode) { $job.Clients.Add((New-Client $n)) } else { $missing += $n }
    }
    foreach ($d in $done) {
        $c = New-Object Wss.Change
        $c.Title = [string]$d.Title; $c.Server = [string]$d.Server; $c.ItemId = [string]$d.Id
        $c.ToWatched = [bool]$d.Before.Watched; $c.ToPosMs = [long]$d.Before.PosMs; $c.ToLast = ConvertTo-UtcDate ([string]$d.Before.Last)
        $now = New-Object Wss.State; $now.Has = $true; $now.Watched = [bool]$d.After.Watched; $now.PosMs = [long]$d.After.PosMs
        $c.Before = $now
        $c.Action = 'Put back: ' + [Wss.Change]::ActionFor($now, $c.ToWatched, $c.ToPosMs)
        $c.Why = "The last sync: $($d.Action)."
        $job.Changes.Add($c)
    }
    if ($missing.Count) { Write-AppLog "Undo: $($missing -join ', ') isn't used any more, so its titles are left as they are." }
    # Show the undo on the Differences page while it runs.
    $script:Changes.Clear(); foreach ($c in $job.Changes) { $c.Status = 'Waiting...'; $script:Changes.Add($c) }
    $script:Page = 'Differences'; Update-Lists
    $script:Job = $job; $script:JobKind = 'undo'
    Write-AppLog "Undo of $($last.Path): $($done.Count) titles"
    $job.Start()
    $script:UI.PanelBusy.Visibility = 'Visible'; $script:UI.BarBusy.Value = 0
    Set-Status 'Putting back the last sync...'
    Update-DiffButtons
}

function Set-AllTicks([bool]$On) {
    $shown = @($script:UI.LstDiff.ItemsSource)
    foreach ($c in $shown) { if (-not $c.Done) { $c.Ticked = $On } }
    Update-DiffButtons
}
#endregion SCREEN

# ---------------------------------------------------------------------------
#  Start
# ---------------------------------------------------------------------------
try {
    $window = New-XamlWindow $mainXaml
    $script:Window = $window
    $window.Title = "$script:AppName v$script:AppVersion$(if ($script:DemoMode) { ' (demo: pretend servers)' })"   # name and version, so the title bar always shows which build is running
    $ui = @{}
    foreach ($n in 'BtnRead', 'BtnSettings', 'BtnHelp', 'BtnAbout', 'ImgLogo', 'TxtSub', 'TxtSearch', 'TxtSearchHint', 'BtnClearSearch', 'LblShow', 'CmbShow',
                   'TabFilms', 'TabEpisodes', 'TabDiff', 'TxtSummary', 'PanelList', 'ListHead', 'LstItems', 'PanelDiff', 'CmbRule', 'LblMaster', 'CmbMaster',
                   'ChkCopyPos', 'ChkUnwatch', 'TxtRuleNote', 'BtnUndo', 'BtnAll', 'BtnNone', 'BtnSync', 'TxtSyncButton', 'TxtDiffNote', 'LstDiff', 'TxtDiffEmpty',
                   'PanelEmpty', 'ImgBig', 'TxtEmpty', 'BtnEmpty', 'PanelBusy', 'BarBusy', 'BtnCancel', 'TxtLast', 'TxtStatus') {
        $ui[$n] = $window.FindName($n)
        if (-not $ui[$n]) { throw "The window has no $n." }
    }
    $script:UI = $ui
    $ui.ImgLogo.Source = Get-AssetImage 'Watched-Status-Sync.png'
    $ui.ImgBig.Source = $ui.ImgLogo.Source
    if ($script:DemoMode) { $ui.TxtSub.Text = 'Demo: three pretend servers with made-up titles. Nothing real is touched.' }
    $script:HaveRead = $false; $script:ReadFailed = @()

    foreach ($k in $script:Rules.Keys) { $item = New-Object Windows.Controls.ComboBoxItem; $item.Content = $script:Rules[$k]; $item.Tag = $k; [void]$ui.CmbRule.Items.Add($item); if ($k -eq $script:Settings.Rule) { $ui.CmbRule.SelectedItem = $item } }
    foreach ($s in 'Plex', 'Emby', 'Jellyfin') { [void]$ui.CmbMaster.Items.Add($s) }
    $ui.CmbMaster.SelectedItem = $script:Settings.Master
    $ui.ChkCopyPos.IsChecked = [bool]$script:Settings.CopyPositions
    $ui.ChkUnwatch.IsChecked = [bool]$script:Settings.AllowUnwatch

    # Where the window was last (kept on screen).
    if ($script:Settings.Window -match '^(-?\d+),(-?\d+),(\d+),(\d+),([01])$') {
        $l = [double]$Matches[1]; $t = [double]$Matches[2]; $wd = [double]$Matches[3]; $ht = [double]$Matches[4]
        $vl = [Windows.SystemParameters]::VirtualScreenLeft; $vt = [Windows.SystemParameters]::VirtualScreenTop
        $vw = [Windows.SystemParameters]::VirtualScreenWidth; $vh = [Windows.SystemParameters]::VirtualScreenHeight
        if ($wd -ge $window.MinWidth -and $ht -ge $window.MinHeight -and $l + 100 -lt $vl + $vw -and $t + 50 -lt $vt + $vh -and $l + $wd -gt $vl + 100 -and $t -ge $vt - 10) {
            $window.WindowStartupLocation = 'Manual'
            $window.Left = $l; $window.Top = $t; $window.Width = [Math]::Min($wd, $vw); $window.Height = [Math]::Min($ht, $vh)
            if ($Matches[5] -eq '1') { $window.WindowState = 'Maximized' }
        }
    }

    # Search with its Clear button, and Show.
    $script:SearchTimer = New-Object Windows.Threading.DispatcherTimer
    $script:SearchTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:SearchTimer.Add_Tick({ $this.Stop(); Invoke-Safely { Update-Lists } })
    $ui.TxtSearch.Add_TextChanged({
            $has = [bool]$ui.TxtSearch.Text
            $ui.TxtSearchHint.Visibility = $(if ($has) { 'Collapsed' } else { 'Visible' })
            $ui.BtnClearSearch.IsEnabled = $has
            $script:SearchTimer.Stop(); $script:SearchTimer.Start()
        })
    $ui.TxtSearch.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape' -and $s.Text) { $s.Clear(); $e.Handled = $true } })
    $ui.BtnClearSearch.Add_Click({ $ui.TxtSearch.Clear(); [void]$ui.TxtSearch.Focus() })
    $ui.CmbShow.Add_SelectionChanged({ if ($script:Started) { Invoke-Safely { Update-Lists } } })

    # Pages.
    foreach ($t in $ui.TabFilms, $ui.TabEpisodes, $ui.TabDiff) { $t.Add_Click({ Invoke-Safely { $script:Page = [string]$this.Tag; Update-Lists } }) }

    # Top buttons.
    $ui.BtnRead.Add_Click({ Invoke-Safely { Start-Read } })
    $ui.BtnSettings.Add_Click({
            Invoke-Safely {
                $changed = Show-Settings
                $script:TemplateFor = ''
                if ($changed) { $script:HaveRead = $false; $script:Entries.Clear(); $script:Changes.Clear(); Update-Lists; Start-Read } else { Update-Lists }
            }
        })
    $ui.BtnHelp.Add_Click({ Invoke-Safely { Show-Help } })
    $ui.BtnAbout.Add_Click({ Invoke-Safely { Show-About -Owner $window } })
    $ui.BtnEmpty.Add_Click({
            Invoke-Safely {
                switch ($ui.BtnEmpty.Tag) {
                    'settings' { $ui.BtnSettings.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }
                    'read' { Start-Read }
                    'all' { $ui.TxtSearch.Clear(); $ui.CmbShow.SelectedIndex = 0; Update-Lists }
                }
            }
        })
    $ui.BtnCancel.Add_Click({ if ($script:Job) { $script:Job.Cancel = $true; Set-Status 'Stopping...' } })

    # Differences: the rule and tick boxes work the list out again at once.
    $ui.CmbRule.Add_SelectionChanged({ if ($script:Started -and $ui.CmbRule.SelectedItem) { Invoke-Safely { $script:Settings.Rule = [string]$ui.CmbRule.SelectedItem.Tag; Save-AppSetting; Update-Plan; Update-Lists } } })
    $ui.CmbMaster.Add_SelectionChanged({ if ($script:Started -and $ui.CmbMaster.SelectedItem) { Invoke-Safely { $script:Settings.Master = [string]$ui.CmbMaster.SelectedItem; Save-AppSetting; Update-Plan; Update-Lists } } })
    $ui.ChkCopyPos.Add_Click({ Invoke-Safely { $script:Settings.CopyPositions = [bool]$ui.ChkCopyPos.IsChecked; Save-AppSetting; Update-Plan; Update-Lists } })
    $ui.ChkUnwatch.Add_Click({ Invoke-Safely { $script:Settings.AllowUnwatch = [bool]$ui.ChkUnwatch.IsChecked; Save-AppSetting; Update-Plan; Update-Lists } })
    $ui.LstDiff.AddHandler([Windows.Controls.Primitives.ToggleButton]::ClickEvent, [Windows.RoutedEventHandler] { Invoke-Safely { Update-DiffButtons } })
    $ui.BtnAll.Add_Click({ Invoke-Safely { Set-AllTicks $true } })
    $ui.BtnNone.Add_Click({ Invoke-Safely { Set-AllTicks $false } })
    $ui.BtnSync.Add_Click({ Invoke-Safely { Invoke-Sync } })
    $ui.BtnUndo.Add_Click({ Invoke-Safely { Invoke-Undo } })

    $window.Add_PreviewKeyDown({
            param($s, $e)
            $ctrl = [Windows.Input.Keyboard]::Modifiers -eq 'Control'
            if ($e.Key -eq 'F1') { $e.Handled = $true; Invoke-Safely { Show-Help } }
            elseif ($e.Key -eq 'F5') { $e.Handled = $true; Invoke-Safely { Start-Read } }
            elseif ($ctrl -and $e.Key -eq 'F') { $e.Handled = $true; [void]$ui.TxtSearch.Focus(); $ui.TxtSearch.SelectAll() }
        })

    # Background work is checked five times a second.
    $script:Timer = New-Object Windows.Threading.DispatcherTimer
    $script:Timer.Interval = [TimeSpan]::FromMilliseconds(200)
    $script:Timer.Add_Tick({ Invoke-Safely { Watch-Job } })

    $window.Add_ContentRendered({
            Invoke-Safely {
                $script:Started = $true
                Update-AutoTaskPath
                Update-Plan
                Update-Lists
                $script:Timer.Start()
                if ((Get-UsedServers).Count -ge 2) { Start-Read } else { Set-Status 'Welcome! Set up two or three of your servers in Settings to begin.' }
            }
        })
    $window.Add_Closing({
            param($s, $e)
            if ((Test-Busy) -and $script:JobKind -ne 'read') {
                if (-not (Show-AppMessage 'A sync is still running. Stop and close? It stops after the change it is making; the snapshot keeps what was done so far.' -YesText 'Stop and close' -NoText 'Keep going')) { $e.Cancel = $true; return }
                $script:Job.Cancel = $true
                $deadline = (Get-Date).AddSeconds(20)
                while (-not $script:Job.Finished -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
                Write-JobLog $script:Job
            } elseif ($script:Job) { $script:Job.Cancel = $true }
            $b = $window.RestoreBounds
            if ($b.Width -gt 0 -and $b.Height -gt 0 -and -not [double]::IsInfinity($b.Width)) {
                $script:Settings.Window = '{0},{1},{2},{3},{4}' -f [int]$b.Left, [int]$b.Top, [int]$b.Width, [int]$b.Height, $(if ($window.WindowState -eq 'Maximized') { 1 } else { 0 })
            }
            Save-AppSetting
            $script:Timer.Stop()
        })
    if ($env:WSS_SELFTEST -and (Test-Path -LiteralPath $env:WSS_SELFTEST)) { . $env:WSS_SELFTEST }   # tests only (tools\Test-Start.ps1, not in the release)
    Write-AppLog "Started v$script:AppVersion from $script:ProgramDir$(if ($script:DemoMode) { ' (demo)' })"
    [void]$window.ShowDialog()
} catch {
    $inner = $_.Exception.InnerException
    $where = if ($inner -and $inner.ErrorRecord) { $inner.ErrorRecord.InvocationInfo.PositionMessage + ' ' + $inner.ErrorRecord.ScriptStackTrace } else { $_.InvocationInfo.PositionMessage }
    Write-AppLog "Error: $($_.Exception.Message) $where"
    [void](Show-AppMessage "$script:AppName couldn't start:`n`n$($_.Exception.Message)`n`nDetails are in $script:LogPath" -Owner $null)
    exit 1
}
