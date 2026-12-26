# Personal LiveContainer workflow

## Stable v24

The user confirmed v24 on YouTube Music 9.51.1 with LiveContainer and SideStore. Tag `crossfade-v24-stable` points to `9bafe9e3c59b849ae2a552f8f9d82ff5aae823cf`. The original tweak came from [run 51900521504](https://github.com/amdspeaks/YTMusicUltimate/actions/runs/51900521504).

Run commands from the repo root in PowerShell. Python 3.10+ uses only the standard library.

```powershell
python tools/dev.py verify
python tools/dev.py stable
```

The second command prints the exact tested IPA path and SHA-256. For rollback, select that file in LocalSend and install it in LiveContainer with the same app identity. Back up app data before replacing an installation. No Git reset or rebuild is necessary.

The ignored folder `packages/stable/v24` holds the IPA, original YTMUltimate.zip and source.bundle. Copy this folder intact when migrating machines. The tag protects the source on GitHub. The private binaries exist only on this computer. Their hashes are pinned in tools/dev.py. Inspect the old source alongside current changes with `git worktree add --detach ../ytmu-v24 crossfade-v24-stable`. If the remote is unavailable, the local bundle contains the full tagged history.

## Fast path for a feature

1. Write the expected behavior, failure case and smallest device test. Check the relevant code and current report first. Make one focused change. Run `python -m unittest discover -s tests` and `git diff --check`. Review and commit the intended files locally.
2. Run `python tools/dev.py build`. This compiles clean HEAD offline inside the cached Docker image, checks the standalone tweak, then replaces the integrated dylib and resources in a copy of the verified v24 IPA. It validates ARM64, dependency compatibility, the resource bundle and unchanged app contents. It outputs the candidate IPA, tweak ZIP and SHA256.txt in a separate directory under packages/candidates. Names include the commit. The in-app crossfade version identifies the playback revision and can stay unchanged for unrelated features.
3. For delivery add `--send` to build or stable. This passes the file to the existing LocalSend desktop app. Confirm the selected filename and the intended iPhone, tap Accept and check Finished. If the app ignores the filename, select the printed path manually. For retries reuse the same file. The local executable path is in packages/localsend.txt or the LOCALSEND_EXE environment variable. No automatic network upload.
4. Record the tested commit, IPA digest and device result. Push once to personal when ready. For the next confirmed stable version, use a fresh tag and backup directory. Keep v24 available.

### Setup and fallback

Docker Desktop with Linux containers is configured here. Start it with `docker desktop start` when stopped. To recreate the toolchain once on another x86-64 host, run `docker build -t ytmu-local:v1 -f tools/Dockerfile tools`. The image caches Theos, the compiler and the 16.5 SDK. Rebuild it if those change. The SDK upstream and Ubuntu packages can change over time. An exact rollback always uses the archived IPA.

If Docker is unavailable, personal pushes touching build inputs trigger the LiveContainer workflow. For a manual build use the same workflow on personal. Run `python tools/dev.py build --run RUN_ID` with the numeric run ID. The tool checks the workflow and full HEAD commit, waits up to 20 minutes for completion, and downloads only the tweak. Both paths run tools/build.sh. A failed local build should be diagnosed before spending another CI run.

`python tools/dev.py replay` exercises packaging from the archived ZIP without compiling. The ZIP compression can differ from the original. For the tested app use stable. This workflow targets 9.51.1 only. New app versions or new dynamic dependencies need a separately verified base. Avoid loading a second standalone tweak alongside the integrated one.

## Playback knowledge

- Source/YTMCrossfade.m owns duration and enabled preferences. Both the settings slider and Source/CrossfadeButton.x use them. A hold opens the 1–12 second editor. Done commits, Cancel leaves preferences untouched.
- Source/CrossfadeQueue.x records up to 512 events in memory. Copy the report in Player Options before closing the app. The clipboard item expires after ten minutes. Save locally under packages if needed. Run `python tools/report.py packages/report.txt` for a short timeline. Compare two transitions in the same session. Zero means an unavailable ID. Compare title aliases separately. Counters are cumulative. Missing events can also reflect a truncated report.
- Expected order is request, playable data, armed fade, mixer handoff, sequence finish, activation, queue and title agreement. Late seeks can shorten or skip the overlap. Paired gains measure mixing activity. They cannot prove the correct song is audible.
- v20 showed the second mixer handoff without sequence finish or activation. The display accurately reflected the stale queue. v21 restored missing clip callbacks after checking the actual playing item, upcoming timeline and queue identity. Preserve guards for seeks, casting, repeat and manual track changes.
- v22 saw an off-mode retry load the next item but still armed an eight-second fade. v23 cleared stale duration and watched actual mixer state near track end even if the promotion callback never arrived. v24 added only the long-press editor. Keep render callbacks free of UI work and allocations.

## Device regression checklist

For UI-only changes start with the affected rows. Run all playback checks before promoting a new playback baseline. Record pass, fail or untested.

- [ ] Launch in LiveContainer. Open and dismiss search several times and check the keyboard.
- [ ] Tap crossfade once. Hold without toggling. Try 1, 8 and 12 seconds, Cancel and Done. Check Player Options and persistence after relaunch.
- [ ] Queue four distinct tracks from different albums. Let two consecutive fades complete. Check sound, title, artwork, scrubber, queue and lock screen.
- [ ] Disable after an overlap. Let two normal transitions finish. Re-enable and check the next fade.
- [ ] Seek to 20 seconds remaining, then try a separate late seek under 4 seconds. A skipped fade is acceptable if playback advances once.
- [ ] Pause, manually skip, change the queue and test repeat-one. Check for duplicate advances or unwanted playback. Test background playback and return to the app.
- [ ] On failure capture one report after the overlap and note the action just before it. Compare the first divergent event with the successful transition before another build.
