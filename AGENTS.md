# Working on the personal iOS fork

Start with [the v24 baseline and workflow](DEVELOPMENT.md). Keep changes on the personal line. The original README covers other builds too.

- Preserve the device-tested tag `crossfade-v24-stable` and the local files in `packages/stable/v24`. Build candidates separately. Never publish IPAs, reports or local device details.
- For playback bugs, use the existing Copy crossfade report before proposing a fix. Identify the earliest missing event, the evidence for the cause, and one test that could disprove it. If the report cannot distinguish causes, instrument the missing boundary first.
- Keep unrelated working paths unchanged. Batch related observations in one test. Reuse existing reports and verified artifacts. Prefer a local build from a clean commit. Avoid parallel CI jobs for the same change.
- Run the quick tests and relevant device checklist. State which checks ran. Only mark a build stable after the user confirms it on device. Keep the previous stable tag.
- Use concise progress updates and bounded waits. For a requested delivery, verify the file and destination in LocalSend and check Finished. If the phone is offline, retain the same candidate for retry.
