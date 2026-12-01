# MakerGlance 3.9.10

- First-time setup preserves notification preferences and verifies that saved sessions belong to the selected creator. A library that fails to open keeps its saved history, and concurrent refreshes preserve each other's updates.
- Activity respects notification preferences while a refresh is running. Reconnecting refreshes private feeds even if an older refresh is still finishing. Removing a saved session stops private follow-up requests. Direct-message sync resumes long catch-up jobs and lets you remove an expired credential.
- Follower notifications open the MakerWorld profile when the service provides a verified handle. Later responses that omit the handle keep the verified link. Incomplete follower crawls preserve the last complete follower list.
- Reward history covers the saved retention period. Wallet figures retain their own currency. A failed Creator Center daily refresh keeps the saved chart for the same report period, and My Prints preserves known details when a response omits them.

Build 38 targets Apple Silicon Macs running macOS 14 or later.
