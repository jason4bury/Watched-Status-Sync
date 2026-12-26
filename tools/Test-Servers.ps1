<#
.SYNOPSIS
    Tests Watched Status Sync's reading and writing against real Emby and Jellyfin servers that you
    run on this PC just for testing, plus a pretend Plex server that this script starts itself.

.DESCRIPTION
    Use throwaway test servers only (for example temporary Docker containers on 127.0.0.1 with a few
    tiny made-up videos). The engine runs in test mode, which refuses any address but 127.0.0.1.

    The test libraries must hold three films - Nosferatu (1922), The General (1926), Detour (1945) -
    and two episodes of a show called "Harbour Lights" (S01E01, S01E02), each about 10 minutes long.

    It sets a starting state on each server, syncs with "Most recently played wins", checks every
    server, checks a favourite survived, puts everything back with an undo snapshot, checks again,
    and checks that read-only mode refuses to write. Prints PASS/FAIL lines; exit code 1 on any failure.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Test-Servers.ps1 -JellyfinUrl http://127.0.0.1:18096 -JellyfinKey <key> -EmbyUrl http://127.0.0.1:18097 -EmbyKey <key>

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$JellyfinUrl,
    [Parameter(Mandatory)][string]$JellyfinKey,
    [Parameter(Mandatory)][string]$EmbyUrl,
    [Parameter(Mandatory)][string]$EmbyKey,
    [int]$PlexPort = 18098
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$text = [IO.File]::ReadAllText((Join-Path $root 'src\Watched-Status-Sync.ps1'))
if ($text -notmatch "(?s)\`$script:EngineSource = @'\r?\n(.*?)\r?\n'@") { throw "Couldn't find the engine in the script." }
if (-not ('Wss.Entry' -as [type])) { Add-Type -TypeDefinition $Matches[1] -ReferencedAssemblies System.Web.Extensions, System.Security }
[Wss.Client]::TestMode = $true
foreach ($u in $JellyfinUrl, $EmbyUrl) { if (([Uri]$u).Host -notin '127.0.0.1', 'localhost') { throw "Test servers must be on this PC (127.0.0.1): $u" } }

# A pretend Plex server: three films and a show, kept in memory.
Add-Type -ReferencedAssemblies System.Web.Extensions -TypeDefinition @'
using System; using System.Collections.Generic; using System.Net; using System.Text; using System.Threading; using System.Web.Script.Serialization;
public class FakePlex {
    public class It { public string Id, Title, Type, Show = ""; public int Year, Season, Ep; public string Guid = ""; public long Views, Offset, Last; }
    public Dictionary<string, It> Items = new Dictionary<string, It>();
    public List<string> Writes = new List<string>();
    public string Token = "test-token";
    HttpListener l = new HttpListener();
    public FakePlex(int port) {
        Add(new It { Id = "101", Title = "Nosferatu", Type = "movie", Year = 1922, Guid = "imdb://tt0013442" });
        Add(new It { Id = "102", Title = "The General", Type = "movie", Year = 1926 });
        Add(new It { Id = "103", Title = "Detour", Type = "movie", Year = 1945 });
        Add(new It { Id = "201", Title = "Episode 1", Type = "episode", Show = "Harbour Lights", Season = 1, Ep = 1 });
        Add(new It { Id = "202", Title = "Episode 2", Type = "episode", Show = "Harbour Lights", Season = 1, Ep = 2 });
        l.Prefixes.Add("http://127.0.0.1:" + port + "/");
        l.Start();
        new Thread(Loop) { IsBackground = true }.Start();
    }
    void Add(It i) { Items[i.Id] = i; }
    public void Stop() { try { l.Stop(); } catch { } }
    static long Now() { return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalSeconds; }
    Dictionary<string, object> Meta(It i) {
        var d = new Dictionary<string, object>();
        d["ratingKey"] = i.Id; d["title"] = i.Title; d["type"] = i.Type; d["duration"] = 600000;
        if (i.Year > 0) d["year"] = i.Year;
        if (i.Guid != "") d["Guid"] = new object[] { new Dictionary<string, object> { { "id", i.Guid } } };
        if (i.Type == "episode") { d["grandparentTitle"] = i.Show; d["grandparentRatingKey"] = "200"; d["parentIndex"] = i.Season; d["index"] = i.Ep; }
        if (i.Views > 0) d["viewCount"] = i.Views;
        if (i.Offset > 0) d["viewOffset"] = i.Offset;
        if (i.Last > 0) d["lastViewedAt"] = i.Last;
        return d;
    }
    void Loop() {
        var js = new JavaScriptSerializer();
        while (l.IsListening) {
            HttpListenerContext c;
            try { c = l.GetContext(); } catch { return; }
            try {
                var q = c.Request.QueryString; string p = c.Request.Url.AbsolutePath; object mc = null; int code = 200;
                if (c.Request.Headers["X-Plex-Token"] != Token) code = 401;
                else if (p == "/") mc = new Dictionary<string, object> { { "friendlyName", "Test Plex" }, { "version", "1.43.0-test" } };
                else if (p == "/library/sections") mc = new Dictionary<string, object> { { "Directory", new object[] {
                    new Dictionary<string, object> { { "key", "1" }, { "title", "Films" }, { "type", "movie" } },
                    new Dictionary<string, object> { { "key", "2" }, { "title", "TV" }, { "type", "show" } } } } };
                else if (p.StartsWith("/library/sections/")) {
                    string type = q["type"]; var list = new List<object>();
                    if (type == "2") list.Add(new Dictionary<string, object> { { "ratingKey", "200" }, { "title", "Harbour Lights" }, { "type", "show" } });
                    else foreach (var i in Items.Values) if ((type == "1" && i.Type == "movie" && p.Contains("/1/")) || (type == "4" && i.Type == "episode" && p.Contains("/2/"))) list.Add(Meta(i));
                    mc = new Dictionary<string, object> { { "totalSize", list.Count }, { "Metadata", list.ToArray() } };
                } else if (p.StartsWith("/library/metadata/")) {
                    It i; if (Items.TryGetValue(p.Substring(18), out i)) mc = new Dictionary<string, object> { { "Metadata", new object[] { Meta(i) } } }; else code = 404;
                } else if (p.StartsWith("/:/")) {
                    It i; if (!Items.TryGetValue(q["key"] ?? "", out i) || q["identifier"] != "com.plexapp.plugins.library") code = 400;
                    else {
                        lock (Writes) Writes.Add(p + " " + i.Id);
                        if (p == "/:/scrobble") { i.Views++; i.Offset = 0; i.Last = Now(); }
                        else if (p == "/:/unscrobble") { i.Views = 0; i.Offset = 0; }
                        else if (p == "/:/progress") { i.Offset = long.Parse(q["time"]); i.Last = Now(); }
                        else code = 404;
                    }
                } else code = 404;
                c.Response.StatusCode = code;
                byte[] b = Encoding.UTF8.GetBytes(mc == null ? "" : js.Serialize(new Dictionary<string, object> { { "MediaContainer", mc } }));
                c.Response.ContentType = "application/json"; c.Response.ContentLength64 = b.Length;
                c.Response.OutputStream.Write(b, 0, b.Length);
            } catch { c.Response.StatusCode = 500; }
            finally { try { c.Response.Close(); } catch { } }
        }
    }
}
'@

$script:Fails = 0; $script:Passes = 0
function Assert-That([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { $script:Passes++; Write-Output "PASS  $Name" } else { $script:Fails++; Write-Output "FAIL  $Name $(if ($Got) { "(got: $Got)" })" }
}

$plex = New-Object FakePlex $PlexPort
try {
    # --- Connect ---
    $clients = @()
    $pc = New-Object Wss.PlexClient; $pc.Url = "http://127.0.0.1:$PlexPort"; $pc.Secret = $plex.Token
    $t = $pc.Test(); foreach ($l in $t.Libraries) { $pc.Libraries.Add($l.Id) }
    Assert-That 'Plex test finds two libraries' ($t.Libraries.Count -eq 2) $t.Libraries.Count
    $clients += $pc
    foreach ($x in @(@{ J = $true; U = $JellyfinUrl; K = $JellyfinKey }, @{ J = $false; U = $EmbyUrl; K = $EmbyKey })) {
        $c = New-Object Wss.EmbyClient $x.J; $c.Url = $x.U; $c.Secret = $x.K
        $t = $c.Test()
        $c.UserId = ($t.Users | Select-Object -First 1).Id
        $t = $c.Test(); foreach ($l in $t.Libraries) { $c.Libraries.Add($l.Id) }
        Assert-That "$($c.Kind) test: version $($t.Version), user, 2 libraries" ($t.Version -and $c.UserId -and $t.Libraries.Count -eq 2) "$($t.Version) $($t.Libraries.Count)"
        if ($x.J) { Assert-That 'Jellyfin uses the newer calls' $c.NewApi }
        $clients += $c
    }
    $byKind = @{}; foreach ($c in $clients) { $byKind[$c.Kind] = $c }

    function Read-All {
        $j = New-Object Wss.Job
        foreach ($c in $clients) { $j.Clients.Add($c) }
        $j.Run()
        if ($j.Errors.Count) { throw ($j.Errors -join '; ') }
        return $j
    }
    function Find-Copy($Job, [string]$Server, [string]$Title, [int]$Ep = 0) {
        @($Job.Items | Where-Object { $_.Server -eq $Server -and $(if ($Ep) { $_.Kind -eq 'Episode' -and $_.Episode -eq $Ep } else { $_.Kind -eq 'Film' -and $_.Title -eq $Title }) })[0]
    }
    function Get-States($Job) {
        $s = @{}; foreach ($i in $Job.Items) { $s["$($i.Server)|$($i.Id)"] = "$($i.Watched)|$([math]::Round($i.PosMs / 1000))" }; return $s
    }

    # --- Starting state (made-up viewing) ---
    $first = Read-All
    Assert-That 'read 5 items from each server' ((@($first.Items | Where-Object Server -eq 'Plex').Count -eq 5) -and (@($first.Items | Where-Object Server -eq 'Emby').Count -eq 5) -and (@($first.Items | Where-Object Server -eq 'Jellyfin').Count -eq 5)) $first.Items.Count
    Assert-That 'everything matched (5 titles, each on 3 servers)' ($first.Entries.Count -eq 5 -and -not @($first.Entries | Where-Object { $_.OnServers -lt 3 }).Count) (($first.Entries | ForEach-Object { "$($_.Title)=$($_.OnServers)" }) -join ', ')
    # Clean slate on Emby and Jellyfin (a rerun may find old state), then the made-up viewing.
    $none = New-Object Wss.State; $none.Has = $true
    foreach ($i in $first.Items | Where-Object { $_.Server -ne 'Plex' }) { $c = $byKind[$i.Server]; $c.Set($i.Id, $false, 0, $null, $c.Get($i.Id)) }
    $plex.Items['101'].Views = 1; $plex.Items['101'].Last = [DateTimeOffset]::UtcNow.AddDays(-2).ToUnixTimeSeconds()   # Nosferatu watched on Plex
    $plex.Items['102'].Offset = 240000; $plex.Items['102'].Last = [DateTimeOffset]::UtcNow.AddDays(-1).ToUnixTimeSeconds()   # The General stopped at 4:00 on Plex
    $plex.Items['201'].Views = 1; $plex.Items['201'].Last = [DateTimeOffset]::UtcNow.AddDays(-3).ToUnixTimeSeconds()   # Episode 1 watched on Plex
    $jf = $byKind['Jellyfin']; $em = $byKind['Emby']
    $d = Find-Copy $first 'Jellyfin' 'Detour'; $jf.Set($d.Id, $true, 0, [datetime]::UtcNow.AddHours(-5), $jf.Get($d.Id))      # Detour watched on Jellyfin
    $e2 = Find-Copy $first 'Emby' '' 2; $em.Set($e2.Id, $false, 180000, [datetime]::UtcNow.AddHours(-2), $em.Get($e2.Id))     # Episode 2 stopped at 3:00 on Emby
    # A favourite on Jellyfin, to check the sync keeps it.
    $nj = Find-Copy $first 'Jellyfin' 'Nosferatu'
    $h = @{ Authorization = "MediaBrowser Client=`"WSS-Test`", Device=`"test`", DeviceId=`"wss-test`", Version=`"1.0`", Token=`"$JellyfinKey`"" }
    Invoke-RestMethod "$JellyfinUrl/UserFavoriteItems/$($nj.Id)?userId=$($jf.UserId)" -Method Post -Headers $h | Out-Null

    $start = Read-All
    $before = Get-States $start
    Assert-That 'starting state set' ((Find-Copy $start 'Jellyfin' 'Detour').Watched -and (Find-Copy $start 'Emby' '' 2).PosMs -eq 180000 -and (Find-Copy $start 'Plex' 'The General').PosMs -eq 240000)

    # --- Sync ---
    $plan = [Wss.Planner]::Plan($start.Entries, [string[]]@('Plex', 'Emby', 'Jellyfin'), 'recent', 'Plex', $true, $false)
    Assert-That 'plan: 10 changes' ($plan.Count -eq 10) (($plan | ForEach-Object { "$($_.Server) $($_.Title) $($_.ToWatched) $($_.ToPosMs)" }) -join '; ')
    $hist = Join-Path $env:TEMP "wss-server-test-$PID.json"
    $apply = New-Object Wss.Job
    $apply.Mode = 'apply'; $apply.HistoryPath = $hist; $apply.Rule = 'recent'
    foreach ($c in $clients) { $apply.Clients.Add($c) }
    foreach ($c in $plan) { $apply.Changes.Add($c) }
    $apply.Run()
    Assert-That 'sync: every change made and checked' ($apply.Good -eq 10 -and $apply.Bad -eq 0) "$($apply.Good) good, $($apply.Bad) bad: $(($plan | Where-Object StatusTone -eq 'Bad' | ForEach-Object { "$($_.Server) $($_.Title): $($_.Status)" }) -join '; ') $($apply.Log -join ' | ')"
    $after = Read-All
    $plan2 = [Wss.Planner]::Plan($after.Entries, [string[]]@('Plex', 'Emby', 'Jellyfin'), 'recent', 'Plex', $true, $false)
    Assert-That 'after the sync, all three agree' ($plan2.Count -eq 0) (($plan2 | ForEach-Object { "$($_.Server) $($_.Title) $($_.Action)" }) -join '; ')
    foreach ($s in 'Plex', 'Emby', 'Jellyfin') {
        Assert-That "$s`: Nosferatu, Detour, episode 1 watched" ((Find-Copy $after $s 'Nosferatu').Watched -and (Find-Copy $after $s 'Detour').Watched -and (Find-Copy $after $s '' 1).Watched)
        $g = (Find-Copy $after $s 'The General').PosMs; $e = (Find-Copy $after $s '' 2).PosMs
        Assert-That "$s`: The General at 4:00, episode 2 at 3:00" ([math]::Abs($g - 240000) -le 1000 -and [math]::Abs($e - 180000) -le 1000) "$g, $e"
    }
    $fav = Invoke-RestMethod "$JellyfinUrl/UserItems/$($nj.Id)/UserData?userId=$($jf.UserId)" -Headers $h
    Assert-That 'Jellyfin favourite kept' ([bool]$fav.IsFavorite)

    # --- Undo ---
    $snap = Get-Content -LiteralPath $hist -Raw | ConvertFrom-Json
    $undo = New-Object Wss.Job
    $undo.Mode = 'apply'; $undo.HistoryKind = 'undo'; $undo.HistoryPath = "$hist.undo.json"; $undo.UndoOf = $hist
    foreach ($c in $clients) { $undo.Clients.Add($c) }
    foreach ($x in $snap.Changes) {
        $c = New-Object Wss.Change
        $c.Title = $x.Title; $c.Server = $x.Server; $c.ItemId = $x.Id; $c.ToWatched = [bool]$x.Before.Watched; $c.ToPosMs = [long]$x.Before.PosMs
        $undo.Changes.Add($c)
    }
    $undo.Run()
    Assert-That 'undo: every change put back' ($undo.Good -eq 10 -and $undo.Bad -eq 0) "$($undo.Good) good, $($undo.Bad) bad $($undo.Log -join ' | ')"
    $back = Get-States (Read-All)
    $diff = @($before.Keys | Where-Object { $before[$_] -ne $back[$_] } | ForEach-Object { "$_ $($before[$_]) -> $($back[$_])" })
    Assert-That 'after undo, every server is as it was' ($diff.Count -eq 0) ($diff -join '; ')
    Remove-Item -LiteralPath $hist, "$hist.undo.json" -ErrorAction SilentlyContinue

    # --- Read-only mode writes nothing ---
    [Wss.Client]::ReadOnly = $true
    $n = $plex.Writes.Count
    foreach ($s in 'Plex', 'Emby', 'Jellyfin') {
        $i = Find-Copy $start $s 'The General'
        try { $byKind[$s].Set($i.Id, $true, 0, $null, $byKind[$s].Get($i.Id)); Assert-That "read-only refuses $s" $false }
        catch { Assert-That "read-only refuses $s" ($_.Exception.Message -like '*Read-only:*') $_.Exception.Message }
    }
    Assert-That 'read-only: pretend Plex saw no writes' ($plex.Writes.Count -eq $n)
    [Wss.Client]::ReadOnly = $false
} finally {
    $plex.Stop()
}

Write-Output ''
Write-Output "$script:Passes passed, $script:Fails failed"
if ($script:Fails) { exit 1 }
