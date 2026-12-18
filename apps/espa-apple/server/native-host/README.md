# Native bot service for Mac

## Start the service and pair a device

In the DAPA pairing manager on the Mac, choose **Start or update service** to install the current user's `org.dapa.native-host` launch agent. The native workspace runs Node.js, LUMI, Chromium and Mac App Bridge locally without Docker. The full distribution also supports `bash server/start.sh`. This source snapshot omits the startup and installation scripts.

The Mac app connects over loopback using host credentials. An iPhone can pair over local IPv4 or IPv6, Bluetooth, or Tailscale. Each request identifies the workspace, session and selected model. The initiating device stores the chat history and sends the Mac only what the current chat or task needs.

## Import a workspace

With the original workbench running, choose **Import bots from workbench**. The import preserves bot identities, order, instructions, tool settings, memories, transferable files and routine settings. The Mac stores earlier chats and outputs in each bot's local `legacy-workbench.json`. Select a specific model for each imported routine before enabling it again.

The first import switches to the imported workspace. History from other workspaces stays on each device with its original associations. You can repeat the import. New Mac notes and files take precedence, and only fields unchanged in the native workspace follow subsequent imports. Native edits and newly created bots stay on the Mac.

## Manage bots

After updating the pairing manager and service, use **+** in **Robotics** to create a bot. Right-click a bot or open its profile to edit it. The Mac stores the bot's name, avatar, instructions, pinned status and native tool settings.

Paired iPhones have read-only access by default. Under **Paired devices**, enable **Allow bot editing** for an individual device to let it create bots and edit active ones. You can revoke this permission independently. Archiving, restoring, copying and grouping remain Mac controls.

- **Models.** Choose an available Mac model as the bot's default or let it follow the workspace. Both devices show the default. It applies only to new sessions. Each chat uses the model selected for that session on the initiating device.
- **Avatars.** Choose an image from Photos or Files. The app corrects its orientation, crops a centered square, re-encodes it and strips metadata locally. **Save** writes an image of at most 200 KB to the Mac profile. Canceling leaves the avatar unchanged. To restore the original, choose **Restore robot avatar** and save.
- **Copies and archives.** Right-click a bot in **Robotics** to copy or archive it. A copy gets a new identity and only the native configuration. Archiving hides a bot and blocks new requests while preserving chats and drafts on each device. Restore it from **Archived bots** on the Mac. The archived state survives reimport.

### Organize the sidebar

Import again to bring over existing groups. Expand **Robotics** to see pinned bots, custom groups and ungrouped bots. On the Mac, create, rename or remove groups and use a bot's context menu to move it. Removing a group leaves the bots and chats intact. Groups organize the sidebar. They do not create group chats.

Drag a bot within its group to reorder it. Drop an unpinned bot on another group's heading or a member to move it there. The context menu also lets you pin, unpin or move a bot up or down. The native workspace keeps the layout across imports without writing it back to the workbench. Paired phones show the updated order and keep their own chat history.

## Models and tasks

The Mac lists verified LUMI FTW models. Managed entries come from the authenticated FTW registry. Direct connections normally report FTW in their model receipts. For the standalone `qwen36-35b` vision runtime, the host checks the same registered process, loopback listener, FTW file and `--vision true` flag before and after reading the catalog. Older connections that fail validation remain unverified. Existing text defaults stay unchanged.

Standard chat includes date, time and calculator tools. LUMI receipts may include process CPU usage and resident memory. The working model picker shows the available tools. Changing that model affects future tasks only.

Submit the draft and selected attachments from the chat composer. The local service records the exact model ID at submission and runs inference and tools. The app uses the request ID to resume the task. Approvals, progress, results and files appear in the original chat. System app tools use the installed [Mac App Bridge](../mac-app-bridge/README.md).

### Browser

Chromium performs approved web actions. Open the task page on the Mac for manual sign-in or payment. In the chat toolbar, choose **Browser**, enter a public HTTPS URL or search term, and select **Full Chromium window** to continue in the same tab. **View task browser** opens a running task's page.

The Mac starts `Chromium.app` on demand from `~/Library/Application Support/DAPA/BrowserRuntime` and controls tabs through `playwright-core` in the same directory. The iPhone browser uses local WebKit by default. To use the paired Mac, select **Connections and workbench → Chromium on Mac**.

### Images and privacy

With approval, Mac app observation can pass a window screenshot to the selected local Mac vision model for the next inference only. Task records keep status and receipts. Phone models and text-only models use the window's accessibility information.

The app highlights sensitive text in red before sending. The send flow stays the same, and the monitor records the categories detected and the scope of the check. Choose **Add image** in the attachment menu to open the Mac file picker or iPhone photo library. Images stay in the draft until sent. If the current model cannot read images, select a verified vision model below the preview. The `qwen36-35b` Mac route accepts one JPEG per inference and sends it to the paired Mac when you submit.

### Recorded checks

On November 22, 2026, the Mac model identified a solid red JPEG from a local file as red. A physical iPhone sent a blue JPEG from Files through a paired Mac. The model identified blue and the transfer record showed **iPhone → Mac · Completed**. Older iPhone clients can offer image input based on verified capabilities even without the image support badge.

The simulator test `testPairedMacVisionReadsPhotoPickedOnPhone` also covered selecting a photo, previewing the attachment and receiving a live Mac inference result.

## Development and verification

Run the tests from `apps/espa-apple` on a development Mac with the mobile gateway or Node.js 24. The packaged pairing manager includes a verified Node.js runtime. The optional workspace installer `server/native-host/install.py` belongs to the full distribution.

```sh
node --test server/native-host/*.test.mjs server/mobile-gateway/*.test.mjs
```

The tests use isolated pairing stores and workspaces. They cover native chat, workspace binding, Chromium and native app tools, interrupted streams and pairing revocation.
