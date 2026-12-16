# MakerGlance 3.9.12

- Long charts draw faster, and opening the dashboard no longer loads full detail charts for every model. Latest gains stay visible even if today's net change is zero or the day just started.
- Private updates can recover after starting offline. A failed inbox category no longer holds up the others. Unchanged, ordered feeds need fewer requests between hourly checks.
- Matching boosts from the model count and the inbox now share one alert in either arrival order. Cleared rewards stop triggering extra lookups, and delayed reward alerts can arrive between scheduled refreshes.
- Missing thumbnails retry less often. Manual refresh can retry them immediately. Incomplete model pages, malformed balances and rate limits are handled more carefully.
- Quitting waits for pending preference saves and requested credential removal.

Build 40 targets Apple Silicon Macs running macOS 14 or later. The app is locally ad-hoc signed and has no Apple notarization. macOS may display a security warning.
