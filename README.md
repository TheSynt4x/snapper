# Snapper

A Lightshot-style screenshot tool and a region screen recorder, for **Linux (Wayland, [Quickshell](https://quickshell.org))** and **macOS**.

Both versions look and work the same:

**Screenshot**: the screen freezes and darkens. Drag a region, then draw on it with the pen, line, arrow, rectangle, ellipse, marker or text tools. A tool column sits to the right of the selection, and the colors and Copy / Save / Close sit under it. Hovering a button shows its name and hotkey.

| Key | Action |
| --- | --- |
| Enter / Ctrl+C | copy to the clipboard and close |
| Ctrl+S | save to `~/Pictures/Screenshots` and copy |
| Ctrl+Z | undo |
| P L A R E M T | pen, line, arrow, rectangle, ellipse, marker, text (press again for move/resize) |
| scroll wheel | line / text size |
| Esc, right click | cancel |

**Recorder**: drag a region, or press Ctrl+A for the whole screen. A 3-2-1 countdown runs, then recording starts. While a region is recording, the rest of the screen stays dimmed and a pill shows the time plus Stop and Delete buttons. Whole-screen recordings show nothing, so the video stays clean. Press the record key again to stop. The WebM is saved to your Videos/Movies folder and copied to the clipboard as a file, so you can paste it as an attachment. A notification shows a thumbnail with Open and Show in folder buttons.

## macOS

Download `Snapper-<version>-macos.zip` from [Releases](../../releases), unzip it, and move `Snapper.app` to `/Applications`. The app is ad-hoc signed and not notarized (that needs a paid Apple developer account), so remove the download quarantine once:

```sh
xattr -dr com.apple.quarantine /Applications/Snapper.app
```

Open it and allow **Screen Recording** and **notifications**. It lives in the menu bar, where you'll also find Launch at Login.

- **⌘⇧2**: screenshot (the built-in ⌘⇧3/4/5 are left alone)
- **⌃⌘⇧2**: start or stop a recording
- Recordings go to `~/Movies/Recordings` as WebM if `ffmpeg` is installed (`brew install ffmpeg`), otherwise as MP4.
- No Print Screen key? [`macos/karabiner/snapper.json`](macos/karabiner/snapper.json) is a Karabiner-Elements rule that turns a tap on **Right Option** into the screenshot key and **Ctrl + tap** into the record key. Copy it to `~/.config/karabiner/assets/complex_modifications/` and enable it under Complex Modifications.

Build from source (Xcode command line tools, macOS 15+):

```sh
macos/build.sh install
```

Every build gets a new ad-hoc signature, so macOS asks for Screen Recording permission again after rebuilding or updating.

## Linux

Needs a Wayland compositor with wlr-layer-shell and screencopy (niri, Hyprland, Sway, …) plus `quickshell`, `wl-clipboard`, `libnotify`, `wf-recorder`, `ffmpeg`, `xdg-utils` and the *Material Symbols Rounded* font.

Put `linux/screenshot` and `linux/screenrecord` on your `PATH` (keep them next to the `.qml` files, or symlink them) and bind them, for example in niri:

```kdl
binds {
    Print { spawn "screenshot"; }
    Ctrl+Print { spawn "screenrecord"; }
}
```

On NixOS / home-manager, [`linux/default.nix`](linux/default.nix) gives both commands with their dependencies:

```nix
home.packages = import ./snapper/linux { inherit pkgs; };
```

Screenshots are saved to `~/Pictures/Screenshots` and recordings to `~/Videos/Recordings`.

## Releasing

There's no CI. Releases are made by hand on a Mac:

```sh
scripts/release.sh 0.0.2
```

It builds a universal, ad-hoc signed app, packs the Linux files, writes `SHA256SUMS`, tags `v0.0.2`, and publishes the GitHub release.

## License

Copyright (C) 2026 TheSynt4x

Snapper is free software: you can redistribute it and/or modify it under the terms of the
[GNU General Public License](LICENSE) as published by the Free Software Foundation, either
version 3 of the License, or (at your option) any later version.
