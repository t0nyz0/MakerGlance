# Verified inbox event fields

The inbox parser independently implements the following observed MakerWorld web schemas. The service is undocumented; this is bounded coverage rather than a claim to support every notification type.

The field relationships were checked on November 7, 2026 against MakerWorld's own public notification renderer, available in an existing local browser cache. No browser navigation, browser credential access, notification read action or account mutation was needed. The public scripts were inspected as source and were not executed or incorporated into this repository.

Primary references:

- [Current notification renderer](https://makerworld.com/_next/static/chunks/41623-70e23858eb71225c.js), SHA-256 `02f4035657070ea0b46b3b4101eb17bf0a45cf1c301f40f2a6e15a7d1e54892b`.
- [Earlier notification renderer](https://makerworld.com/_next/static/chunks/61073-026bddcf4fe0dd7d.js), SHA-256 `e6c71ff9bdb21f6136d097962b65619e707797c0b305ec5bacdef462f1662237`.

The web renderer selects numeric types and reads these payload fields. MakerGlance uses its own concise English summaries, with supplied names and context when present. It does not reproduce a remote template without its required data.

Additional checks on December 16, 2026 matched the [System notifications](https://makerworld.com/en/my/notification/system) list to event times and field names in the connected account. These checks identified support replies and temporary ticket closures. The [Boost Tokens](https://makerworld.com/en/boost) page confirmed how MakerWorld displays token expiry times.

| Type | Payload | Verified context |
| --- | --- | --- |
| 101 | `draftSliceFailed` | `draftInfo.instanceTitle`, `draftInfo.designTitle`; slicing failure |
| 104 | `instancePublished` | `instanceInfo.title`; published print profile |
| 106 | `instanceAddToDesign` | `instanceInfo.title`, `designInfo.title`, envelope `from`; includes a donated-profile variant |
| 107 | `draftImportFinished` | `draftImportInfo.successNum`, `draftImportInfo.failedNum`; import completion does not imply every import succeeded |
| 254 | `instanceRatingRemind` | `instanceInfo.id`, `instanceInfo.title`, `designInfo.title`, `designInfo.id` for a print-profile rating reminder |
| 368 | `auditSystem` | `content`, `contentDetail`, `opDesc`; review links lead to the copyright service |
| 401 | `system` | `systemInfo.title`, `systemInfo.newContent`; standard system-message variant |
| 412 | `systemForWeb` | `systemInfo.title`, `systemInfo.newContent`; web system-message variant |
| 414 | `ticketCustomerServiceReplyMW` | Support ticket reply. The payload can include `id` and `troubleId`. |
| 416 | `ticketCloseOverdueMW` | Temporary closure for inactivity. The payload can include `id` and `troubleId`. |
| 501 | `pointBoostingRightGet` | `expireAt` for a newly available Boost Token. A boost received on a model is a separate event. |
| 502 | `pointBoostingRightExpireRemind` | `expireAt` for a boost-token expiry reminder |
| 604 | `communityPostFollowingLatest` | `user.name`, `user.handle`, `user` identity; post by a followed creator |
| 811 | `newSubscriberForCreator` | `userInfo.name`, `userInfo.handle`, `membershipLevelInfo.title`; new subscriber in the System category |
| 815 | `newBadgeReceived` | `badgeTitle`, optional `sparkAward.milestone`; badge award |

Shared user and model IDs/covers follow the existing user/design objects. Missing values remain absent. Unknown types continue to show their numeric type and feed category. Adjacent type numbers are not evidence for another event's meaning.

For support tickets, MakerGlance keeps a link identifier only when the matching payload contains a single distinct `MU` number with 1–32 ASCII digits. Plain numeric IDs never acquire a prefix. Ambiguous notices open [Support Tickets](https://makerworld.com/en/my/support/tickets). The app does not store support correspondence. A print-profile reminder can link to a specific profile when both model and profile IDs are available.

For Boost Tokens, MakerGlance retains an expiry instant supplied with an explicit time zone and displays it in the Mac’s local time. A missing or unrecognized timestamp leaves the expiry unavailable. Saved notices with a verified expiry can display the local time after a time-zone change without rewriting the library.

## Saved-history repair

Before starting polling, the app repairs generic saved titles for these verified types. It cannot reconstruct names, membership tiers, expiry dates or models that an older parser discarded. Missing details are described explicitly; a subsequent response with the same server ID quietly enriches that existing event.

The repair does not create Activity entries, change IDs, read state, dismissals, notification preferences or seen-ID sets, or emit notifications. Existing dismissed entries remain dismissed. Supplied model IDs are also added to existing Activity when later verified. A bounded dictionary of sanitized display fields is saved with new parsed events. A sparse later response merges those fields for the same ID/type and preserves already verified context, including across restart. This stores selected display metadata, not raw payloads.

The local connection report records bounded inbox type and field-name summaries for the newest page of each feed category. It excludes field values, message IDs, names, message bodies and credentials. It does not retain raw inbox payloads.

## Activity links and boost times

Activity, dashboard, menu bar and macOS notification clicks use the same destination rules. Links use known paths on makerworld.com. The app never follows a URL supplied in notification text. Comments (201), ratings (251) and replies (202) use a numeric model ID and the corresponding discussion ID, with reply types 1, 2 and 4. Without a verified discussion target the Comments section opens. A summary opens a website only when all items resolve to the same URL.

For a single model boost the original MakerWorld inbox time takes priority over the polling time. A matching model ID and resulting count must identify one inbox event. A points receipt can supply the sender and credit time when exactly one positive boost receipt for the model falls between consecutive public readings with a gain of one. The row identifies that source. Conflicting evidence cancels the attribution. Aggregated increases keep the observation time. These repairs preserve activity IDs and do not replay alerts.

## Validation boundaries

Synthetic fixtures exercise the verified shapes, missing fields, conflicting payloads, HTML cleanup, length limits, quiet repair, restart persistence, preferences, dismissals, enrichment, sparse refetch and baseline/deduplication. They use fictional identities and do not prove availability of every live-service variant. Public cached code establishes the schema used by that renderer; it is not a guarantee against future upstream changes.
