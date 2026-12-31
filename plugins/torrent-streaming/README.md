# Torrent Streaming

Stream `magnet:` links, local `.torrent` files and remote `http(s)` `.torrent` links directly in Vivi with HTTP `Range` seeking, multi-file selection, and live progress in Vivi's **Downloads** panel.

![Torrent Streaming browser: a saved Big Buck Bunny torrent with its details, and Stream, Open, Play first and Paste clipboard actions](../../docs/screenshots/plugins/torrent-streaming-dialog.png)

> **Disclaimer:** This plugin is a general-purpose BitTorrent streaming client. It includes no built-in search, trackers, or indexers (such as Prowlarr). Use it only with content you have the legal right to download and stream.

## Features

- **Direct opening**: Paste a `magnet:?…` link into **Open URL** (`Ctrl+U`), drag and drop a `.torrent` file onto Vivi, use **Downloads → Open torrent / Stream magnet from clipboard**, or press `Alt+T`.
- **Instant seeking**: Uses [`rqbit`](https://github.com/ikatson/rqbit)'s local HTTP streaming endpoint (`http://127.0.0.1:<port>/torrents/<hash>/stream/<file_idx>`) with native HTTP `206 Partial Content` range requests.
- **Multi-file torrents**: Single-file torrents start playing immediately. Multi-file torrents open Vivi's file picker dialog so you can play a specific episode, queue it, or queue all media files in natural order (configurable via *When a torrent has multiple media files*).
- **Downloads panel integration**: Active torrents appear in **Library → Downloads** with live download progress, speed, ETA, peer/seeder count, and **Pause**, **Resume**, **Cancel**, **Discard**, **Play**, and **Show in folder** controls.
- **Resume across restarts**: By default (*Keep files (resume later)*), partial and completed files remain in your download folder and `rqbit`'s session state is persisted. Closing Vivi mid-movie and reopening the same magnet or `.torrent` later continues where it left off without re-downloading. Completed movies remain locally available on disk.
- **No background seeding**: The local `rqbit` server starts lazily on first use, binds strictly to `127.0.0.1` (never `0.0.0.0`), and is shut down cleanly when Vivi exits. Switch *Cleanup policy* to **Delete on exit** if you prefer temporary streaming.

## External helper (`rqbit`)

On first use, the plugin checks for `rqbit` on your system `PATH` (and common install folders). If none is found, it downloads the official standalone binary for your platform from [`ikatson/rqbit` releases](https://github.com/ikatson/rqbit/releases) into `$XDG_DATA_HOME/vivi/plugin-data/torrent-streaming/bin/` (about 13–36 MB depending on OS).

Supported platforms:
- Linux (`x86_64`, `aarch64`, `armv7`)
- macOS (universal)
- Windows (`x86_64`)

## Keyboard shortcuts

- `Alt+T` — stream a `magnet:` link or `.torrent` path from the clipboard
- `Alt+Shift+T` — show active torrents (opens Library → Downloads in Vivi, or OSD status in plain mpv)

In Vivi versions that support plugin shortcuts, these shortcuts work in every view and can be rebound in **Settings → Controls → Keyboard Shortcuts**. Older Vivi versions and plain mpv use the original player shortcuts.
