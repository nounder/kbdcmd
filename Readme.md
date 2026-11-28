# Keyboard Command

Command your Mac by jumping between windows and buttons like a ninja.

`kbdcmd` enables to assign windows and application to most useless key on the keyboard: the right command. Take a breath here, and think for a moment: when was the last time you used it? When you start using `kbdcmd` you will use it **all the time**!


## Installation

```sh
# this will install and open the app
# you will need Xcode installed
make setup
```

After you enable Permissions, as prompted on startup, open "Kbdcmd" app Applications directory or Spotlight .

## Usage

<kbd>right command</kbd> + <kbd>`</kbd> to assign a key to an app.

<kbd>right command</kbd> + <kbd>shift</kbd> + <kbd>`</kbd> to assign a key to a window.

<kbd>right command</kbd> + <kbd>[key]</kbd> to focus or cycle through the apps under a `[key]`.

holding <kbd>right command</kbd> will show all running applications with their key assigned.

## Dictation

Local, offline speech-to-text powered by NVIDIA's Parakeet TDT v3 model (25 languages) running on the Apple Neural Engine via CoreML. No third-party frameworks; model weights are downloaded once (~500 MB) from Hugging Face.

Before your first dictation, open Kbdcmd Settings and choose **Download** in the **Model** row under Dictation.

- **Auto (default):** Hold <kbd>fn</kbd> and speak, then release to transcribe. Double-tap <kbd>fn</kbd> for a hands-free session; press <kbd>fn</kbd> again to insert.
- **Hold:** Hold <kbd>fn</kbd> to record and release to transcribe. A short tap does nothing.
- **Toggle:** Tap <kbd>fn</kbd> to start recording and tap it again to transcribe.

Settings lets you change the transcribe shortcut from <kbd>fn</kbd> to a modifier plus a key, such as <kbd>⌥ Option</kbd> + <kbd>Space</kbd>. You can also choose the recording behavior, cancel key, and microphone. The cancel key discards an active recording without inserting text. The default cancel key is <kbd>esc</kbd>.
The General section also has a **Launch at login** switch. macOS may require approval in System Settings → General → Login Items.

Setup:

```sh
# download the model before using dictation
kbdcmd dictation download

# test the pipeline on an audio file
kbdcmd dictation transcribe recording.wav
```

If you use the default Fn shortcut, set System Settings → Keyboard → "Press 🌐 key to" → **Do Nothing** to avoid conflicts with the emoji picker or Apple Dictation. With this shortcut, combinations such as <kbd>fn</kbd> + arrow still work. Microphone permission is requested on first use. Dictation works best from the Kbdcmd app because the CLI daemon can't reliably prompt for mic access.

The model loads at app launch when already downloaded, unless model unloading is set to Immediately. The menu bar shows whether it is loaded. Settings lets you unload it manually or after a chosen idle period to free memory; the next dictation loads it again. You can also delete the downloaded model from Settings to reclaim disk space, then download it again there when needed. The model stays loaded during an active recording or transcription. `kbdcmd dictation status` shows the model cache state. The Parakeet model detects supported languages automatically and does not expose a preferred-language setting.



