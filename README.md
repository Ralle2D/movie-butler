<img src="images/icon.png" width="128" alt="App icon">

# Movie Butler

Trims, joins, enhances and compresses your videos. At your service.

[Deutsche Anleitung](README.de.md)

> [!IMPORTANT]
> **Output is always MP4 (H.264).** Not a video converter: there are no other output formats.
>
> **Only for Macs with Apple Silicon (M1 or newer).** It does not run on Intel Macs, Windows or Linux.
> Not sure which Mac you have? Apple menu > About This Mac must say "Chip: Apple M…".

## Features

- **Trim:** set start and end, remove sections, fade in and out
- **Join:** combine clips from one or more videos into a new one
- **Crop:** free frame or fixed aspect ratios, landscape, square and portrait, black bar detection
- **Color:** white balance with eyedropper, midtones, contrast, saturation, warmth, Teal & Orange
- **Filters:** sharpen, denoise, deinterlace
- **(De)mux:** separate or combine video and audio without re-encoding the video
- **Compress:** set a file size or choose constant quality, with your own presets
- **Multiple videos:** encode one after another, process watched folders automatically
- **Video settings** can be saved and applied to other videos
- English and German

Opens MP4, MOV, MKV, AVI, WMV, MPG, TS, WebM, MXF and more. FFmpeg is built in, there is nothing else to install.

Everything happens on your Mac, and your originals are not changed. The app only goes online for updates: it then asks GitHub for the latest version. Checking at launch is off by default.

## Installation

1. Download the ZIP file under "Releases" and open it.
2. Drag "Movie Butler" into the Applications folder and open it. macOS will block it the first time, because the app is not notarized by Apple.
3. Open System Settings > Privacy & Security, scroll down and click "Open Anyway".

On one of the Macs I tested, the icon just kept bouncing in the Dock. Unfortunately, that Mac had to be restarted once. The app has opened normally since then.

## Updates

In "Movie Butler > Settings > General" you can turn on "Check for updates at launch" or click "Check Now". The app downloads a new version as a ZIP file to your Downloads folder. Quit Movie Butler, open the ZIP file and drag the new app into the Applications folder. If macOS blocks it, use "Open Anyway" again.

Version 1.74.0 can't check for updates yet, so download the new version here once.

## Getting started

1. Drag videos or folders into the window.
2. Choose a preset. Double-click a video to open the edit window.
3. Click "Encode Video". Finished videos are saved in "Movies > Movie Butler".

Everything else is explained in the app's Help menu.

## Good to know

- The finished video has one stereo audio track (AAC). Subtitles are not included.
- HDR is converted to SDR.
- (De)muxing only copies the video, so it keeps its format. This works with H.264, HEVC and AV1. The audio can come from any common audio file.
- Videos that macOS can't play (MKV, AVI or WMV, for example) are played through FFmpeg in the preview, up to 1280 pixels wide. If the Mac is not fast enough, the preview skips frames. The finished video is not affected.
- Your Mac encodes faster with Low Power Mode off. The app asks whether to turn it off while encoding. If you agree, macOS asks for your password once. This creates the file `/etc/sudoers.d/moviebutler`, which only allows switching Low Power Mode. If you choose "Leave On", nothing is set up.

## Tested with

Two MacBooks with macOS 26 and macOS 27. The app is built for macOS 14 or newer, but has not been tested on older systems.

## How this project was made

I am not a programmer. The ideas, the requirements and the testing are mine, the code was written with Claude Code, the AI tool made by Anthropic.

Feel free to report bugs under "Issues". I can't change the code myself, though, and I can't promise that a request will be implemented. You are welcome to fork the project and develop it further.

## Build it yourself

With Apple's Command Line Tools installed, run `NUR_BAUEN=1 ./build.sh` ("build only"). The app ends up in the same folder. Without `NUR_BAUEN=1` it is also copied to the Applications folder and replaces an existing version there. First put `ffmpeg` and `ffprobe` into `FFmpeg/bin`: either copy them from the finished app (`Contents/Resources/bin`) or build them yourself with `FFmpeg/ffmpeg-bauen.sh`. The source packages for that are under "Releases". The code comments are in German.

## License

GPL-2.0, see [LICENSE](LICENSE). The app includes these projects, their licenses are in `FFmpeg/Lizenzen`:

- [FFmpeg](https://ffmpeg.org) 8.1.2
- [x264](https://www.videolan.org/developers/x264.html) r3222
- [dav1d](https://www.videolan.org/projects/dav1d.html) 1.5.3

The software comes without any warranty.

FFmpeg is a trademark of Fabrice Bellard, originator of the FFmpeg project. Movie Butler is not affiliated with the FFmpeg project.
