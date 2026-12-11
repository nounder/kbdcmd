# Keyboard Command

Command your Mac by jumping between windows and buttons like a ninja.

`kbdcmd` enables to assign windows and application to most useless key on the keyboard: the right command. Take a breath here, and think for a moment: when was the last time you used it? When you start using `kbdcmd` you will use it **all the time**!


## Installation

Build from source on macOS 15 or later with Xcode or the Xcode Command Line Tools that provide Swift 6.

```sh
make setup
```

`make setup` builds, installs, and opens `/Applications/Kbdcmd.app`. In Kbdcmd’s setup window, click **Open System Settings** and enable Accessibility access. If Kbdcmd is missing from the list, click **+** and add `Kbdcmd.app` from Applications.

To refresh permissions for an ad hoc build, run `SIGN_IDENTITY=- make setup-regrant`. It installs the new build and clears Kbdcmd’s Accessibility, Microphone, and Screen & System Audio Recording decisions. Use **Open System Settings** in Kbdcmd’s setup window to restore Accessibility access. Kbdcmd requests audio permissions when you start recording. If macOS asks you to reopen Kbdcmd after granting access, reopen the installed app directly.

For repeated local updates, run `make signing-cert` once, then `KBDCMD_REQUIRE_CERT=1 make setup`. The script generates a nonexportable private key in your login keychain and trusts the certificate for code signing by your macOS user account. Choose **Allow** if Keychain asks to sign the certificate, then approve the certificate trust prompt. Choose **Allow** each time Keychain asks to use the key during a build.

After that, run `make update` to build, install, and reopen Kbdcmd. The updater checks that the new build satisfies the installed app’s signing requirement before it quits the running copy. macOS can keep existing Accessibility, Microphone, and Screen & System Audio Recording permissions tied to that identity. Reserve `make reset-permissions` for troubleshooting.

If you created `kbdcmd-dev` with an older version of the script, rerunning it reuses the existing identity. To switch to the new settings, remove that identity from the login keychain and its certificate from the System keychain in Keychain Access, then run `make signing-cert` and `make setup` again. macOS may ask you to grant Accessibility and Microphone access again after changing the signing identity or updating an ad hoc build. See [macOS permissions troubleshooting](doc/TCC.md) if access appears enabled but Kbdcmd still asks for it.

Use the menu bar app for **Launch at login**. For a CLI-only setup, run `make build-cli` and then `./install-service.sh` to start the daemon at login. Grant Accessibility access to `~/bin/kbdcmd` if you need this setup. The same executable also provides commands that can inspect and control other apps.

Use the hardened CLI installed by `make build-cli` for direct Accessibility grants. Keep those grants off debug executables under `.build/debug`.

If the daemon stops because it needs Accessibility access, grant it in System Settings and run `./install-service.sh` again to start it.

Run `./uninstall-service.sh` to stop the daemon and remove its startup registration. You can still run `kbdcmd` commands after uninstalling the service. If you no longer need the executable to have Accessibility access, [revoke the CLI grant in System Settings](doc/TCC.md#revoke-cli-access).

## Usage

<kbd>right command</kbd> + <kbd>`</kbd> to assign a key to an app.

<kbd>right command</kbd> + <kbd>shift</kbd> + <kbd>`</kbd> to assign a key to a window.

<kbd>right command</kbd> + <kbd>[key]</kbd> to focus or cycle through the apps under a `[key]`.

holding <kbd>right command</kbd> will show all running applications with their key assigned.

If Kbdcmd stops responding, hold <kbd>right command</kbd> and <kbd>/</kbd>, then press and briefly hold <kbd>Q</kbd> to release the keyboard and quit Kbdcmd.

Open **Settings…** from the Kbdcmd menu bar icon. Under **General**, turn on **Launch at login** to start Kbdcmd automatically when you sign in. If macOS asks for approval, go to **System Settings → General → Login Items**. This section also lets you include minimized windows and windows from other Spaces when cycling.

## Dictation

Kbdcmd uses NVIDIA Parakeet TDT v3 for offline dictation. The model automatically recognizes 25 languages, including English and Polish, and runs locally through Core ML after download.

### First recording

1. Open **Kbdcmd → Settings… → Dictation** and make sure **Enable dictation** is on.
2. Click **Download** in the **NVIDIA Parakeet TDT v3** row. The download is about 500 MB. Settings shows transfer progress and then indicates when the model is loading into memory.
3. Focus a text field and hold <kbd>fn</kbd> while speaking. Release it to insert the transcript. macOS asks for Microphone access on first use.

If you try the shortcut before downloading the model, Kbdcmd points you to Settings without starting a recording. For the default <kbd>fn</kbd> shortcut, set **System Settings → Keyboard → Press 🌐 key to → Do Nothing** to avoid opening the emoji picker or Apple Dictation.

### Shortcut and recording settings

Click the current key in **Transcribe shortcut** to record a modifier plus a key, such as <kbd>⌥ Option</kbd> + <kbd>Space</kbd>. Press <kbd>esc</kbd> to cancel the edit or use the reset button to restore <kbd>fn</kbd>. The same shortcut works with all three modes.

- **Auto** (default). Hold the shortcut and release to transcribe, or press it twice to record without holding it. Press it again to finish.
- **Hold**. Hold the shortcut while speaking and release to transcribe. A quick tap does nothing.
- **Toggle**. Press the shortcut once to start recording and again to stop and transcribe.

Recordings have a five-minute limit. Kbdcmd discards the recording if you reach the limit while holding the shortcut. Hands-free recordings transcribe at the limit.

The **Cancel shortcut** discards a recording without inserting text. It defaults to <kbd>esc</kbd> and can also be set to <kbd>F12</kbd> or <kbd>Delete</kbd>. Choose a **Microphone** or leave it on **Default** to use the macOS default input at the start of each recording. **Mute system audio** temporarily mutes playback during recording.

**Format numbers, dates, and times** uses English rules, such as turning “ten thirty a m” into “10:30 AM”. Under **Custom vocabulary**, add one hotword per line for names, acronyms, or phrases that dictation often mishears. Increasing **Recognition strength** makes those phrases more likely to appear, including when you say something similar.

### Text insertion

Under **Insert text using**, **Clipboard paste** is the default. Choose **Direct insertion** to keep dictated text off the clipboard during insertion. If the field can't accept the text or focus changes before insertion, the dictation overlay offers **Copy transcript** for manual paste. Kbdcmd blocks insertion into recognized secure text fields and while macOS Secure Event Input is active.

With **Clipboard paste**, the transcript replaces the general clipboard contents and stays there until the clipboard changes. Clipboard managers may keep a copy. If the clipboard contains an item marked concealed or transient by another app, Kbdcmd offers **Copy transcript** so you can choose whether to replace it.

**Date snippets** use the same insertion setting, even when dictation is off. Type `tdf` for `YYYY-MM-DD` or `tds` for `YYMMDD`. **Clipboard paste** leaves the date on the clipboard. If another app has marked the clipboard contents as protected, Kbdcmd leaves the shortcut in place. **Direct insertion** replaces the shortcut only when the field lets Kbdcmd verify and select it.

### Model files and memory

Settings shows the full download size and status for **NVIDIA Parakeet TDT v3**, **LocalVQE**, and **LS-EEND AMI**. The Kbdcmd menu bar also shows Parakeet’s status.

- **Download** shows progress and checks file sizes and SHA-256 checksums against the pinned model revision before installing. Kbdcmd reuses verified files that are already on disk.
- **Load** puts a downloaded model into memory. **Unload** frees memory and keeps the files on disk. Each model has its own automatic unload delay, which defaults to five minutes.
- **Delete files…** frees disk space. Use **Download** when you want the model again.

For Parakeet, Kbdcmd verifies a private snapshot of the compiled model and reuses its path across launches so Core ML can reuse its cached preparation. On volumes that support copy-on-write cloning, the snapshot shares the model’s disk blocks. Other volumes need space for a copy. Deleting the Parakeet files also removes its verified snapshots.

When dictation is enabled, Kbdcmd preloads the downloaded model at app launch unless **Unload model** is set to **Immediately**. Turning dictation off disables **Load** and the automatic unload picker. You can still download or delete the files and manually unload a loaded model. If dictation is off when a download finishes, the files are saved and the model stays unloaded.

### Live meeting transcription

Open **Live Transcribe…** from the Kbdcmd menu bar, select the browser or app playing the call, and click **Start**. **Include microphone** is on by default so the transcript includes your voice as well as the call audio. On first use, grant Screen & System Audio Recording and Microphone access when macOS asks.

Press <kbd>Fn</kbd> + <kbd>M</kbd> to open **Live Transcribe**. With its window focused, use <kbd>⌘S</kbd> to start or stop, <kbd>⌘C</kbd> to copy the whole transcript, <kbd>⌘T</kbd> to toggle timestamps, <kbd>⌘P</kbd> to pause, or <kbd>⌘R</kbd> to resume. Use left Command when Right Command is reserved for app switching.

Kbdcmd captures playback from the selected app, including audible tabs in the same browser. A meeting uses the microphone selected at the start of the session, including after a pause. Muting yourself in the call leaves Kbdcmd’s microphone on. Kbdcmd uses the captured playback to reduce room echo on the microphone track and filters matching transcript lines that overlap in time. Headphones keep speaker playback out of the microphone and are the most reliable way to keep the two sources separate.

The transcript updates locally as people speak. Capture buffers audio while the models load and pauses if that buffer fills. **You** labels microphone speech and **Speaker** labels speech from the selected app. Each source has its own live waveform in the transcript panel. By default, everyone heard through the app shares the **Speaker** label. Click **Stop**, then **Copy Transcript** to copy the labeled transcript as plain text. Closing the window keeps the session running, and the menu bar shows a recording icon while capture is active.

**Stop** automatically saves nonempty transcripts under `~/Library/Application Support/kbdcmd/meeting-transcripts`. Open the **Transcripts** tab or choose **Transcripts…** from the menu bar to see the captured app, start time, recorded duration, and file size for each meeting. Select an entry to read it, then choose **Copy Transcript** or **Download** to keep a copy. Use **Delete…** in the list to remove a saved transcript after confirmation. Saved transcripts include the text, word timings, and speaker labels.

In the archive viewer, choose **Summarize → Apple Intelligence** to generate an English draft on this Mac. This requires macOS 26 or later and Apple Intelligence. Click a time or turn link to check a claim in the transcript, or choose **Copy Summary** to keep the draft. The archive stores the transcript independently of the summary.

Use **Pause** to stop capturing both sources and keep the transcript so far. **Resume** continues the same transcript with the same sources. Both controls are also available from the menu bar while a session is open.

Turn on **Timestamps** in the title bar to show elapsed recording time beside each turn and include it in copied transcripts. Elapsed time counts only recorded audio.

Before pressing **Start**, enable **Neural echo on untested setups** to use LocalVQE before calibrating your microphone and speakers. Enable **Label speakers** to group voices from the selected app as Speaker 1, Speaker 2, and so on. The options can run independently. Kbdcmd downloads models on first use and runs them locally. You can download and load a model in Settings before the meeting to reduce startup time. Text appears while the speaker model processes the latest words. **Stop** settles any remaining labels before saving. The transcript uses **Speaker** for uncertain sections. If an optional model fails to load, the meeting can continue with standard processing.

Enable **Refine after Stop** before starting a meeting to check difficult joins in the transcript. Kbdcmd temporarily keeps the first hour of cleaned audio on this Mac and uses the existing Parakeet model after **Stop**. The live transcript stays available to copy during this step. **Cancel refinement** saves the live transcript. Kbdcmd discards temporary audio when refinement finishes or is canceled.

Under **Settings → Live Transcription**, manage **LocalVQE** for echo cleanup and **LS-EEND AMI** for speaker labels. A paused transcript keeps its models in use until you stop it.

**Test performance** compares compute settings for Parakeet and the enabled meeting models using locally generated speech. Run it while Kbdcmd is idle after downloading those models. The settings show the measured load and replay times and save the selected profile for meetings with that model combination. **Use defaults** clears an optimized profile.

**Test echo setup…** compares standard cleanup and installed LocalVQE on the same captured audio. Stay quiet during playback, read the first prompt over playback, then pause playback and read the second prompt. The test compares false **You** words and words retained in both prompts, alongside echo measurements. Kbdcmd automatically uses a saved filter for the verified microphone and output setup. An inconclusive test preserves the previous choice.

### Command line

Build and install the CLI with `make build-cli`. If `~/bin` is outside your `PATH`, use `~/bin/kbdcmd` in these commands:

```sh
kbdcmd dictation download
kbdcmd dictation status
kbdcmd dictation transcribe recording.wav
```

For live dictation, use the menu bar app so macOS can prompt for microphone access.
