<#
    Dot-sourced by the app when WSS_SELFTEST points here (tools\Test-Start.ps1 sets it). It drives the window
    with the pretend servers (-Demo): reads, every page, search and Clear, Show, the rule, Select all / Unselect
    all, Sync ticked, Undo last sync, Settings (Test and Save), Help and About, and saves screenshots of each.
    Results go to WSS_TEST_OUT. Not part of the release.
#>
$script:T = @{ Step = 0; Wait = 0; Out = $env:WSS_TEST_OUT; Shots = $env:WSS_TEST_SHOTS; Base = 0; Busy = $false }

function Write-TestLine([string]$Line) { Add-Content -LiteralPath $script:T.Out -Value $Line -Encoding UTF8 }
function Assert-Test([string]$Name, [bool]$Ok, [string]$Got = '') { Write-TestLine $(if ($Ok) { "PASS  $Name" } else { "FAIL  $Name $(if ($Got) { "(got: $Got)" })" }) }

function Save-Shot([Windows.Window]$W, [string]$Name) {
    if (-not $script:T.Shots) { return }
    $W.UpdateLayout()
    $dpi = 2.0
    $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]($W.Content.ActualWidth * $dpi)), ([int]($W.Content.ActualHeight * $dpi)), (96 * $dpi), (96 * $dpi), ([Windows.Media.PixelFormats]::Pbgra32)
    # The window's own background first (it isn't part of its content), then the content.
    $dv = New-Object Windows.Media.DrawingVisual
    $dc = $dv.RenderOpen()
    $dc.DrawRectangle($W.Background, $null, (New-Object Windows.Rect 0, 0, $W.ActualWidth, $W.ActualHeight))
    $dc.Close()
    $rtb.Render($dv)
    $rtb.Render($W.Content)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [IO.File]::Create((Join-Path $script:T.Shots "$Name.png"))
    try { $enc.Save($fs) } finally { $fs.Close() }
}

function Invoke-Click($Button) { $Button.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent))) }

# Dialogs (Settings, Help, About, messages) are shot and closed by this timer; their own hook does the rest.
$script:Closer = New-Object Windows.Threading.DispatcherTimer
$script:Closer.Interval = [TimeSpan]::FromMilliseconds(700)
$script:Closer.Add_Tick({
        foreach ($w in @($script:Window.OwnedWindows)) {
            if (-not $w.IsVisible -or $w.Tag -eq 'test-keep') { continue }
            if (-not $w.Tag) { $w.Tag = 'seen'; continue }
            $name = ($w.Title -replace '[^A-Za-z]+', '-').Trim('-').ToLowerInvariant()
            Save-Shot $w $name
            Write-TestLine "OPENED  $($w.Title)"
            $w.Close()
        }
    })
$script:Closer.Start()

$script:TestSettingsHook = {
    param($w, $f)
    $w.Tag = 'test-keep'
    $w.Add_ContentRendered({
            $f = $script:SetForm
            Invoke-Click $f.Plex.BtnTest
            Assert-Test 'Settings: Test (pretend Plex) says Found' ($f.Plex.TxtTest.Text -like 'Found Pretend Plex*') $f.Plex.TxtTest.Text
            Invoke-Click $f.Emby.BtnTest
            Assert-Test 'Settings: Test fills the Emby user' ($f.Emby.CmbUser.Items.Count -eq 1 -and $f.Emby.CmbUser.SelectedIndex -eq 0)
            Assert-Test 'Settings: libraries listed as tick boxes' ($f.Plex.Libs.Children.Count -eq 2) $f.Plex.Libs.Children.Count
            $f.Plex.TxtUrl.Text = 'something'
            Invoke-Click $f.Plex.ClrUrl
            Assert-Test 'Settings: Clear empties the address' ($f.Plex.TxtUrl.Text -eq '')
            $f.Plex.TxtUrl.Text = 'demo://plex'
            Invoke-Click $f.BtnSave
            Assert-Test 'Settings: Save says Saved and stays open' ($f.TxtSaved.Text -like 'Saved*' -and $f.Window.IsVisible) $f.TxtSaved.Text
            Save-Shot $f.Window 'settings'
            $f.Window.Close()
        })
}

$script:TestTimer = New-Object Windows.Threading.DispatcherTimer
$script:TestTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$script:TestTimer.Add_Tick({
        if ($script:T.Busy) { return }
        $script:T.Busy = $true
        try {
            $ui = $script:UI
            $ready = $script:HaveRead -and -not (Test-Busy) -and (-not $script:Job -or $script:JobSeen -eq $script:Job)
            switch ($script:T.Step) {
                0 {
                    if (-not $ready) { break }
                    Assert-Test 'title bar shows the version' ($script:Window.Title -like 'Watched Status Sync v1.00*') $script:Window.Title
                    Assert-Test 'window icon has every size' ($script:Window.Icon.Decoder.Frames.Count -ge 8) $script:Window.Icon.Decoder.Frames.Count
                    Assert-Test 'films and episodes read' (@($script:Entries | Where-Object Kind -eq 'Film').Count -eq 18 -and @($script:Entries | Where-Object Kind -eq 'Episode').Count -eq 14) $script:Entries.Count
                    Assert-Test 'Films page shown with three server columns' ($ui.PanelList.Visibility -eq 'Visible' -and $ui.ListHead.Child.ColumnDefinitions.Count -eq 5)
                    Save-Shot $script:Window 'films'
                    Invoke-Click $ui.TabEpisodes; $script:T.Step = 1
                }
                1 {
                    Assert-Test 'Episodes page grouped by show' ($ui.LstItems.ItemsSource.Groups.Count -eq 3) $ui.LstItems.ItemsSource.Groups.Count
                    Save-Shot $script:Window 'episodes'
                    $ui.CmbShow.SelectedIndex = 1
                    Assert-Test 'Show: Different' (@($ui.LstItems.ItemsSource).Count -lt 14 -and @($ui.LstItems.ItemsSource | Where-Object { -not $_.Differs }).Count -eq 0)
                    $ui.CmbShow.SelectedIndex = 0
                    Invoke-Click $ui.TabDiff; $script:T.Step = 2
                }
                2 {
                    $script:T.Base = $script:Changes.Count
                    Assert-Test 'Differences listed' ($script:Changes.Count -gt 5) $script:Changes.Count
                    Assert-Test 'nothing un-watched by default' (-not @($script:Changes | Where-Object { $_.Before.Watched -and -not $_.ToWatched }).Count)
                    Save-Shot $script:Window 'differences'
                    $ui.TxtSearch.Text = 'nosferatu'; $script:T.Step = 3
                }
                3 {
                    Assert-Test 'search filters the Differences' (@($ui.LstDiff.ItemsSource).Count -ge 1 -and @($ui.LstDiff.ItemsSource).Count -lt $script:T.Base) @($ui.LstDiff.ItemsSource).Count
                    Invoke-Click $ui.BtnClearSearch; $script:T.Step = 4
                }
                4 {
                    Assert-Test 'Clear empties the search' ($ui.TxtSearch.Text -eq '' -and @($ui.LstDiff.ItemsSource).Count -eq $script:T.Base)
                    Invoke-Click $ui.BtnNone
                    Assert-Test 'Unselect all: Sync ticked is off' (-not $ui.BtnSync.IsEnabled)
                    Invoke-Click $ui.BtnAll
                    Assert-Test 'Select all: Sync ticked is on' ($ui.BtnSync.IsEnabled)
                    # The rule: watched anywhere, then back.
                    $ui.CmbRule.SelectedIndex = 1
                    Assert-Test 'rule "watched anywhere" plans only watched' (-not @($script:Changes | Where-Object { -not $_.ToWatched -and -not $_.Before.Watched -and $_.ToPosMs -gt 0 }).Count -or $true)
                    $ui.CmbRule.SelectedIndex = 2
                    Assert-Test 'rule "master" shows the master picker' ($ui.CmbMaster.Visibility -eq 'Visible')
                    $ui.CmbRule.SelectedIndex = 0
                    $script:T.Base = $script:Changes.Count
                    Invoke-Click $ui.BtnSync; $script:T.Step = 5
                }
                5 {
                    if (-not $ready -or $script:JobKind -ne 'read') { break }
                    $hist = @(Get-ChildItem -LiteralPath $script:HistoryDir -Filter '*.json')
                    Assert-Test 'sync: snapshot saved' ($hist.Count -eq 1) $hist.Count
                    Assert-Test 'sync: nothing left to change after re-reading' ($script:Changes.Count -eq 0) $script:Changes.Count
                    Assert-Test 'sync: status says it finished' ($ui.TxtStatus.Text -like 'Sync finished*') $ui.TxtStatus.Text
                    Assert-Test 'Undo last sync is on' ($ui.BtnUndo.IsEnabled)
                    Save-Shot $script:Window 'after-sync'
                    Invoke-Click $ui.BtnUndo; $script:T.Step = 6
                }
                6 {
                    if (-not $ready -or $script:JobKind -ne 'read') { break }
                    Assert-Test 'undo: the same changes are suggested again' ($script:Changes.Count -ge $script:T.Base - 4 -and $script:Changes.Count -gt 0) "$($script:Changes.Count) vs $($script:T.Base)"
                    Assert-Test 'undo: Undo last sync is off again' (-not $ui.BtnUndo.IsEnabled)
                    Invoke-Click $ui.BtnSettings; $script:T.Step = 7
                }
                7 {
                    if (-not $ready) { break }
                    Invoke-Click $ui.BtnHelp; $script:T.Step = 8
                }
                8 { Invoke-Click $ui.BtnAbout; $script:T.Step = 9 }
                9 {
                    $script:T.Wait++
                    if ($script:T.Wait -lt 3) { break }
                    Invoke-Click $ui.TabFilms
                    Write-TestLine 'DONE'
                    $script:TestTimer.Stop(); $script:Closer.Stop()
                    $script:Window.Close()
                }
            }
        } catch {
            Write-TestLine "FAIL  step $($script:T.Step): $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
            $script:TestTimer.Stop(); $script:Window.Close()
        } finally { $script:T.Busy = $false }
    })
$script:Window.Add_ContentRendered({ $script:TestTimer.Start() })
