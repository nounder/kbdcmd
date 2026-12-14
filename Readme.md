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

Kbdcmd recognizes speech on this Mac. **Dictation** defaults to Parakeet TDT v3 and **Live Transcribe** defaults to Cohere Transcribe 2 Nano in Verbatim mode. Choose each model independently under **Settings → Speech models**. A recording keeps its recognizer through pause, resume, and the final pass. If both features use the same model, Kbdcmd shares the downloaded files and reuses the loaded model when the language and compute settings match.

| Recognizer | When to use it | Setup |
| --- | --- | --- |
| [Parakeet TDT v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) | Fast dictation and live previews in 25 languages, including English and Polish. Supports hotwords. | About 483 MB with the default INT8 encoder |
| [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) | An alternative for noisy speech with the same languages and hotwords. | About 632 MB |
| [Cohere Transcribe 2 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) | Detects 14 languages including Polish, English, Japanese, and Arabic. Longer previews can take more time. | About 585 MB |
| [Apple Speech Analyzer](https://developer.apple.com/videos/play/wwdc2025/277/) | Choose a language separately for each use. macOS lists supported languages and manages their files. | A supported Mac with macOS 26 or later and a build made with the macOS 26 SDK or newer |

The three downloadable models run directly through Core ML. Apple Speech Analyzer uses the speech assets managed by macOS. Recognition runs locally and never sends the recording to a transcription service. The command-line dictation tool keeps its own Parakeet TDT v3 workflow.

[Compare English and Polish accuracy and speed for dictation and Live Transcribe](doc/speech-model-comparison.md).

### First recording

1. Open **Kbdcmd → Settings… → Dictation** and make sure **Enable dictation** is on.
2. In **Speech models**, click **Download** beside the model if needed, then select it in the **Dictation** column. For Apple Speech Analyzer, open **Options** on its row, choose a **Dictation language** and download it if prompted. Allow time for the first load while Core ML prepares a downloaded model for this Mac.
3. Focus a text field and hold <kbd>fn</kbd> while speaking. Release it to insert the transcript. macOS asks for Microphone access on first use.

If you try the shortcut before downloading the model, Kbdcmd points you to Settings without starting a recording. For the default <kbd>fn</kbd> shortcut, set **System Settings → Keyboard → Press 🌐 key to → Do Nothing** to avoid opening the emoji picker or Apple Dictation.

### Shortcut and recording settings

Click the current key in **Transcribe shortcut** to record a modifier plus a key, such as <kbd>⌥ Option</kbd> + <kbd>Space</kbd>. Press <kbd>esc</kbd> to cancel the edit or use the reset button to restore <kbd>fn</kbd>. The same shortcut works with all three modes.

- **Auto** (default). Hold the shortcut and release to transcribe, or press it twice to record without holding it. Press it again to finish.
- **Hold**. Hold the shortcut while speaking and release to transcribe. A quick tap does nothing.
- **Toggle**. Press the shortcut once to start recording and again to stop and transcribe.

Recordings have a five-minute limit. Kbdcmd discards the recording if you reach the limit while holding the shortcut. Hands-free recordings transcribe at the limit.

The **Cancel shortcut** discards a recording without inserting text. It defaults to <kbd>esc</kbd> and can also be set to <kbd>F12</kbd> or <kbd>Delete</kbd>. Choose a **Microphone** or leave it on **Default** to use the macOS default input at the start of each recording. **Mute system audio** temporarily mutes playback during recording.

**Format numbers, dates, and times** uses English rules, such as turning “ten thirty a m” into “10:30 AM”.

### Text insertion

Under **Insert text using**, **Clipboard paste** is the default. Choose **Direct insertion** to keep dictated text off the clipboard during insertion. If the field can't accept the text or focus changes before insertion, the dictation overlay offers **Copy transcript** for manual paste. Kbdcmd blocks insertion into recognized secure text fields and while macOS Secure Event Input is active.

Both modes support these independent switches under **Settings → Dictation → Text insertion**. Smart spacing and Smart capitalization are on by default.

- **Smart spacing** adds missing spaces before and after new text, including when you replace a selection. Two separate dictations become “Testing now. Testing again.” It respects existing whitespace, brackets, closing punctuation, and Chinese, Japanese, and Korean characters.
- **Smart paragraphs** is off by default. In a long dictation, Kbdcmd adds a blank line after the sentence that brings a paragraph to 45 words or to four sentences of at least four words each, whichever comes first. Short replies count toward the word total. Existing line breaks stay in place and restart both counts.
- **Smart capitalization** adjusts the first word to fit its sentence. For example, “Store today” after “I went to the” becomes “store today”. A new sentence, line, or list item starts with a capital. Kbdcmd preserves “I”, acronyms, mixed case, and custom vocabulary.

Smart spacing and Smart capitalization use short ranges next to the selection from macOS Accessibility. Kbdcmd processes them locally and discards them. If a field doesn't expose cursor context, capitalization treats the dictation as a new sentence and spacing adds a trailing space. Smart paragraphs works entirely from the dictated text on your Mac. These switches apply only to dictation.

With **Clipboard paste**, the transcript replaces the general clipboard contents and stays there until the clipboard changes. Clipboard managers may keep a copy. If the clipboard contains an item marked concealed or transient by another app, Kbdcmd offers **Copy transcript** so you can choose whether to replace it.

**Date snippets** use the same insertion setting, even when dictation is off. Type `tdf` for `YYYY-MM-DD` or `tds` for `YYMMDD`. **Clipboard paste** leaves the date on the clipboard. If another app has marked the clipboard contents as protected, Kbdcmd leaves the shortcut in place. **Direct insertion** replaces the shortcut only when the field lets Kbdcmd verify and select it.

### Word replacements

Open **Settings → Speech models → Word replacements** to correct recurring recognition mistakes with any speech model. Add original variants such as **git hub, get hub, git hubb** and enter **GitHub** as the replacement. Separate variants with commas or Return. Press Backspace in the empty input to edit the last variant.

Use **Try a sentence** to preview the current rule for each feature. Click **Add** or press <kbd>⌘</kbd> + <kbd>S</kbd> to save. You can search saved rules by the replacement or any original variant.

New rules apply to **Dictation** by default. Enable **Live Transcribe** on a rule to apply it to both sides of a meeting. You can use different replacements for the same phrase in the two features. Changes take effect on the next recording.

Kbdcmd matches whole words and phrases without regard to case. The longest match wins. It inserts your spelling exactly once, so another rule cannot rewrite the result. Dictation applies replacements before smart formatting in both insertion modes. Date snippets are unaffected.

Live Transcribe matches each speaker turn separately. The displayed, copied and saved transcript uses the corrected text. Existing transcripts stay unchanged. Original words remain in the local timing data for speaker attribution, so word replacements are unsuitable for redacting sensitive information.

### Model files and memory

In **Settings → Speech models**, select one model in each column. You can select the same row for both **Dictation** and **Live Transcribe**. A recording locks its own column.

Under **Custom vocabulary**, enter one name, acronym, or phrase per line. Both Parakeet models share this list. The hint shows which features use it for recognition. Increasing **Recognition strength** makes those phrases more likely to appear, including when you say something similar.

Open **Options** on the **Cohere Transcribe 2 Nano** row to choose a mode for each feature. **Clean** (the Dictation default) can omit fillers and repeated words. **Verbatim** (the Live Transcribe default) aims to keep them. Results vary by language. Both modes share one local model and detect the language automatically. You can set these preferences before selecting Cohere.

Open **Options** on the **Apple Speech Analyzer** row to see installed and available languages. You can choose a language and region for **Dictation** and **Live Transcribe** independently, even before selecting Apple in the table. Click **Download** to install a missing language on this Mac. Changing a language keeps your current speech model selected.

- **Download** shows progress and checks file sizes and SHA-256 checksums against the pinned model revision before installing. Kbdcmd reuses verified files that are already on disk.
- **Installed** means the files are on disk. **Loaded** means the model is also in memory. Open **Options** on its row to **Load** or **Unload** it manually. **Unload idle models** applies to each speech model independently and defaults to five minutes.
- To free disk space, choose a replacement in any column that uses the model, then open **Options → Delete files…** and confirm.

In **Settings → Live Transcription**, use the **Enabled** switches for LocalVQE echo cleanup and [pyannote Community-1](https://huggingface.co/FluidInference/speaker-diarization-coreml) speaker labels independently. Open **Options** on either row to load or unload the model, set its **Unload when idle** timer, or delete its files.

The menu bar shows the selected dictation model when idle and the live model during a meeting.

Kbdcmd verifies a private snapshot of each downloaded speech model and reuses its path across launches so Core ML can reuse its cached preparation. On volumes that support copy-on-write cloning, the snapshot shares the model’s disk blocks. Other volumes need space for a copy. Deleting a model also removes its snapshots.

Kbdcmd prepares an installed dictation model at launch when dictation is enabled. Opening **Live Transcribe** also starts preparing its selected model, unless a tuned profile needs the actual meeting setup. Set **Unload idle models** to **Immediately** to skip preloading. A model stays in memory while either feature is using it.

### Live meeting transcription

Before your first meeting, download Cohere Transcribe 2 Nano under **Settings → Speech models** or select another available model in the **Live Transcribe** column. Open **Live Transcribe…** from the Kbdcmd menu bar, select the browser or app playing the call, and click **Start**. **Include microphone** is on by default so the transcript includes your voice as well as the call audio. On first use, grant Screen & System Audio Recording and Microphone access when macOS asks.

Press <kbd>Fn</kbd> + <kbd>M</kbd> to open **Live Transcribe**. With its window focused, use <kbd>⌘S</kbd> to start or stop, <kbd>⌘C</kbd> to copy the whole transcript, <kbd>⌘T</kbd> to toggle timestamps, <kbd>⌘P</kbd> to pause, or <kbd>⌘R</kbd> to resume. Use left Command when Right Command is reserved for app switching.

Kbdcmd captures playback from the selected app, including audible tabs in the same browser. A meeting uses the microphone selected at the start of the session, including after a pause. Muting yourself in the call leaves Kbdcmd’s microphone on. Kbdcmd uses the captured playback to reduce room echo on the microphone track and filters matching transcript lines that overlap in time. Headphones keep speaker playback out of the microphone and are the most reliable way to keep the two sources separate.

The transcript updates locally as people speak. Capture buffers audio while the models load and pauses if that buffer fills. **You** labels microphone speech and **Speaker** labels speech from the selected app. Each source has its own live waveform in the transcript panel. By default, everyone heard through the app shares the **Speaker** label. Click **Stop**, then **Copy Transcript** to copy the labeled transcript as plain text. Closing the window keeps the session running, and the menu bar shows a recording icon while capture is active.

Click the app name or pencil above the transcript to name a meeting while recording, while paused, or after **Stop**. Press <kbd>Return</kbd> to save or <kbd>Esc</kbd> to cancel. Stopping while you type keeps the name you entered. Clear the name to show the app name again.

**Stop** automatically saves nonempty transcripts under `~/Library/Application Support/kbdcmd/meeting-transcripts`. Click **Saved to Transcripts** to open the saved copy, or open **Transcripts** to search by title, app, date, or start time. With four or more characters, search also checks the transcript text.

In **Transcripts**, click **…** or right-click a row to **Copy Transcript** or **Download** without opening it. Both actions use the saved transcript text. **Download** suggests a `.txt` filename with the meeting title and timestamp.

Use **… → Rename…** or click the title in an open transcript. Renaming keeps the source app, date, text, word timings, and speaker labels intact. Use **… → Delete…** to remove a saved transcript after confirmation.

In the archive viewer, choose **Summarize → Apple Intelligence** to generate an English draft on this Mac. This requires macOS 26 or later and Apple Intelligence. Click a time or turn link to check a claim in the transcript, or choose **Copy Summary** to keep the draft. The archive stores the transcript independently of the summary.

Use **Pause** to stop capturing both sources and keep the transcript so far. **Resume** continues the same transcript with the same sources. Both controls are also available from the menu bar while a session is open.

Turn on **Timestamps** in **Options** before recording to show elapsed recording time beside each turn and include it in copied transcripts. Elapsed time counts only recorded audio.

**Neural echo on untested setups** is on by default. When you include the microphone, Kbdcmd uses LocalVQE unless **Test echo setup** has saved a filter choice for that microphone and speaker combination. You can turn off this default in **Options** before pressing **Start**.

Enable **Label speakers** to group voices from the selected app as Speaker 1, Speaker 2, and so on. The options can run independently. Kbdcmd downloads these optional models on first use and runs them locally. You can download and load a model in Settings before the meeting to reduce startup time. Text appears while the speaker model processes the latest words. **Stop** settles any remaining labels before saving. The transcript uses **Speaker** for uncertain sections. If an optional model fails to load, the meeting can continue with standard processing.

Enable **Refine after Stop** before starting a meeting to check difficult joins in the transcript. Kbdcmd temporarily keeps the first hour of cleaned audio on this Mac and uses the selected Live Transcribe recognizer after **Stop**. The live transcript stays available to copy during this step. **Cancel refinement** saves the live transcript. Kbdcmd discards temporary audio when refinement finishes or is canceled.

**Label speakers** uses a separate 21.6 MB Core ML download with any of the four speech recognizers. Kbdcmd compares voices in overlapping ten-second windows. It keeps speaker numbers across pauses and starts fresh for each meeting. Very brief or overlapping replies can remain unnumbered. A paused transcript keeps its models in use until you stop it. [How Kbdcmd assigns labels and how we tested it](doc/meeting-speaker-models.md)

When either Parakeet model is selected for Live Transcribe, **Test performance** compares compute settings for that model and the enabled meeting models using locally generated speech. Run it while Kbdcmd is idle after downloading those models. The settings show the measured load and replay times and save the selected profile for meetings with that model combination. **Use defaults** clears an optimized profile.

**Test echo setup…** compares standard cleanup and installed LocalVQE on the same captured audio. Stay quiet during playback, read the first prompt over playback, then pause playback and read the second prompt. The test compares false **You** words and words retained in both prompts, alongside echo measurements. Kbdcmd automatically uses a saved filter for the verified microphone and output setup. An inconclusive test preserves the previous choice.

### Command line

Build and install the CLI with `make build-cli`. If `~/bin` is outside your `PATH`, use `~/bin/kbdcmd` in these commands:

```sh
kbdcmd dictation download
kbdcmd dictation status
kbdcmd dictation transcribe recording.wav
```

For live dictation, use the menu bar app so macOS can prompt for microphone access.
