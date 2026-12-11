# Writing

This folder is the library behind opt-in "Save my writing"; `Sources/Writing/` is the app bridge to it and `Sources/TranscriptedKeyboard/` is the keyboard that feeds it. This doc covers all three.

## Rules

- **Writing never sends text.** Analytics are setup booleans and scope only. No writing text, app names or bundle IDs leave the device, and `DiagnosticsMetadataRedactor` keeps text out of `writing-diagnostics.log`.
- **Text stays local and scrubbed.** Password managers are always excluded (`DefaultExcludedApps`), and `WritingAppScope` gates capture on both the keyboard and the app side. Every closed entry goes through `WritingSecretScrubber` before it reaches disk.
- **The app owns every disk write.** The keyboard only sends events. Day-file folders are 0700 and files 0600. The recovery journal holds closed, scrubbed entries only, never raw or open events. "Delete all saved writing" erases the recovery journal too, even when the runtime is stopped.
- **Quit doesn't drop typing.** `finishWritingForTermination()` stops taking new batches only after the last closed entry is durable on disk.
- **Legacy cleanup deletes carefully.** `LegacyWritingDataCleanup` refuses symlinks and paths outside its root, and at launch it never touches `captures/writing/` day files.
- **The library doesn't reach into the app.** Paths, preferences and analytics are injected from `Sources/Writing/`. Nothing in `Sources/TranscriptedWriting/` reads app types or app storage paths.
- **Peer auth on every message.** In release builds each side checks the other process's signing identifier and team from the kernel audit token, and each batch must carry the current in-memory secret the app handed out for that connection. `TRANSCRIPTED_WRITING_ALLOW_UNSIGNED_LOCAL_PEER=1` relaxes signing in DEBUG builds only; never let it work in release.
- **Keyboard install stays off the main thread.** The copy and signature checks run detached; only Text Input Sources calls come back to main, and `TISRegisterInputSource` runs only for a fresh copy or an unlisted keyboard.
- **Tests never touch real Input Sources or user state.** `WritingKeyboardInputSource` takes a fake in tests, and `DiagnosticsLog` honors `TRANSCRIPTED_DISABLE_FILE_LOGGER=1`.
- **`Core/` ships in two binaries.** It's compiled into the app and again into the keyboard bundle, so keep it free of AppKit, IMKit, processes and IPC (the Mach transport is the one exception), and make anything the app uses `public`.
