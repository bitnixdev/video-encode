# Video Encode

A standalone macOS app. Drop one or more files onto a preset, or click it to
choose files. Add more files to any video preset while encoding. The window
remembers its position and size. Close it without interrupting the queue;
click the Dock icon to bring it back.

## Clip HLS Recording

Paste a Twitch VOD link, YouTube video link, or HTTPS master or media
playlist URL and click **Load**. For Twitch and YouTube the app sends only
the service and video ID to the ytdlpapi Lambda, then streams a compatible
HLS rendition directly. Reload to refresh expired links. If the provider
blocks extraction or offers no combined HLS stream, paste a direct playlist
instead. Direct playlists never go through the Lambda. Choose the
source rendition independently of the MP4 export preset.

SwiftBar can launch a new editor with `--clip-stream twitch zackrawrr`
(or `--clip-stream kick LOGIN`). Twitch uses the current broadcast’s archive
via ytdlpapi, including growing EVENT playlists. The timeline covers the
archive at load time, which may lag live; Load refreshes it. The initial
selection is the last 30 seconds, or the whole window if shorter.
If no usable archive resolves, Video Encode uses Streamlink from your
profile to save the latest continuous MPEG-TS window locally (up to 30
segments, roughly a minute or less). This temporary snapshot stays with
the edit and queued clips; it cannot be exported as reusable settings.

Twitch and YouTube links with a timestamp (such as `?t=6h49m20s`,
`&t=24560`, `?start=24560` or `#t=2m10s`) open at that time, with In
at the playhead and Out 30 seconds later or at the end of the recording.
Changing quality or importing settings preserves the edited marks.

Drag **Recording**
to jump anywhere, or enter a time such as `17:42:03.500` and click **Go**.
The lower timeline zooms around the playhead (5 seconds to 1 hour).
Hover briefly over either timeline for a thumbnail. Only the segment
under the pointer and any required initialization file are fetched for it.

Use **⌘I** and **⌘O** to set the marks, or drag the blue handles. Release
to seek. Click a mark’s timestamp to revisit it. The frame buttons pause
playback and use native stepping where available, otherwise the stream’s
nominal frame interval. **Loop Clip** plays from In to Out repeatedly;
pause, seek or change either mark to leave the loop.
Enable **Burn in spoken captions** and click **Preview Captions** to
transcribe just the marked audio on this Mac without encoding video.
Click a caption to seek, or use **Loop Clip** to review the words over
the source. Transcript times are relative to In. **Speech per caption**
regroups the same words without repeating transcription. This overlay
previews text and timing; the rendered MP4 shows final styling.

**Render Preview** (⌘P) creates a temporary MP4 in the editor. Play or
scrub it, then **Save Clip** (⌘Return) publishes those exact bytes to
~/Screenshots without re-encoding. **Back to Editor** returns to the source.
After changing the selection, captions or preset, render again before saving.
Closing discards unsaved previews. To skip review, choose **Queue Without
Preview** from the clip actions menu. Neither saving nor queuing closes
the editor.

**Export Settings** copies JSON to the clipboard; **Import Settings** restores
the recording, quality, playhead, marks, zoom, jump field, caption controls
and export preset, paused. The preset must be installed. VOD links resolve
again; direct playlist URLs are copied as entered and can contain private
tokens or expire. No settings files are written.

Preview streams through AVPlayer. Export fetches only overlapping segments
(and the initialization file for fragmented MP4), then FFmpeg trims and
encodes locally. Temporary disk use scales with the selected range. Use
finished, unencrypted MPEG-TS or fragmented MP4 recordings with self-contained
segments and embedded audio or no audio. Separate audio playlists, byte
ranges, gaps, and clips spanning discontinuities aren't supported. Signed
links must remain valid until the queue fetches the clip.

## Audio to Video

Drop one audio file on **Audio to Video** when the queue is idle.
Click the same row to open an empty editor instead. This is a separate modal
window: drop a file on **Audio**, or press **⌘O** to choose one. Drop images
on their respective rows, or click to choose. Standard text-editing shortcuts
work in the title and subtitle fields. **⌘Return** creates the video; **Esc**
or **⌘W** cancels. The title starts as the filename. Choose a layout:

- **Cover art:** choose an image for the left side, with the title and playback
  bar on the right. Without an image, the caption and bar use the full layout.
- **Background + profile photo:** choose a background to switch layouts. Wide
  banners (such as 1500×500) span the frame without losing their sides. An
  optional foreground image becomes a circular profile photo beside the caption.

**Render Preview** (⌘P) renders the complete MP4 temporarily. The player and
editor stay side by side: play or scrub the video while editing its settings.
If you change the audio, artwork, text, captions, or profile, the old preview
stays visible and is marked out of date. Press ⌘P to update it. **Save Video**
(⌘Return) saves a matching preview without another encode; **Create Video**
renders the current settings when there is no matching preview. **Stop Preview**
cancels a render without losing the form; closing the editor discards its temporary file.

**Burn in spoken captions** is separate from the static subtitle. On macOS
26 or later, SpeechAnalyzer reads the whole recording using an installed
language model and keeps timed words from every finalized passage. Older Macs
and unsupported languages use short on-device dictation requests instead;
that fallback asks for Speech Recognition permission. Neither path uploads
audio or downloads models. **Speech per caption** sets how much speech is
visible at once, from 25 ms to 3 s (default 500 ms). A page fits whole words
from the first word’s start through the last word’s end, with no word-count
limit. A word or timed phrase longer than the setting appears by itself for
its full duration. Longer pages wrap inside the frame.
The spoken word turns white while other words and punctuation stay gray.
Pages fade and lift away; a word gap longer than 500 ms clears the caption
until speech resumes, even with a 3 s window.
Captions are pixels in the MP4, not a selectable track.

Choose images from local files; neither image is required. Disable **Show
playback bar** for a still video. **Create Video** exports a 1280×720 H.264 MP4
with AAC stereo to `~/Screenshots`, for the length of the selected audio.
The audio editor remembers your **Export profile**:

- **Standard** (initial default): 24 fps, quality-based encoding.
- **X (Twitter)**: 30 fps, H.264 High Profile with a closed GOP, a 5 Mbit/s
  video target, and 48 kHz AAC-LC stereo at 192 kbit/s. Static artwork can
  use less than the target bitrate. Clips shorter than 0.5 seconds are rejected.

These settings follow [X’s media upload recommendations](https://docs.x.com/x-api/media/quickstart/best-practices#video-specifications-and-recommendations).
The app does not upload or truncate the video; maximum post length and file
size depend on your X account and upload method. These audio export choices
are independent of the video profiles below.

## Video profiles

`profiles.json` in this repository defines the bundled defaults:

| Profile | Encoding |
| --- | --- |
| 720p | H.264 CRF 23, veryslow, up to 720p; original frame rate |
| 1080p | H.264 CRF 23, veryslow, up to 1080p; original frame rate |
| Discord · Base | Under 20,000,000 bytes, up to 720p / 30 fps |
| Discord · Nitro Classic | Under 50,000,000 bytes, up to 720p / 30 fps |
| Discord · Mobile | Under 8,000,000 bytes, up to 480p / 24 fps; 400 kbit/s video ceiling |
| GIF | 2-pass FFmpeg (`palettegen` + `paletteuse`), up to 480p / 20 fps, looping |
| GIF · High Quality | `gifski` cross-frame palette (quality 90), up to 480p / 20 fps, looping |
| X (Twitter) | H.264 High, 30 fps, 5 Mbit/s target, up to 1280×720 landscape or 720×1280 portrait |

MP4 profiles produce H.264/yuv420p MP4 with AAC stereo when audio exists, and
fast-start metadata. The first video and audio streams are used; subtitles and
chapters are not copied. Resolution profiles use 192 kbit/s audio; Discord
Base and Nitro Classic profiles use 96 kbit/s, while Mobile uses 64 kbit/s.
No height upscaling; sample aspect ratio is normalized.

**X (Twitter)** uses the same closed GOP and 48 kHz AAC-LC stereo settings
as the X audio export. Silent videos stay silent. Clips shorter than half a
second are rejected. The preset does not trim clips or enforce account limits.

GIF profiles strip audio, normalize sample aspect ratio without upscaling, and
loop infinitely so they drop directly into Google Slides (which accepts GIF for
looping images, up to 50 MB / 25 MP, while rejecting animated WebP/AVIF and
freezing APNG on the first frame). The default 20 fps lands cleanly on GIF's
10 ms frame-delay grid (50 ms/frame). **GIF** runs two-pass FFmpeg
(`palettegen=stats_mode=diff` and `paletteuse=dither=sierra2_4a:diff_mode=rectangle`),
which is fast and compact for screen recordings and UI clips. **GIF · High
Quality** pipes BT.709 `yuv444p` frames into `gifski` for cross-frame palettes
and cleaner gradients on photographic or multi-scene clips.

**Discord · Mobile** targets slower or metered mobile connections. It is a
conservative bandwidth budget, not a claim about any carrier’s speeds. At its
maximum target bitrate it uses approximately 3.5 MB per minute including audio,
plus container overhead. Longer clips get a lower bitrate to fit the 8 MB cap.
The video encoder also constrains bursts with a 400 kbit/s VBV maximum and a
two-second buffer. The 8 MB cap is a low-data choice, not Discord’s upload limit.

Discord profiles use two-pass encoding with 6% headroom, check the actual MP4
size, and retry once at a reduced bitrate if necessary. They reject videos that
cannot fit at the minimum bitrate rather than truncating them. HDR-to-SDR tone
mapping is not implemented.

Outputs go to `~/Screenshots` with the source name, profile, and a random suffix.
Originals are never modified. Files run one at a time in queue order. The footer
shows the active file and its progress. Click the waiting count to inspect the
queue. Failed files are reported without stopping later jobs. **Cancel All**
stops the active encode and clears waiting jobs but keeps completed copies.
Click the saved count to reveal those copies in Finder. Quit asks before
cancelling an active queue.

## Installation

```sh
nix build
open "result/Applications/Video Encode.app"
```

Keep the result link while using the app so Nix retains its dependencies.

Building the SpeechAnalyzer helper requires a Darwin builder with the macOS 26+
SDK and Swift 6.2+ available through `/usr/bin/xcrun`. Only this small helper
build accesses the host toolchain (requires a relaxed or disabled Nix sandbox);
the installed app does not need Xcode.

The package bundles references to its Nix ffmpeg/ffprobe/gifski dependencies; it does not
rely on the GUI session's PATH. Launch it on demand, not as a login agent.

## Profile configuration

Edit `profiles.json` here and rebuild to change the defaults. Home Manager
installs the app and CLI together from the flake's
`packages.${system}.default` output. Update the consuming flake's lock file
to pick up a new release. No separate profile installation is needed.

For a personal override, copy `Contents/Resources/profiles.json` from the app bundle to
`~/Library/Application Support/Video Encode/profiles.json` and edit the copy.
Remove the override and reload to return to the bundled presets.

Use **Reload Profiles** or **Reveal Profiles JSON** in the footer menu. The app
also reloads before queuing files. Queued files keep their original settings.
The CLI reads the same configuration once per invocation.

The external file replaces the entire profile list; array order controls display
order. Without it, the app uses `profiles.json` bundled in its Resources directory.
The bundled defaults are deliberately separate from the user configuration and
only change when the app is rebuilt. Invalid saves retain the last valid list
(or bundled defaults at startup), with a warning in the window or on CLI stderr.

```json
{
  "version": 1,
  "profiles": [
    {
      "id": "discord-mobile",
      "title": "Discord · Mobile",
      "maxHeight": 480,
      "frameRate": 24,
      "encoding": {
        "mode": "sizeTarget",
        "maxBytes": 8000000,
        "maxVideoBitrate": 400000,
        "audioBitrate": 64000,
        "preset": "slow"
      }
    }
  ]
}
```

- `version`: currently `1`. Define 1–50 profiles with unique IDs.
- `id`: 1–64 lowercase letters, digits, and hyphens; start with a letter/digit.
  Used by the CLI and output filenames.
- `title`: nonempty, at most 100 characters. Subtitles are generated from settings.
- `maxHeight`: 2–4320 pixels. No height upscaling; dimensions round down to even.
- `frameRate`: optional for MP4 profiles (`1–120`, omit to preserve source frame
  rate); required for GIF profiles (`1–50`).
- `encoding.mode`: `quality`, `sizeTarget`, `xPost`, `gif`, or `gifski`.
- `xPost` requires `maxHeight: 1280` and `frameRate: 30`. Its encoding settings
  are fixed; specify only the mode in `encoding`.
- MP4 modes (`quality`, `sizeTarget`) require `audioBitrate` (`16000–512000`
  bits/second; ignored for silent video) and `preset` (x264 presets from
  `ultrafast` through `veryslow`, not `placebo`).
- Quality mode requires `crf` (`1–51`), and rejects size-target and GIF fields.
  Lossless CRF 0 is not supported by the H.264 High profile used for compatibility.
- Size-target mode requires `maxBytes` (`100000–10000000000`), and rejects `crf`
  and GIF fields. Optional `maxVideoBitrate` (`100000–100000000` bits/second)
  constrains both the average target and bursts. Without it the average target
  is capped at 4 Mbit/s, preserving the original Discord profiles' behavior.
- GIF mode (`gif`) uses 2-pass FFmpeg (`palettegen` + `paletteuse`), accepts
  optional `statsMode` (`diff` or `full`, default `diff`) and `dither`
  (`sierra2_4a`, `bayer`, `heckbert`, `floyd_steinberg`, `sierra2`, `sierra3`,
  `burkes`, `atkinson`, `none`; default `sierra2_4a`), and rejects MP4 and
  `gifski` fields.
- `gifski` mode requires `quality` (`1–100`) and rejects MP4 and `gif` fields.
- Unknown fields, duplicate IDs, unsupported versions/modes, and invalid ranges
  are rejected. Small file budgets may still be infeasible for a particular clip.

Validate the defaults after `nix build`:

```sh
result/bin/video-encode --validate-profiles profiles.json
```

JSON can adjust existing encoding settings; adding codecs or new encoder
features still requires an app change.

## Automated checks

The Nix build runs `test.sh`: real encodes for all profiles, a constrained size
budget, silent/odd-sized video, unique filenames, cancellation before/during
encoding, missing input, impossible budgets, and temporary-file cleanup. It also
checks profile validation, managed symlink replacement, reload/fallback behavior,
profile snapshots, queue order, failure recovery, and cancellation. Audio export checks cover optional layouts, banner/avatar placement, playback-bar motion, audio duration and failure cleanup.
No interactive UI tests are run.

The same engine is available without a GUI:

```sh
result/bin/video-encode --encode discord /path/to/output /path/to/video.mov
```

Profile IDs: `720p`, `1080p`, `discord-base`, `discord-classic`, `discord-mobile`, `gif`, `gif-hq`, `x-post`.
