# prompt-revision-ocr

Captures the front window of a process with ScreenCaptureKit (at Retina scale), runs Vision text recognition (accurate, language correction, automatic language detection) and prints the text in reading order. Observations that overlap vertically are joined left to right on one line.

```
prompt-revision-ocr --pid <pid> [--max-chars N] [--exclude-bottom FRACTION] [--json]
```

- `--exclude-bottom 0.2` drops text lying entirely in the bottom 20% of the window (the composer). Default 0.
- `--max-chars N` keeps the last N characters, starting at a line boundary. Default 6000; 0 means no limit.
- `--json` prints `{"height", "ms", "text", "width", "window_title"}`; width and height are the captured image in pixels.
- `--image PATH` runs recognition on an image file instead of a window (for testing).
- Window choice: on-screen, layer 0, at least half the area of the app's largest such window; frontmost of those.

**Exit codes:** 0 ok, 1 other error, 2 no window for the pid, 3 Screen Recording not granted. The check doesn't prompt: grant Screen Recording to the calling app (Hammerspoon) yourself.

**Build:** `helpers/ocr/build.sh` builds in release mode with `/usr/bin/swift` and copies the binary to `bin/prompt-revision-ocr`.
