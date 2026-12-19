# mpv-stbx-clip

Ultra-fast **FFmpeg & NVENC/CPU accelerated** video/audio clipper and cropper for **mpv**.

> **Standalone:** Works completely independently on its own — does not require `mpv-stbx` or `mpv-social-guides`. Optionally pairs with **`mpv-social-guides`** for visual aspect-ratio crop syncing.
>
> **Note:** Built for personal use with AI assistance and shared as-is under the MIT License, without guaranteed ongoing support.

## Features & Problems Solved

- **Instant Stream Copy & Frame-Accurate Re-encoding:** Cuts clips instantaneously with FFmpeg stream copy (`fast_copy=yes`) or re-encodes with GPU (`h264_nvenc`) / CPU (`libx264`) when cropping or frame accuracy is needed.
- **Online Stream Support:** Clips directly from online streams using `yt-dlp` + `ffmpeg`.
- **Audio Extraction & Full Video Save:** Extracts audio tracks (`m4a`, `mp3`, `flac`, `wav`, `opus`) or saves full streams.
- **Serialized Job Queue:** Queues encoding tasks one by one so batch cuts never overload GPU/VRAM.
- **Optional Framing Sync:** Automatically accepts active crop aspect ratios/dimensions (`update-crop-ratio`, `update-crop-dims`) when paired with `mpv-social-guides`.

## Requirements

- **mpv 0.35+** (minimum) / **mpv 0.42+** (recommended) — [Official Website](https://mpv.io/) · [Downloads / Installation](https://mpv.io/installation/) · [Direct Release v0.42.0](https://github.com/mpv-player/mpv/releases/tag/v0.42.0)
- [FFmpeg](https://ffmpeg.org/) in `PATH`
- Optional: [yt-dlp](https://github.com/yt-dlp/yt-dlp) in `PATH` *(for clipping online streams)*
- Optional (recommended): [uosc](https://github.com/tomasklausen/uosc) *(for interactive cut & extract menus + toolbar buttons)*

## Performance & Hardware Notes

- **GPU Acceleration (`encoder=gpu`):** Uses `h264_nvenc`, which requires an **NVIDIA GPU with NVENC support** (GTX 10-series / RTX recommended). If you use an AMD/Intel GPU or an older card without NVENC, switch `encoder=cpu` (`libx264`) in `mpv-stbx-clip.conf` — otherwise re-encoding will fail or stall.
- **Zero-Overhead Cutting:** Keep `fast_copy=yes` when you don't need cropping; stream copy finishes in milliseconds with virtually zero CPU/GPU usage.
- **Batch Re-encoding:** Multiple queued re-encode jobs are serialized automatically to avoid VRAM spikes, though heavy 4K CPU re-encodes (`encoder=cpu`) can still saturate CPU usage.

## Installation

1. Copy `mpv-stbx-clip.lua` into your mpv `scripts/` folder.
2. Copy `mpv-stbx-clip.conf` into your mpv `script-opts/` folder.
3. Edit `script-opts/mpv-stbx-clip.conf` to choose `encoder=gpu` (NVIDIA NVENC) or `encoder=cpu` (`libx264`) and set your output folder (`download_path`).

## Adding Buttons to `uosc.conf` & `input.conf`

### `script-opts/uosc.conf` (`controls=`)
```ini
command:content_cut:script-message cutter-menu-cut?Cut Clip
command:audio_file:script-message cutter-menu-extract?Extract
```

### `input.conf`
```ini
[                     script-binding mark_start             #! Studio > Clip > Mark Start
]                     script-binding mark_end               #! Studio > Clip > Mark End
k                     script-message cutter-menu-cut        #! Studio > Clip > Cut
x                     script-message cutter-menu-extract    #! Studio > Clip > Extract
ALT+k                 script-message cutter-save-full       #! Studio > Clip > Save Full Video
{                     script-binding jump_start             #! Studio > Clip > Jump to Start
}                     script-binding jump_end               #! Studio > Clip > Jump to End
SHIFT+r               script-message cutter-switch-chapters #! Studio > Clip > Switch Chapters
ALT+[                 script-message cutter-clear-marks     #! Studio > Clip > Clear Marks
```

## Works Great With (Optional Companion Scripts)

- [**mpv-social-guides**](https://github.com/Aimad-LQ/mpv-social-guides) — Visual composition grids & aspect-ratio masks (`9:16`, `2.40:1`, Reels safe zones) that automatically feed crop ratios directly into `mpv-stbx-clip`.
- [**mpv-stbx**](https://github.com/Aimad-LQ/mpv-stbx) — Core state, playlist, bookmark, and frame-stepping suite.

## License

MIT License — see [LICENSE](LICENSE).
