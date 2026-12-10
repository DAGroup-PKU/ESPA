# Mac app automation verification

Implemented an optional, authenticated host MCP service for Mail, Calendar and
Reminders; installed as a per-user login agent with a loopback-only listener.
The owner-only `capabilities.connectMacApps({})` route verifies the bridge and
creates or refreshes an encrypted MCP capability without exposing the token.
Existing tool approvals, account scoping and connection removal still apply.

Verified on the development Mac:

- 12 deterministic bridge tests: HTTP authentication, rejection of browser
  origins, payload and timezone validation, disabled writes, concurrent write
  deduplication, persistent receipts and uncertain outcomes.
- JXA compiled against the installed macOS runtime; app commands/properties were
  checked against the installed Mail/Calendar/Reminders scripting dictionaries.
- Official MCP client initialized, discovered the initial eight tools and read bridge
  status. This opened no app and read no mailbox/calendar data.
- Both host loopback and Docker host access returned successful health responses.
- The existing ESPA `verifyMcpInstall` implementation inside the API container
  authenticated and discovered all eight tools using its normal private-endpoint
  policy.
- Six API tests verified deployment-owner authorization, missing provisioning,
  endpoint policy, credential protection, reconnect behavior and failure handling.
- 44 existing app/integration tests passed. API TypeScript and changed TypeScript
  formatting checks passed.

No email was sent, calendar event or reminder created, conferencing service
booked, or messaging app operated. First use still requires macOS Automation
permission and an account already signed in to the relevant app. Calendar
selection uses a stable identifier, so calendars with the same display name do
not select the wrong account.

The desktop extension adds four allowlisted GUI tools with a compiled Swift
AppKit/Accessibility/ScreenCaptureKit helper. Twelve additional deterministic
Python tests cover the application allowlist, forbidden scripts/keys, coordinate
bounds, expiration, single-use tokens, app mismatch, fresh observation replacement,
MCP image content, disabled writes and action receipt replay. Swift compilation
passed. Real app screenshots/actions were not exercised; the status tool reports
which apps and OS permissions are available, and missing permissions block control.
A dispatched input event is not evidence that the requested app task completed.

The related local-model API review added 22 offline tests. It corrected epoch
timestamps and source-link field mapping, bounded response streaming, redacted
tokens from progress messages and checked host authorization and job data. These
tests and API type checks passed. Deployment environment changes were validated
with Compose without restarting the existing PA services.


## MCP image delivery regression

The installed-connector path was tested offline through the actual MCP SDK protocol parser, InstalledConnectorProvider, connectorTool, and Pi runtime, using a synthetic one-pixel PNG. A vision-capable model receives an image content block plus the observation text. A text-only model receives the observation/accessibility text and an explicit cannot-inspect-image notice; the image is withheld. Neither path serializes image bytes into text or persisted effect details. MCP structuredContent and isError are preserved; unsupported, invalid, oversized, or excess images produce an explicit omission notice.

Validation: 240 tests passed across MCP image conversion, model image handling, runtime dispatch, installed connectors, MCP connector, and connector execution. Adapters TypeScript check and Biome check passed. This is protocol/runtime validation, not a live application action. No real app screenshots, clicks, messages, or meetings were performed.


## Independent app readback

Added Calendar exact calendar/event-ID reads and Reminders exact list/item-ID reads.
They query current application fields with fixed JXA and never enumerate an entire
event/reminder collection. Python tests cover strict identifiers, unavailable write
permission, and repeated reads reaching the app runner instead of receipts. Node VM
tests execute the actual JXA source against synthetic app objects that reject full
collection reads and writes. A real Python fixture MCP HTTP server is exercised by
the real SDK and InstalledConnectorProvider; repeat reads return changed fixture
values and a missing ID returns not_found. These are offline tests, not claims of
live calendar/reminder success.

The exact local-bridge read classification is covered against unknown MCP origins,
missing credentials, forged JSON metadata, route changes, write hints and hidden
arguments. Executor tests cover direct and lazy dispatch, explicit ask/deny rules,
and existing automatic review for external content. No generic tool-name approval
rule was relaxed.
