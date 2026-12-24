# Decisions

Recorded 2026-12-23. [Milestones](ROADMAP.md#milestones) track delivery. When a decision changes, link the entry that replaces it.

## Accepted

| ID | Decision | Reason |
| --- | --- | --- |
| D01 | Support music, video and books on Android and desktop. | Each medium needs its own navigation and progress while sharing a library. |
| D02 | Pin Blood 0.0.22, its standard store, packages, host sources and project skill together. | Pre-alpha APIs change. Test upgrades in isolation. Use a commit pin for a verified blocker. |
| D03 | Use a Blood CLI with a POSIX launcher, native SDKs and optional Nix tooling. | The native macOS UI test needs Xcode because Blood rejects a header symlink in the Nix SDK. |
| D04 | Write the core in Blood. [D63](#d63) supersedes the original plan for a Blood UI. Keep OS integrations behind narrow adapters. | Changing a library feature should not require new platform bindings. |
| D08 | Share one [agent guide](../AGENTS.md) and one [Blood skill](../.agents/skills/blood/SKILL.md). | All clients should see the same instructions. Keep the [upstream examples and license](../.agents/skills/blood/) together. |
| D09 | Exclude Claude models under the [contribution policy](../CONTRIBUTING.md#model-policy). | The same client can route tasks to different models. |
| D10 | Prioritize streaming while supporting local files and optional downloads. | A user can start immediately and keep a library across source changes. |
| D11 | Plan for cross-device sync. Separate saved state from device access now. | A track may be available from different sources on each device. |
| D12 | Keep the selected music entry and its position. Store video progress by cut and reading progress by edition and layout. | Pausing or watching video preserves music progress. Selecting B and then returning to A starts A at zero. Alternate cuts and translations can have different positions. |
| D13 | Issue a new load for each playback attempt and restore paused. | Delayed events from a previous attempt must never advance the queue. |
| D14 | Keep the [application boundary](ARCHITECTURE.md#application-boundary) independent of the UI toolkit. | Views can be replaced and workflows tested without a renderer. |
| D15 | Superseded by D29 for sequencing. Build [controls](UI.md#blood-components) as screens need them. Defer decorative motion. | Input, accessibility and navigation come first. |
| D16 | Use direct application methods and return changes keyed by item, playlist or load. | A view can refresh affected rows or time controls without copying state or subscribing to a global event stream. |
| D17 | Identify playlist occurrences separately from recordings and playback queue entries. | Removing a duplicate must preserve other rows, favorites and the active load. |
| D18 | Deliver the first complete user journey in music while preserving cut and edition identities. | One stream, save and restart exercises the application, provider and storage boundaries early. |
| D19 | Use Material 3 Expressive as the control reference for Blood. Reuse the Flutter navigation and layout ideas selectively. | Shared semantics and interaction states let compact and desktop layouts evolve independently. Visual approval remains open. |
| D23 | Copy the current album track order when adding it to a playlist. | Updated album metadata or a revised tracklist must preserve user edits, duplicate rows and the queue. |
| D24 | Scope queue identities to a session and keep original order during shuffle. | Unshuffling restores the user’s order with membership edits preserved. Delayed actions cannot target a new duplicate. |
| D25 | Restore persisted sessions paused with a fresh host session ID. | Keep progress and occurrence serials without accepting callbacks from the previous process. |
| D26 | Complete the headless domain across all media before product UI work. Version the public contract and allow internal fixes. | The Rust and Dart reference has gaps. Require scenario evidence before adopting behavior. |
| D27 | Use Flutter for the first integration trial. See [D63](#d63) for the ongoing client choice. | Exercise real workflows without building two new interfaces. |
| D28 | Retain Wasm as the provider artifact format. Keep the contract, kernel and trust implementation in the plugin repository. | Existing guests, signed releases and offline fixtures can be reused. Runtime selection remains open under D06. |
| D29 | Qualify a small Blood component catalogue before assembling new screens. Freeze current rendering and web probes as diagnostics. | The rejected Library layout demonstrated input and state sharing only. |
| D30 | Unsave removes only saved membership. Keep favorites, playlist entries, progress, playback and device copies intact. | Users can save and favorite independently. The legacy cascading delete would lose unrelated state. |
| D31 | Exclude failed sources per attempt and recheck provider state on retry. Only link verified complete downloads. | Temporary failures should leave durable source associations intact. |
| D32 | Reject exhausted queue allocations without mutation. Guard new playback and seek IDs against wraparound. | Reusing an identity can let stale events affect another occurrence. |
| D33 | Require the last successful seek token for subsequent samples on the same load. | A load ID alone cannot distinguish samples captured on either side of a seek. |
| D34 | A resumed download keeps its byte count and receives a fresh attempt ID. Verification publishes a unique source in the device catalog. | A paused worker can still produce callbacks after resume. Concurrent jobs must never revoke one another’s copies. |
| D35 | Expose provisional search results and merge by provider priority with canonical item deduplication. | A slow provider should not hide usable results. The final ordering must be independent of callback timing. |
| D36 | Store named bookmarks with the library. Keep the last reading location in the session. | Marking several passages must survive progress resets and reflow. Library JSON v2 reads v1 with an empty bookmark collection. |
| D37 | Manual skips follow effective queue order while music is active. Only repeat-all wraps. | Users can leave a repeated track. At a boundary, preserve the current load and pending seek. |
| D38 | Scope lyric timelines and video track choices to the current load. | An old response for the same recording or cut must never replace a new selection. |
| D39 | Keep long-lived Blood application handles on one native owner thread for the Flutter integration trial. | The macOS [probe](migration/flutter-bridge.md) demonstrates cross-thread refusal and queued delivery across Dart awaits. Android qualification remains open. |
| D40 | Verify known take and ISRC conflicts even for an exact provider reference or a user-selected candidate. Treat title and ISRC alone as review evidence. | Reused provider keys and inconsistent metadata must not merge distinct performances. A confirmed match still respects the existing source owner. |
| D41 | Store recording metadata in database v2 alongside library and session JSON. Upgrade v1 inside the save transaction. | Restored favorites and queues need display details even when their provider is offline. |
| D42 | Order history privacy controls with access events. Retain the sequence across clear and opt-out. | A delayed observation should never repopulate cleared history. |
| D43 | Use zero-based pages and UTF-8 byte offsets within edition sections. Validate bookmark bounds before opening. | Reflow and translation change the mapping between visible pages and text positions. The content adapter verifies character boundaries. |
| D44 | Validate the expected stream owner before explicit correction. Keep a single-use receipt for the latest correction per linked source in its originating catalogue. | Undo restores the previous fallback index where possible. Unlinking or a later correction invalidates that receipt. |
| D45 | Retry only transient playback failures. Carry forward the confirmed position and exclusions, allocate a fresh load and discard pending seeks. Permanent focus loss cancels automatic resume even during an interruption. | Old decoder callbacks cannot advance the queue or move the replacement playhead. Cancellation, revoked access and policy denial stop the request. |
| D46 | Compare offline progress against a common base per cut, edition or layout. Preserve unilateral clears and rewinds. Surface divergent edits as conflicts. | The furthest position can discard intentional rereading. Transport and conflict UI remain open under D22. |
| D47 | Save history, retention, opt-out and sequence together in database v3. Upgrade older databases with zero retention. | Upgrading a library must not silently start collecting playback history. A restart must preserve an explicit clear. |
| D48 | Scope playlist revisions to the host session and playlist. Require the displayed revision on edits from asynchronous clients. | Restored playlists start at revision zero. Another playlist or host must never accept that token. Revisions stay outside the portable snapshot. |
| D49 | Bind file verification to a fresh registry scope, file ID, item and attempt. Removal and revocation invalidate pending checks. | A late result must not restore a lost grant. The host still verifies file identity and access before linking or opening. |
| D50 | Keep a single active client on Application. Scope attachments by host session and generation. Reject detached and superseded callers. | A replacement view can read current playback and its favorite state without replaying missed events. |
| D51 | Accept lyrics replies only from the expected provider on the active music load. Advance on unavailable or unusable text. Surface transient errors and policy denials immediately. | A stale callback must never start another fetch or replace lyrics for a new load. |
| D52 | Merge saved and favorite membership independently by canonical item against a shared base. | For each boolean, two net changes from the same base agree. An unchanged field preserves the other device's change. Explicit intermediate intent requires an operation log. |
| D53 | Keep history recording and retention local. Exchange explicit accesses, removals and clears against the receiving device's known base. Reject divergent edits and suppress imports while recording is off. | Eviction does not imply deletion. A stale access cannot repopulate cleared history. The host must deduplicate operations and retain the original base for conflict resolution. |
| D54 | Use a declared provider access profile for host stream admission and resolution. Filter lyrics providers before planning and recheck before dispatch. | Enablement alone cannot authorize an unknown host provider. Stored links survive a capability downgrade. |
| D55 | The host owns transfer jobs and ordered privacy commands alongside Application. Observe availability through the shared device catalogue and record consumption through Application. | Download jobs and privacy changes outlive an attached view. A command can advance the privacy sequence without changing any visible rows. |
| D56 | Match portable playlist occurrences by replica and serial. Preserve surviving local entry keys. Order concurrent appends by replica then serial. | Conflicting identities, insertions between existing rows, incompatible reorders and delete versus move require reconciliation. An adapter must persist replica bindings before cross-device delivery. |
| D57 | Scope saved-page continuations to a client and revision. Require the current playlist revision on occurrence pages. Cap pages at 128 rows. | Membership changes can shift offsets and favorite changes can invalidate visible rows. |
| D58 | Navigate episodes manually in catalogue order. Ask for a cut when several are available, rechecking adjacency and ownership on selection. | Do not start a different episode automatically after an end event or stale selection. |
| D59 | Add five versioned payloads in checkpoint v4. Restore stream identity and order with all providers disabled until host verification. | File handles, downloads, permissions and correction receipts expire on restart. Older versions upgrade in the same transaction as the replacement row. |
| D60 | Keep language, theme, region and disabled providers device-local. Defaults for the headless adapter are English, system theme and world region. | Local opt-outs can restrict host permissions. A preference cannot grant access. Revisit locale selection during Flutter integration. |
| D61 | Use [API v1 fixtures](core/api-v1.md) for Flutter compatibility. Encode u64 as canonical decimal strings and cap these control messages at 4096 bytes. | Preserve precision in Dart JSON. Guard request order per host session and recover via attachment snapshots. The M4 native transport must preserve these semantics. |
| D62 | Persist explicit provider and media bindings in checkpoint v5. Keep the registry and its bounded codec in core. | Link order and opaque IDs survive together. Legacy stream numbers cannot identify a plugin by themselves. The host must reacquire grants independently. |
| <a id="d63"></a>D63 | Keep Flutter as the product UI and Blood as the application core. Suspend M7 and M8 indefinitely. D19 remains a design reference for frozen experiments. | A second client would require rebuilding and maintaining navigation, accessibility, animations and platform integration. Invest in the existing client and verify its end-to-end behavior first. |
| D64 | For user-saved provider downloads, the native host measures length and SHA-256 while streaming, re-checks the staged copy, and publishes it atomically under a host-minted identity. Stream URLs remain native-only and every start is an explicit user action. Accept provider misbehavior over valid HTTPS until the contract adds a trusted digest; keep live registrations session-scoped and published copies in a host-persisted catalog. | The pinned contract supplies no trusted length, digest or resume validator; host-measured re-verification preserves verify-before-publish without widening the URL boundary. See [provider downloads design](migration/provider-downloads-design.md). |

| D65 | Local folder imports are staged natively under a host-minted opaque folder ID, published through the Flutter host's verified `OfflineStore` pipeline, and deduplicated globally by SHA-256. Folder grants and paths stay native-only; API v1 exposes session-local `local_file.*` operations to link verified copies as `Source.File` and restore them on cold start. Stopping a folder keeps published copies, tracks, favorites and history. | One digest trust root and no path/URI crossing for folder imports, closing the `Source.File` linkage gap without changing core source selection. See [local folders design](migration/local-folders-design.md). |
| D66 | Keep the Flutter product client in this repository under `apps/flutter` alongside the Blood core, application and Dart SDK. The former `vehicoule`/`vehicoule-app` repository remains the legacy Rust and Compose reference. The plugin contract and trust code stay in the pinned sibling repository. | M6 changes span core, SDK, host and native adapters together; one repository removes cross-repository pins and CI checkouts while directory boundaries and dependency direction keep the core independent of the UI. See [Flutter build](core/flutter-build.md). |

## Under evaluation

| ID | Candidate | Evidence needed |
| --- | --- | --- |
| D05 | Android NativeActivity with Vulkan | The [probes](../probes/render/README.md) require a Vulkan image pass and a managed accessibility bridge on Blood 0.0.19. Verify TalkBack, lifecycle and frame pacing on hardware before choosing the host. |
| D06 | Runtime and adapter for Wasm providers | Evaluate the [provider options](#provider-options) against the [host requirements](ARCHITECTURE.md#providers). Measure startup, memory and package size. |
| D07 | Web client | Verify browser rendering, storage, background audio and provider access under CORS. |
| D20 | SQLite behind a versioned storage adapter | Verify transactions, migrations, indexed search, interrupted writes and a two-process restore on supported hosts. |
| D21 | Blood audio, Media3, libmpv or dedicated decoders | Compare format support, background controls, time to first audio, CPU and package size with the same workload. |
| D22 | Cross-device transport and conflict resolution | Preserve offline edits and stable identity without sharing device grants. Decide account policy before choosing a service. |

Book renderers and the [sync design](archive/PLAN.md#cross-device-sync) remain open. The project license is pending. Review the intended Claude exclusion and its impact on [F-Droid eligibility](https://f-droid.org/en/docs/Inclusion_Policy/) before distribution.

## Provider options

The application core runs as native Blood. D28 retains Wasm for independently distributed providers. D06 concerns the engine that executes them. The original plan (commit `1411b5e`, Providers section) also considered two alternatives for specific integrations.

| Integration | When it fits | Trade-off |
| --- | --- | --- |
| Blood compiled into the app | Trusted code shipped on the app release schedule | A provider fix requires a new app build. |
| Signed Wasm guest | Providers that need independent releases, including YTM | The host must enforce isolation, permissions and resource budgets. Rust and Blood are both candidate guest languages. |
| Declarative mapping | A fixed set of fields and transformations covers a real provider | Demonstrate coverage without adding arbitrary scripting before introducing a second format. |

These alternatives do not require implementing three backends. Keep downloaded native libraries outside the application process.

The [runtime audit](migration/audit/runtime.md#runtime-reuse-options-d06) identifies the Rust wasmi host behind a narrow adapter as the first candidate to test. The JavaScript probe lacks deterministic fuel accounting. A metered Blood-native engine remains unproven. The [offline replay](../probes/providers/replay.sh) uses a separate linker from the reference app and starts with fresh trust state. Its 32 checks establish guest behavior only within that harness.

The same signed releases and recorded responses passed through the Blood adapter on macOS arm64 and the [Android 14 emulator](STATUS.md#android-provider-check). Before closing D06, check reactivation, revocation, malformed output, cancellation during computation and deadlines without HTTP. Measure cold start, warm latency, peak memory and added package bytes. To compare guest languages, hold the engine and workload fixed and record guest size separately.
