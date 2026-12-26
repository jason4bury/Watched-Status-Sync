<#
.SYNOPSIS
    Tests Watched Status Sync's engine: matching titles across servers, the three rules, the
    never-un-watch rule, Plex guid reading, and a whole sync and undo against the pretend servers.

.DESCRIPTION
    Loads the engine's C# from src\Watched-Status-Sync.ps1 (the same text the app uses) and checks it with
    made-up titles only. No real server is ever reached. Prints PASS/FAIL lines; exit code 1 on any failure.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\Test-Engine.ps1

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$text = [IO.File]::ReadAllText((Join-Path $root 'src\Watched-Status-Sync.ps1'))
if ($text -notmatch "(?s)\`$script:EngineSource = @'\r?\n(.*?)\r?\n'@") { throw "Couldn't find the engine in the script." }
if (-not ('Wss.Entry' -as [type])) { Add-Type -TypeDefinition $Matches[1] -ReferencedAssemblies System.Web.Extensions, System.Security }
[Wss.Client]::TestMode = $true

$script:Fails = 0; $script:Passes = 0
function Assert-That([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { $script:Passes++; Write-Output "PASS  $Name" } else { $script:Fails++; Write-Output "FAIL  $Name $(if ($Got) { "(got: $Got)" })" }
}

function New-Item2 {
    param([string]$Server, [string]$Id, [string]$Title, [int]$Year, [string]$Imdb = '', [string]$Tmdb = '', [bool]$Watched = $false, [long]$Pos = 0, [int]$Days = -1,
          [string]$Show = '', [int]$Season = -1, [int]$Episode = -1, [string]$STvdb = '', [string]$Kind = 'Film')
    $i = New-Object Wss.RawItem
    $i.Server = $Server; $i.Id = $Id; $i.Title = $Title; $i.Year = $Year; $i.Imdb = $Imdb; $i.Tmdb = $Tmdb; $i.Watched = $Watched; $i.PosMs = $Pos; $i.DurMs = 5400000
    if ($Days -ge 0) { $i.Last = [datetime]::UtcNow.AddDays(-$Days) }
    if ($Show) { $i.Kind = 'Episode'; $i.Show = $Show; $i.Season = $Season; $i.Episode = $Episode; $i.STvdb = $STvdb } else { $i.Kind = $Kind }
    return $i
}

# --- Matching ---
$items = [Wss.RawItem[]]@(
    (New-Item2 Plex p1 'Nosferatu' 1922 -Imdb 'tt0013442')
    (New-Item2 Emby e1 'Nosferatu (Restored)' 1922 -Imdb 'tt0013442')          # same IMDb, other name
    (New-Item2 Jellyfin j1 'The Kid' 1921 -Tmdb '10098')
    (New-Item2 Plex p2 'Kid' 1921 -Tmdb '10098')                               # by TMDb
    (New-Item2 Emby e2 'His Girl Friday!' 1940)                                # by title + year
    (New-Item2 Jellyfin j2 'his girl friday' 1940)
    (New-Item2 Plex p3 'His Girl Friday' 1941)                                 # another year: not the same
    (New-Item2 Plex p4 'Harbour Lights ep' 0 -Show 'Harbour Lights' -Season 1 -Episode 2 -STvdb '111')
    (New-Item2 Emby e4 'Ep 2' 0 -Show 'Harbour Lights (UK)' -Season 1 -Episode 2 -STvdb '111')   # by the show's TVDb
    (New-Item2 Jellyfin j4 'Ep 2' 0 -Show 'The Harbour Lights' -Season 1 -Episode 2)             # by show title + SxxEyy ("The" left off)
    (New-Item2 Jellyfin j5 'Ep 3' 0 -Show 'Harbour Lights' -Season 1 -Episode 3)
)
$entries = [Wss.Matcher]::Match($items)
$find = { param($id) @($entries | Where-Object { @($_.Copies.Values | ForEach-Object { $_ } | Where-Object { $_.Id -eq $id }).Count })[0] }
Assert-That 'films match by IMDb' ((& $find 'p1') -eq (& $find 'e1'))
Assert-That 'films match by TMDb' ((& $find 'j1') -eq (& $find 'p2'))
Assert-That 'films match by title and year (case, punctuation)' ((& $find 'e2') -eq (& $find 'j2'))
Assert-That 'a different year is not the same film' ((& $find 'e2') -ne (& $find 'p3'))
Assert-That "episodes match by the show's TVDb + SxxEyy" ((& $find 'p4') -eq (& $find 'e4'))
Assert-That 'episodes match by show title + SxxEyy (no "The")' ((& $find 'p4') -eq (& $find 'j4'))
Assert-That 'another episode is not the same' ((& $find 'j5') -ne (& $find 'p4'))
Assert-That 'entry count' ($entries.Count -eq 6) $entries.Count
Assert-That 'films sort before episodes' ($entries[0].Kind -eq 'Film' -and $entries[$entries.Count - 1].Kind -eq 'Episode')

# --- Plex guids ---
$imdb = ''; $tmdb = ''; $tvdb = ''
[Wss.PlexClient]::TakeGuid('imdb://tt0063350', [ref]$imdb, [ref]$tmdb, [ref]$tvdb)
[Wss.PlexClient]::TakeGuid('com.plexapp.agents.themoviedb://10331?lang=en', [ref]$imdb, [ref]$tmdb, [ref]$tvdb)
[Wss.PlexClient]::TakeGuid('com.plexapp.agents.thetvdb://76290/1/2?lang=en', [ref]$imdb, [ref]$tmdb, [ref]$tvdb)
[Wss.PlexClient]::TakeGuid('plex://movie/5d776', [ref]$imdb, [ref]$tmdb, [ref]$tvdb)
Assert-That 'Plex guids: imdb, legacy tmdb and tvdb' ($imdb -eq 'tt0063350' -and $tmdb -eq '10331' -and $tvdb -eq '76290') "$imdb $tmdb $tvdb"

# --- The rules ---
function Get-Plan([object[]]$Raw, [string]$Rule, [string]$Master = 'Plex', [bool]$CopyPos = $true, [bool]$Unwatch = $false) {
    $e = [Wss.Matcher]::Match([Wss.RawItem[]]$Raw)
    return @([Wss.Planner]::Plan($e, [string[]]@('Plex', 'Emby', 'Jellyfin'), $Rule, $Master, $CopyPos, $Unwatch))
}
# Watched on Plex 10 days ago; part-watched on Emby yesterday; not watched on Jellyfin.
$set = @(
    (New-Item2 Plex a1 'Detour' 1945 -Watched $true -Days 10)
    (New-Item2 Emby a2 'Detour' 1945 -Pos 1800000 -Days 1)
    (New-Item2 Jellyfin a3 'Detour' 1945)
)
$p = Get-Plan $set 'recent'
Assert-That 'recent: Emby (played last) wins: Jellyfin gets the resume point' (@($p | Where-Object { $_.Server -eq 'Jellyfin' -and -not $_.ToWatched -and $_.ToPosMs -eq 1800000 }).Count -eq 1) (($p | ForEach-Object { "$($_.Server):$($_.Action)" }) -join '; ')
Assert-That 'recent: Plex is NOT un-watched (Allow un-watching off)' (-not @($p | Where-Object { $_.Server -eq 'Plex' }).Count)
$p = Get-Plan $set 'recent' -Unwatch $true
Assert-That 'recent + allow un-watching: Plex is un-watched to the resume point' (@($p | Where-Object { $_.Server -eq 'Plex' -and -not $_.ToWatched -and $_.ToPosMs -eq 1800000 }).Count -eq 1)
$p = Get-Plan $set 'anywhere' -Unwatch $true
Assert-That 'anywhere: Emby and Jellyfin marked watched' (@($p | Where-Object { $_.ToWatched }).Count -eq 2 -and $p.Count -eq 2) (($p | ForEach-Object { "$($_.Server):$($_.Action)" }) -join '; ')
$p = Get-Plan $set 'master' 'Jellyfin' -Unwatch $false
Assert-That 'master Jellyfin (not watched), un-watching off: nothing changes' ($p.Count -eq 0) $p.Count
$p = Get-Plan $set 'master' 'Jellyfin' -Unwatch $true
Assert-That 'master Jellyfin + allow un-watching: Plex un-watched, Emby resume point cleared' ($p.Count -eq 2 -and @($p | Where-Object { $_.Server -eq 'Emby' -and $_.ToPosMs -eq 0 }).Count -eq 1)
$p = Get-Plan $set 'recent' -CopyPos $false
Assert-That 'positions off: no resume point copied' ($p.Count -eq 0) $p.Count
# Within 30 seconds counts as the same.
$p = Get-Plan @((New-Item2 Plex b1 'Charade' 1963 -Pos 600000 -Days 1), (New-Item2 Emby b2 'Charade' 1963 -Pos 620000 -Days 2)) 'recent'
Assert-That 'resume points 20 s apart: no change' ($p.Count -eq 0)
# Only on one server: nothing planned.
$p = Get-Plan @((New-Item2 Plex c1 'Metropolis' 1927 -Watched $true -Days 3)) 'anywhere'
Assert-That 'on one server only: nothing to do' ($p.Count -eq 0)
# No dates at all: watched anywhere counts for "recent" too.
$p = Get-Plan @((New-Item2 Plex d1 'The General' 1926 -Watched $true), (New-Item2 Emby d2 'The General' 1926)) 'recent'
Assert-That 'recent with no dates: watched wins' ($p.Count -eq 1 -and $p[0].ToWatched)
# Two copies on one server: both are changed.
$p = Get-Plan @((New-Item2 Plex f1 'Reefer Madness' 1936 -Watched $true -Days 2), (New-Item2 Emby f2 'Reefer Madness' 1936), (New-Item2 Emby f3 'Reefer Madness' 1936)) 'recent'
Assert-That 'two copies on Emby: both marked watched' ($p.Count -eq 2)

# --- A whole sync and undo on the pretend servers ---
[Wss.DemoClient]::Reset()
$job = New-Object Wss.Job
foreach ($n in 'Plex', 'Emby', 'Jellyfin') { $c = New-Object Wss.DemoClient $n; $c.Libraries.Add('films'); $c.Libraries.Add('tv'); $job.Clients.Add($c) }
$job.Run()
Assert-That 'demo read: no errors' ($job.Errors.Count -eq 0) ($job.Errors -join '; ')
$plan = [Wss.Planner]::Plan($job.Entries, [string[]]@('Plex', 'Emby', 'Jellyfin'), 'recent', 'Plex', $true, $false)
Assert-That 'demo: changes planned' ($plan.Count -gt 5) $plan.Count
Assert-That 'demo: nothing un-watched' (-not @($plan | Where-Object { $_.Before.Watched -and -not $_.ToWatched }).Count)
$hist = Join-Path $env:TEMP "wss-engine-test-$PID.json"
$apply = New-Object Wss.Job
$apply.Mode = 'apply'; $apply.HistoryPath = $hist; $apply.Rule = 'recent'
foreach ($c in $job.Clients) { $apply.Clients.Add($c) }
foreach ($c in $plan) { $apply.Changes.Add($c) }
$apply.Run()
Assert-That 'demo sync: all changed' ($apply.Good -eq $plan.Count -and $apply.Bad -eq 0) "$($apply.Good) good, $($apply.Bad) bad"
$h = Get-Content -LiteralPath $hist -Raw | ConvertFrom-Json
Assert-That 'snapshot written with before and after' ($h.Finished -and @($h.Changes).Count -eq $plan.Count -and $null -ne $h.Changes[0].Before.Watched)
$again = New-Object Wss.Job
foreach ($c in $job.Clients) { $again.Clients.Add($c) }
$again.Run()
$plan2 = [Wss.Planner]::Plan($again.Entries, [string[]]@('Plex', 'Emby', 'Jellyfin'), 'recent', 'Plex', $true, $false)
Assert-That 'after the sync, nothing more to do' ($plan2.Count -eq 0) (($plan2 | ForEach-Object { "$($_.Title) $($_.Server) $($_.Action)" }) -join '; ')
# Undo: put every change back.
$undo = New-Object Wss.Job
$undo.Mode = 'apply'; $undo.HistoryKind = 'undo'; $undo.HistoryPath = "$hist.undo.json"; $undo.UndoOf = $hist
foreach ($c in $job.Clients) { $undo.Clients.Add($c) }
foreach ($d in $h.Changes) {
    $c = New-Object Wss.Change
    $c.Title = $d.Title; $c.Server = $d.Server; $c.ItemId = $d.Id; $c.ToWatched = [bool]$d.Before.Watched; $c.ToPosMs = [long]$d.Before.PosMs
    $undo.Changes.Add($c)
}
$undo.Run()
Assert-That 'undo: all put back' ($undo.Good -eq $plan.Count -and $undo.Bad -eq 0) "$($undo.Good) good, $($undo.Bad) bad"
$back = New-Object Wss.Job
foreach ($c in $job.Clients) { $back.Clients.Add($c) }
$back.Run()
$was = @{}; foreach ($i in $job.Items) { $was[$i.Id] = "$($i.Watched)|$($i.PosMs)" }
$diff = @($back.Items | Where-Object { $was[$_.Id] -ne "$($_.Watched)|$($_.PosMs)" } | ForEach-Object { "$($_.Server) $($_.Title)" })
Assert-That 'after undo, every title is watched / stopped where it was before' ($diff.Count -eq 0 -and $back.Items.Count -eq $job.Items.Count) ($diff -join '; ')
Assert-That 'the undone snapshot is marked Undone' ([bool](Get-Content -LiteralPath $hist -Raw | ConvertFrom-Json).Undone)
Remove-Item -LiteralPath $hist, "$hist.undo.json" -ErrorAction SilentlyContinue

# --- Test mode refuses other computers ---
$pc = New-Object Wss.PlexClient
$pc.Url = 'http://192.0.2.10:32400'; $pc.Secret = 'x'
try { [void]$pc.Test(); Assert-That 'test mode refuses other computers' $false } catch { Assert-That 'test mode refuses other computers' ($_.Exception.Message -like '*only talk to servers on this PC*') $_.Exception.Message }

Write-Output ''
Write-Output "$script:Passes passed, $script:Fails failed"
if ($script:Fails) { exit 1 }
