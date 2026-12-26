# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), with versions numbered
`<major>.<minor>` and a two-digit minor (v1.00, v1.01 ... v1.10) to match the release folder names.

## [Unreleased]

## [1.00] - 2026-12-26
First release.

### Added
- Reads watched and part-watched status (with resume points) from Plex, Emby and Jellyfin, for the libraries you tick and, on Emby and Jellyfin, the user you pick.
- Matches the same title on each server: films by IMDb, TMDb, then title and year; episodes by the show's TVDb/TMDb/IMDb id with season and episode, then show name and SxxEyy. Counts titles on one server only.
- Films and Episodes pages (episodes grouped by show) with a column per server, search with Clear, and Show: All, Different, On one server only.
- Differences page with the reason for each change, tick boxes, Select all, Unselect all and Sync ticked, a progress bar and how each change went.
- Who wins: Most recently played wins (default), Watched anywhere counts as watched, or Use one server as the master. Copy part-watched positions too (on by default). Nothing is ever un-watched unless Allow un-watching is on (off by default).
- A before-snapshot of every sync in `%APPDATA%\Watched Status Sync\history\`, and Undo last sync.
- Emby and Jellyfin keep favourites, ratings and play counts: only the watched status and resume point change. Jellyfin 10.9 and later use its newer calls.
- Optional daily scheduled task (off by default; never runs at start).
- Settings per server (address, token or key encrypted for your Windows account, user, Test, libraries) that stay open after Save; Light, Dark or the same as Windows; Help (F1) naming every button; About; remembers the window's size and place.
- `-Demo` with three pretend servers and made-up titles.