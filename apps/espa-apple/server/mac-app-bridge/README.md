# Mac apps for ESPA

An optional per-user MCP bridge for the Mac's signed-in **Mail**, **Calendar** and
**Reminders** apps. It uses macOS Automation; no email password is requested or
copied into ESPA. It is shared by the connected web/iPhone session through the PA
server. The native offline conversation remains separate.

The full distribution includes `install.py`. This snapshot omits the script. With the full distribution, open this directory in Terminal on the Mac and run the following command.

```sh
python3 install.py --allow-writes
```

This installs a login LaunchAgent, generates a private token (directory 0700,
token/receipts 0600), and binds **127.0.0.1:8766 only**. Without `--allow-writes`,
the bridge only offers status/account/list discovery and receipt lookup. Re-run
without the flag to disable actions. Stop with `python3 install.py --stop`.
No apps are opened and no account is read by installation or health checks.

Release installers can supply `--desktop-app "/path/to/DAPA Mac Control.app"`
and `--app-helper "/path/to/DAPA App Bridge.app"`, together with
`--python-executable "/stable/runtime/bin/python3"`. Sibling app bundles are
also detected automatically. The app identity, executable path and code signature
are verified before replacing the installed helper; packaged installs never invoke
`xcrun`. Without a packaged app, development installation still compiles and signs
the Swift helper with Apple's command-line tools. The runtime must already be in
a stable installed location: temporary folders, Downloads, caches, translocated
apps and mounted installer volumes are rejected. Existing private tokens remain
unchanged. Scripts are copied to the protected application-support `bin` directory.
Use `--no-start` to prepare the LaunchAgent without stopping or starting the service;
the parent installer can then control its lifecycle. `--no-start` still updates
installed files, so it is intended for a coordinated install, not a dry run.

`DAPA App Bridge.app` is the separate signed Automation helper (`org.dapa.appbridge`).
Its native executable runs only the bundled `Contents/Resources/apps.js` through
OSAKit, with JSON passed as an AppleEvent argument. The native boundary independently
validates fixed operations, destinations, field names, dates and size limits. No
model-supplied script, shell command or executable path is accepted. The installer
checks the Apple Events entitlement, usage description and exact release script;
it does not modify the signed bundle after verification. The desktop helper keeps
its existing `org.dapa.maccontrol` identity and its separate Accessibility/Screen
Recording permissions. Missing Automation helpers produce an installation error;
the bridge does not silently fall back to a generic `osascript` process.
Development fallback uses an ad-hoc signature; rebuilding it can require a fresh
macOS permission decision. Release packaging should sign the immutable bundle with
its stable Developer ID identity and preserve that signature during installation.

For the managed ESPA deployment, the installer/provisioning step places the token
in the API's private `DAPA_MAC_APPS_TOKEN` environment variable. The deployment
owner then chooses **Mac apps** in integrations: `capabilities.connectMacApps`
verifies the bridge and stores the credential in ESPA's encrypted vault without
displaying it or asking the user to paste it. Other server users cannot use this
shortcut to access the host Mac. Reconnecting refreshes the same installation.
The server must be rebuilt/restarted after its private environment is provisioned.

For a manually managed installation, add an MCP connection instead:

- URL from Docker on the same Mac: `http://host.docker.internal:8766/mcp`
- URL from a server running directly on that Mac: `http://127.0.0.1:8766/mcp`
- Authentication: Bearer; use the token in
  `~/Library/Application Support/DAPA/AppBridge/token` in the protected connection
  credential field, **never in the conversation**. ESPA encrypts it in its vault.
- The self-hosted API and worker need `MCP_ALLOW_PRIVATE_ENDPOINT=true`.

Do not expose the port on the LAN or internet. A remotely hosted server needs a
separately secured tunnel; do not change the bind address to solve connectivity.
If Docker cannot reach the loopback service, diagnose Docker Desktop host access
instead of opening an unauthenticated network listener.

On first use, macOS asks permission for **DAPA App Bridge** to control each
app. Allow the intended app under **System Settings → Privacy & Security →
Automation**. An email account must already be set up in Mail. The Mac must remain
awake and the user logged in. Shared/iCloud calendars and reminders sync according
to the user's macOS account settings; ESPA does not silently enable iCloud.
The signed helper's identity makes the intended authorization clear; authorization
is still unknown until the requested app read actually succeeds. The bridge kills
and waits for its own helper after a 20-second timeout, but never kills a target app
or system permission dialog. An interrupted write remains uncertain and is not
automatically replayed.

Offline native checks: `python3 -m unittest -v test_app_helper.py`. This compiles a
separate signed fixture bundle, exercises the real OSAKit JSON parameter round-trip
without constructing any app, and validates/refuses operation schemas without
executing them. `--self-test` is a fixed harmless protocol check; `--validate-only`
checks stdin and explicitly reports `executed:false`. Neither proves OS app access.

## Available actions

- Discover Mail senders and send a requested email to exact addresses. A successful
  receipt says **submitted to Mail**, not delivered to a recipient.
- Discover calendars and create an event with timezone-qualified start/end and an
  optional notification. This does **not** book a Zoom/Tencent meeting or invite
  attendees. Use the corresponding connected service first, then store its link.
- Discover reminder lists and create a reminder with due time and alert. macOS
  notification settings determine whether the system displays the alert.
- Read one current Calendar event by `calendar_id` + `event_id`, or one Reminders
  item by `list_id` + `reminder_id`. The identifiers come from discovery and creation.
  The query targets only that item, returns its actual title, dates and alerts, and
  says `not_found` when it is absent. It never enumerates all events/reminders.
- Read a previous action receipt using its stable `request_id`. A receipt is cached
  attempt history, not an independent check of the app's current state.

Each write requires a stable request ID. The bridge claims it in SQLite before
acting. Duplicate requests return the stored receipt; changed arguments using the
same ID are rejected. If the process/app stops after beginning, the result remains
**uncertain** and is never automatically replayed. Check the app before creating
another action. Only fixed JXA operations are available; tool input cannot run
arbitrary scripts or shell commands. Text, recipients, timestamps and size limits
are validated before any app access. App errors do not expose raw private output.

## WeChat, Zoom and Tencent Meeting desktop control

The optional signed **DAPA Mac Control** helper adds four tools:
`mac_desktop_status`, `mac_desktop_activate`, `mac_desktop_observe` and
`mac_desktop_act`. The same MCP connection exposes them on Mac and the connected
phone session; the Mac must stay awake and signed in. This is host-side control,
not iPhone cross-app control.

Run the installer after updating this directory. It compiles the helper using
Apple's installed command-line tools. The app is placed at:
`~/Library/Application Support/DAPA/AppBridge/bin/DAPA Mac Control.app`.
In **System Settings → Privacy & Security**, add this helper to **Accessibility**
and **Screen & System Audio Recording**. Status checks do not ask for permission
or capture a screen. The user signs into the target apps themselves. WeChat/Zoom
must be installed separately if status reports them missing.

The allowlist is fixed to WeChat (`com.tencent.xinWeChat`), Zoom (`us.zoom.xos`)
and Tencent Meeting (`com.tencent.meeting`). Tools cannot run shell commands,
provide scripts, open arbitrary apps or issue global application-switch shortcuts.
Observation returns only the selected foreground window's image and a bounded
accessibility tree. If that tree is incomplete, the PA needs a vision-capable
model; it must not guess image coordinates with a text-only model.

Each action requires a single-use observation token that expires after 30 seconds.
The helper rechecks the foreground process, exact window identity, position,
size and accessibility-tree fingerprint. Moved, resized, changed or background
windows are refused. Coordinates are relative to the observed image and must be
inside it. Only click, bounded scroll, text without control characters, and a
small set of navigation keys are supported. Password fields are refused. Messages
are typed separately from the explicit Enter action. Every write uses the same
persistent action receipt protection as Mail/Calendar operations.

An action receipt confirms only that an input event was dispatched. The PA must
observe again and verify the intended recipient and sent message, or the created
meeting and actual join link, before reporting completion. Missing details or
ambiguous recipients require the user's choice. Login/password/verification-code
entry remains with the user. The existing OAuth integration catalog and other
authenticated MCP connections remain alternative routes for supported services.

## Verification

```sh
python3 -m unittest -v test_bridge.py test_desktop.py
node --test test-apps.mjs
```

The deterministic tests use fake app responses. They test validation, timezone
handling, HTTP authentication, browser-origin rejection, write disabling,
concurrent deduplication, uncertainty and restart persistence without sending
mail or changing calendars. Real app writes require a user-selected test action;
passing these tests is not a claim that a particular account's permissions work.


## Plan, execute, verify

For a multi-step app request, the PA first gives a short action plan, discovers the
intended account/list, performs the requested action, and then reads that exact item
again. Calendar verification compares title, calendar, start/end and
`reminder_minutes`; reminder verification compares title, list, due time,
`remind_at` and completion state. A configured alert does not prove a system banner
was displayed. Missing items, mismatches and unavailable readback must be reported
as incomplete or unverified, without blindly creating duplicates.

Only the authenticated fixed local bridge's exact `mac_calendar_lists`,
`mac_reminder_lists` and `mac_apps_status` tools receive a server-owned in-process
read classification. Identically named remote MCP tools do not. Explicit approval
or deny rules, review after outside content, and all write-action approvals remain
in force. This classification corrects the general name heuristic; it does not
switch the PA to an unrestricted mode.


`mac_apps_status` deliberately reports `automationAuthorization: not_verified` and
`appReadiness: not_verified`. `writeOperationsEnabled` is a bridge configuration
switch, not a macOS grant. Status never opens an app or tests its permission.
App list/get success verifies the corresponding read; create + exact-ID readback
verifies the task. The fixed JXA child has a 20-second timeout, shorter than MCP's
30-second request timeout. Python kills and reaps that child on timeout; it never
kills the user's target app or bypasses an OS consent dialog.
# First-use Automation permission (App Bridge helper version 3)

The installed `bin/permissions.py` is a host settings command, not an MCP tool.
Run it with the same stable Python runtime as the bridge:

```
python3 -B permissions.py status
python3 -B permissions.py request --app calendar
```

The only target IDs are `calendar`, `reminders` and `mail`. `status` calls the
fixed native helper with `AEDeterminePermissionToAutomateTarget(..., false)`;
it does not ask for permission, open target apps, or enumerate app data. It
returns `{ok:true,apps:[{id,status,message?,osStatus?}]}`. Status is `allowed`,
`denied`, `not_determined`, `pending`, or `error`. A target not running returns
an error asking the user to open and set up that app. `allowed` is OS consent,
not proof that an account, list, operation or task is ready or successful.

Only an explicit user click may invoke `request --app <id>`. It immediately
returns the requested app as `pending`, with `requestId`; poll `status` for all
apps afterward. The isolated worker invokes the fixed helper with
`askUserIfNeeded=true`. The native UI must remain responsive while the user
responds to macOS. An explicit request first uses NSWorkspace to open the fixed
system application if it is not running, waiting up to eight seconds; a failed
launch asks the user to open and set up that app. Status never opens apps.
At most one request is pending across all three apps;
another click returns that active request with `busy:true` and its original
32-character lowercase hexadecimal `requestId`. The UI should disable every
request button while any app is pending. It must not treat a busy response for
another app as authorization for the newly selected app. The helper is killed/reaped after
125 seconds; a stale worker is reported as failed after 135 seconds. Status
never resubmits a request. No app events, messages or private reads are part
of this permission flow. Request metadata is private (directory 700, files
600), and helper stdout/stderr are never logged.

The installer requires `DAPA App Bridge.app` bundle version `3`, verifies its
signature and fixed resource, and copies `permissions.py` to the stable
installed directory. Rebuild/re-sign only this helper when upgrading it;
the independent `DAPA Mac Control.app` Accessibility/Screen Recording
identity is unchanged. Developer ad-hoc signatures can require renewed
Automation consent after a rebuild. Release packaging must regenerate its
manifest after including the new script and helper.
