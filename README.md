<p align="center">
  <img src="assets/Watched-Status-Sync.png" alt="Watched Status Sync icon" width="128">
</p>

# Watched Status Sync

Keep what you've watched, and where you stopped, the same in Plex, Emby and Jellyfin.

![Version](https://img.shields.io/badge/version-v1.00-blue) ![Platform](https://img.shields.io/badge/platform-Windows-0078D6) ![PowerShell](https://img.shields.io/badge/PowerShell-5.1-5391FE) ![Licence](https://img.shields.io/badge/licence-MIT-green) ![Last commit](https://img.shields.io/github/last-commit/jason4bury/Watched-Status-Sync)

## ✨ Features

Watched Status Sync is a PowerShell/WPF app for Windows. If you have the same films and TV shows on two or three media servers, it reads which ones you've watched (and where you stopped in the part-watched ones) on each server, shows you where they differ, and copies the status across when you say so. Nothing on a server changes until you click **Sync ticked**.

- **Reads two or three servers**: Plex, Emby and Jellyfin, each with its own address, token or API key, and (for Emby and Jellyfin) whose status to use. You choose which libraries count.
- **Finds the same title on each server**: films by IMDb id, then TMDb id, then title and year; episodes by the show's TVDb, TMDb or IMDb id with the season and episode number, then by the show's name and SxxEyy. It says how many titles are on one server only (not matched).
- **Films and Episodes pages**: a row for each title with a column for each server: a tick and the date for watched, a bar and the time for part-watched, an empty circle for not watched, and a dash where that server hasn't got it. Episodes are grouped by show. Search (with Clear) and Show: All, Different, or On one server only.
- **Differences page**: every change it would make, with why ("Emby (played last): stopped at 22:17"), a tick box on each, **Select all**, **Unselect all** and **Sync ticked**. A bar shows how it's going, and each row says how it went (changed, or failed and why).
- **Who wins**: **Most recently played wins** (the default), **Watched anywhere counts as watched**, or **Use one server as the master**. **Copy part-watched positions too** is on by default.
- **Never un-watches by mistake**: nothing is ever marked not watched unless the rule says so *and* you've switched on **Allow un-watching** (off by default).
- **Undo last sync**: before each sync, how every changed title was is saved, so **Undo last sync** puts it back.
- **Keeps the rest**: on Emby and Jellyfin it only changes the watched status and resume point; favourites, ratings and play counts are left as they are.
- **Every day, if you want**: Settings can make a Windows scheduled task that syncs by itself at a time you pick (off until you tick it, and it asks first). It never runs when the app starts.
- **Light, dark or the same as Windows**, slim scroll bars, Help (F1) and About. It remembers the window's size and place.

## 🖼️ Screenshots

![The Differences page, with the changes it would make](docs/screenshots/differences.png)

![Episodes grouped by show, dark](docs/screenshots/episodes-dark.png)

*The screenshots are of the demo: three pretend servers with made-up titles.*

## 📋 Requirements

- Windows 10 or 11.
- Windows PowerShell 5.1 (built into Windows) with .NET Framework 4.7.2 or later.
- Two or three of: a Plex Media Server, an Emby Server, a Jellyfin server (tested with Plex 1.43, Emby 4.10 and Jellyfin 10.9 and later, whose newer calls it uses).

## 📦 Installation

1. Download `Watched-Status-Sync-v1.00.zip` from the [latest release](../../releases/latest) and unzip it wherever you like to keep it.
2. Double-click **Watched Status Sync.cmd** in the unzipped folder. It makes a **Watched Status Sync** shortcut there and in the Start menu, and starts the tool. From then on, use the shortcut, the Start menu or a pinned taskbar button.

Nothing is installed and no Windows settings are changed (the daily scheduled task is only made if you tick it). The shortcut runs the script with PowerShell's execution policy bypassed for that run only.

**From the repo:** clone it and double-click **Start Watched Status Sync.cmd**.

**Just looking:** start it with `-Demo` (`powershell -ExecutionPolicy Bypass -File src\Watched-Status-Sync.ps1 -Demo`) to try it on three pretend servers with made-up titles. Nothing real is touched.

### Why no exe

Home tools used to ship as PS2EXE exes, and antivirus programs (ESET among them) kept flagging those exes as generic trojans by mistake. A plain script and a shortcut give the same one-click start without the false alarms, and you can read exactly what runs.

### Build a release

Double-click **Build.cmd** in the repo folder. It reads `build.json`, checks every script for syntax errors and that `$script:AppVersion` matches the newest `CHANGELOG.md` entry, runs PSScriptAnalyzer if it's installed, copies the release files into `..\Builds\Watched Status Sync v<version>\`, zips that folder as `..\Builds\Watched-Status-Sync-v<version>.zip` for the GitHub release, refreshes `..\Builds\Watched Status Sync.lnk` (what the Home Launcher starts) and scans the result with ESET's command-line scanner if it's installed.

`tools\Make-Icon.ps1` draws the icon, `tools\Test-Engine.ps1` tests matching, the rules and a sync and undo on the pretend servers, `tools\Test-Servers.ps1` tests reading and writing against Emby and Jellyfin test servers you run on 127.0.0.1 (with a pretend Plex), and `tools\Test-Start.ps1` is the start test (see the notes at the top of each). None of them is part of the release, and the tests only ever talk to 127.0.0.1.

## 🚀 Usage

1. Start Watched Status Sync (the shortcut, the Start menu, or **Watched Status Sync.cmd**).
2. Click **Settings**. For each server you use, tick **Use this server**, fill in the address and the Plex token or API key, and click **Test**. Pick the Emby or Jellyfin user and tick the libraries to compare. Click **Save**.
3. Click **Read servers**. The Films and Episodes pages show each title on each server.
4. Open **Differences**, choose **Who wins**, look down the list, untick anything you don't want, and click **Sync ticked**.
5. Changed your mind? Click **Undo last sync**.

## ⚙️ Configuration

**Settings** has, for Plex, Emby and Jellyfin: **Use this server**, the address, the token or key (each with Clear; *How do I find my Plex token?* opens Plex's own page; Emby keys are made under Settings > Advanced > API Keys, Jellyfin keys under Dashboard > API Keys), the user (Emby and Jellyfin), **Test** (reads only) and the libraries. It also has **Sync by itself once a day, at** a time you pick, and the look (Light, Dark or the same as Windows). Settings stays open after Save.

It starts blank: no servers until you set them.

**Where settings live:** your settings are in `%APPDATA%\Watched Status Sync\settings.json` (the Plex token and the Emby and Jellyfin keys in it are encrypted for your Windows account). The before-snapshots that Undo uses are in `%APPDATA%\Watched Status Sync\history\`, one file per sync, and the log is `Watched Status Sync.log` beside them. They stay on your PC and are never inside the repo or the `Builds\` folder, so rebuilding or updating can't touch them.

## 📝 Changelog

See [CHANGELOG.md](CHANGELOG.md).

## 📄 Licence

[MIT](LICENSE). Copyright (c) 2026 Jason Rhodes.

Plex, Emby and Jellyfin are trademarks of their owners; this tool is not made by or connected with them.

Created by Jason Rhodes, built with Claude (Anthropic).
