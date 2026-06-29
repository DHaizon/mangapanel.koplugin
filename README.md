# mangapanel.koplugin

A [KOReader](https://github.com/koreader/koreader) plugin for reading manga and comics **panel by panel**, optimized for e-ink devices like the Kindle Paperwhite.

> Built with vibecoding using [Claude](https://claude.ai) by Anthropic.

---

## Features

- **Panel-by-panel navigation** — each tap advances one panel at a time instead of a full page flip.
- **Dual detection engine** — uses KOReader's native `getPanelFromPage()` (mupdf) when available; falls back to a brightness-projection algorithm (`PanelDetector`) for CBR and other formats without mupdf panel data.
- **RTL / LTR reading order** — configurable per document; RTL for Japanese manga, LTR for manhwa and Western comics.
- **High-quality rendering** — panels are rendered with `drawPagePart()` directly from mupdf at full resolution; falls back to a crop from the rendered page bitmap when that API is unavailable.
- **Prefetching** — the next panel (and the panels of neighboring pages) are pre-built in the background so navigation feels instant even on slow e-ink hardware.
- **Memory-safe** — BlitBuffers have clear ownership rules; all buffers are freed deterministically on widget close, preventing leaks during long reading sessions.
- **Dispatcher integration** — the action `Manga Panel Reader` can be assigned to any gesture or button via KOReader's Gesture Manager.

---

## Supported formats

| Format | Panel detection |
|---|---|
| CBZ / ZIP | Native (mupdf) + brightness fallback |
| CBR | Brightness fallback |
| JPG / PNG (single image) | Brightness fallback |

---

## How it works

### Panel detection

Detection runs in two stages, in order of priority:

1. **Native detection (`getPanelFromPage`)** — the same API KOReader uses for its built-in "panel zoom" (long-press). The plugin samples a 6×6 grid of positions across the page and collects all unique panel rectangles that mupdf reports. Duplicates are deduplicated by exact coordinates.

2. **Brightness-projection fallback (`PanelDetector`)** — used when mupdf panel data is unavailable (e.g. CBR). The algorithm:
   - Builds horizontal and vertical brightness profiles by sampling the rendered page bitmap every 6 pixels.
   - Identifies *gutters* (contiguous bright regions above a configurable threshold) in each profile.
   - Converts gutter boundaries into content bands (rows and columns of panels).
   - Combines row bands × column bands to produce the final panel list.

Panels from both methods are sorted according to the configured reading direction: top-to-bottom first, then right-to-left (RTL) or left-to-right (LTR) within each row.

### Rendering

Each panel is scaled to fill the screen while preserving aspect ratio, and centered on a white background. A small **×** button is drawn at the top center of the screen for exiting panel mode.

- **Native path** — `drawPagePart()` renders only the panel rectangle at screen resolution directly from the document engine. No full-page bitmap is kept in memory.
- **Fallback path** — a full-page bitmap is rendered once and kept in memory (owned by the panel widget). Panels are cropped from it as needed.

### Prefetching

- When entering a page, the next panel's display bitmap is built synchronously before the first tap so the initial advance is instant.
- Subsequent panels are pre-built in the background (`UIManager:scheduleIn(0, …)`) and cached, keyed by panel index.
- The panels of the two neighboring pages are also detected in the background while you read, so page transitions have minimal delay.

---

## Navigation (panel mode)

| Gesture | Action |
|---|---|
| Tap — right half | Next panel (or next page when on the last panel) |
| Tap — top strip | Exit panel mode |
| Tap — left half | Previous panel (or previous page when on the first panel) |
| Swipe up / down | Exit panel mode |

A 250 ms input lock prevents accidental double-taps from skipping panels.

---

## Configuration

Open any supported file in KOReader, then go to:

**Reader menu → Manga Panel Reader**

| Option | Description |
|---|---|
| Direction: LTR (Manhwa/Comics) | Sets left-to-right reading order for the current document |
| Direction: RTL (Japanese Manga) | Sets right-to-left reading order *(default)* for the current document |
| Read current page in panel mode | Launches panel mode on the current page |

The reading direction is saved **per document** in KOReader's document settings, so each title remembers its own preference.

You can also assign the **Manga Panel Reader** action to a gesture or hardware button via:

**Reader menu → Settings → Gesture Manager**

---

## Installation

### Option A — KOReader App Store (`appstore.koplugin`)

The easiest method. No USB cable or file transfer needed.

[`appstore.koplugin`](https://github.com/omer-faruq/appstore.koplugin) is a community plugin that lets you browse and install third-party plugins directly from your device.

1. Open KOReader → **Tools → App Store**.
2. Go to the **Plugins** tab.
3. Use the filter dialog to search for **MangaPanel** or **mangapanel**.
4. Tap the entry to open a quick-action menu, then choose **Install** — this downloads and unpacks the repository ZIP automatically.
5. Restart KOReader.

---

### Option B — FileBrowserPlus (Wi-Fi, no USB)

[`filebrowserplus.koplugin`](https://github.com/patelneeraj/filebrowserplus.koplugin) lets you access your device's file system from any browser on the same Wi-Fi network.

1. Open KOReader's top menu.
2. Make sure your device is connected to Wi-Fi.
3. Go to **Gearbox Menu → Network → FileBrowserPlus**.
4. When the server starts, you'll see the IP address and port. Visit that address (e.g., `http://192.168.x.x:8080`) from your phone or computer connected to the same Wi-Fi network.
5. You can change the password or create new users via the FileBrowser web interface.
6. On your computer or phone, navigate to the downloaded `mangapanel.koplugin/` folder.
7. Copy the `mangapanel.koplugin/` folder to `/mnt/us/koreader/plugins/` on your device using the FileBrowser interface.
8. Restart KOReader.

---

### Option C — USB transfer

1. Download or clone this repository.
2. Connect your Kindle to your computer via USB.
3. Copy the `mangapanel.koplugin/` folder to:
   ```
   /mnt/us/koreader/plugins/
   ```
4. Eject the device safely and restart KOReader.

---

## File structure

```
mangapanel.koplugin/
├── main.lua           -- Plugin entry point, panel viewer widget, detection orchestration
├── panel_detector.lua -- Brightness-projection fallback detector
└── _meta.lua          -- Plugin metadata (name, version)
```

---

## Requirements

- KOReader (any recent version with `InputContainer`, `UIManager`, and `Dispatcher` support)
- Tested on Kindle Paperwhite (grayscale e-ink); should work on any KOReader-supported device

---

## Known limitations

- Panel detection quality depends on the source file. Scans with heavy bleed, color splashes that cross gutters, or double-page spreads may produce unexpected splits. The native mupdf path (`getPanelFromPage`) is generally more accurate for well-structured CBZ files.
- CBR support relies on the brightness fallback, since mupdf does not expose panel metadata for that format.
- Very large pages may take a moment to render on older hardware; the "Detecting panels…" message will appear during this time.