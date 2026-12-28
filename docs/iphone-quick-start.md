# ESPA for iPhone · Quick start

**English** · [简体中文](iphone-quick-start.zh-CN.md) · [Project README](../README.md#start-iphone)

This guide starts with ESPA already installed. It follows the native iPhone app in **local mode, 0.4.1 (build 93)**. Check **Settings → Model Management** for **Import local model weights…**. The public Apple source snapshot lacks some build dependencies. Other builds can have different menus and inference engines, even when the build number matches.

**For a first manual import, start with Qwen3.6.** It takes one 12.29 GB GGUF file. You need a connection to download it. Once the file is on your iPhone, you can chat locally without pairing a Mac or entering an API key.

| What do you have? | Start here |
| --- | --- |
| A fresh install and an empty model list | [Download the weights](#download) |
| The file on your iPhone or Mac | [Reuse your file](#reuse) and [import it](#import) |
| A model already listed in Model Management | [Select it and send a message](#chat) |
| A smaller model, several shards, or weights in an older app | [Check which import route applies](#choose) |
| A missing file, empty picker, or failed load | [Troubleshoot](#help) |

<a id="download"></a>

## 1. Download the weights

Weights are the files that contain a model’s learned parameters. You install the app and obtain its weights separately. In this version, the search field in Model Management filters the current list. For a fresh install, use the publisher’s file page.

1. Check available storage. Allow more than 12.29 GB for the download and any temporary copies. Use a reliable Wi-Fi connection. Free storage and the memory needed to run a model are separate limits.
2. In Safari, open [Unsloth’s Qwen3.6 file page](https://huggingface.co/unsloth/Qwen3.6-35B-A3B-GGUF/blob/a483e9e6cbd595906af30beda3187c2663a1118c/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf) and tap **download**, or [download the pinned GGUF directly (12.29 GB)](https://huggingface.co/unsloth/Qwen3.6-35B-A3B-GGUF/resolve/a483e9e6cbd595906af30beda3187c2663a1118c/Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf?download=true). This is the only file you need for this example.
3. Find it in Safari’s downloads or the [Downloads folder in Files](https://support.apple.com/en-us/102440). Wait for the download to finish. Touch and hold the file, then tap **Get Info** to check the name and size.

```text
Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf
12,290,628,576 bytes
```

This build checks the exact filename and size. Renaming another quantization will not make it compatible. A saved web page, a small Git LFS pointer, or an incomplete download will fail to import.

<a id="reuse"></a>

## 2. Keep a local copy on your iPhone

- **Already on your iPhone?** Open **Files → Browse → On My iPhone**. Create a folder you plan to keep, such as `ESPA Models/Qwen36`, and put the GGUF there. If you use iCloud Drive, make sure the whole file is available locally.
- **Already on your Mac?** AirDrop the file to your iPhone and choose **Save to Files** when offered. Alternatively, transfer it through iCloud Drive and save a local copy. Check the size after transfer.
- **Only inside an older app?** Keep the old app installed. A separate installation has its own data container. If the weights are invisible in Files, you will need a separate export or migration before importing them here.

<details>
<summary>Optional file check on a Mac</summary>

In Terminal, change to the folder containing the GGUF. These commands read the size and calculate the full SHA-256 digest. Hashing a large file can take a while.

```sh
stat -f '%z' 'Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf'
shasum -a 256 'Qwen3.6-35B-A3B-UD-Q2_K_XL.gguf'
```

Expect `12290628576` bytes and SHA-256 `96b9c0af5c77a4ecaabe3983175112b5ece763261c1ece12b2494b692a70dad7`. If either differs, check the source and revision before importing.

</details>

<a id="import"></a>

## 3. Import the file

1. Open a regular chat in ESPA. Tap **Model Management** on the empty chat screen, or go to **Settings → Model Management**.
2. Scroll to the local models section and tap **Import local model weights…**. If you see a Mac LUMI download section, its downloads prepare models on the Mac.
3. Pick the GGUF file or its dedicated folder. Look for **Qwen3.6-35B-A3B** and the file size in the list of local models.

> **Keep the original file in place.** ESPA saves a reference to the location you select. Renaming, moving, deleting, or offloading the file can break access. **Remove import record** drops the reference. **Delete weights** deletes files managed by the app.

<a id="chat"></a>

## 4. Select a model and send a message

1. Return to a regular chat. Tap **Choose Model** or the current model name beside the down arrow above the input field.
2. Under **On Device · This iPhone**, tap **Qwen3.6-35B-A3B**. Wait for the picker to close. The model name should appear above the input field.
3. Send a short request that needs no live information, such as “List apple, banana and orange, one fruit per line.”
4. Check that you get a reply with the selected model still shown. To test offline use, make sure all files are local, temporarily turn off Wi-Fi and cellular data, and ask a new question. Restore connectivity afterward.

**To switch models**, wait for the current reply to finish and tap the model name again. Model Management lists files. The chat picker selects the model for the conversation. Start a fresh chat to compare answers to the same prompt.

<a id="choose"></a>

## 5. Choose an import route

Sizes below use decimal GB and refer to specific weight files. The device, available memory, context length, and engines bundled with the app all affect whether a model will run.

| Goal | Weights and size | Route in this build |
| --- | --- | --- |
| First manual import | Qwen3.6 35B-A3B, 12.29 GB | Follow the single-file steps above. If you already have a compatible Qwen3.6 FTW package, select its complete folder. |
| Use less storage with an existing model | Qwen3.5 4B, 3.41 GB | Choose an installed copy. For migration, keep the main GGUF, `mmproj-F16.gguf`, and download manifest together. |
| Reuse MiniCPM | MiniCPM-V 4.7 35B-A3B, 15.50 GB | This entry covers the single-file text variant and its download manifest. The [MiniCPM LES guide](../apps/iphone/docs/MiniCPM-LES.md) covers a different package layout. |
| Import a complete Qwen3.8 package | Flash-Next Q2_0, 66.87 GB | Select the folder containing all three files below. Tap **Verify On-Device Inference** if prompted. |
| Reuse a six-shard DeepSeek installation | V4.1 Flash 1017 IQ2_XXS, 248.83 GB | Requires a build with the matching engine and a dedicated transfer or migration. Keep all six shards together. Selecting one shard will not install it. |

**Why can an installed model run even if the file picker rejects it?** The manual importer in this build accepts the specified Qwen3.6 GGUF, Qwen3.6 FTW, and Qwen3.8 Q2_0 packages. ESPA discovers some other models through app-managed installations or dedicated directories. Confirm that you have an installation or migration route before downloading Qwen3.5, MiniCPM, or DeepSeek.

<details>
<summary>Required Qwen3.8 folder layout</summary>

```text
Qwen38/
  Qwen3.8-Flash-Next-GSQ-RCO-Q2_0-00001-of-00002.gguf
  Qwen3.8-Flash-Next-GSQ-RCO-Q2_0-00002-of-00002.gguf
  hc-Q5_0.gguf
```

The [publisher’s Q2_0 folder](https://huggingface.co/ISTA-DASLab/Qwen3.8-Flash-Next-GSQ-RCO-GGUF/tree/main/Q2_0) lists both main shards. This iPhone build also requires a matching `hc-Q5_0.gguf` (443,697,888 bytes). Confirm that you have the third file before downloading the large shards.

</details>

<a id="help"></a>

## 6. Troubleshoot

| Symptom | What to check |
| --- | --- |
| **No available models** | Tap **View Models**. Clear the search field and check that the file was imported. A separate app’s weights will not appear automatically. |
| No download button | Use **download** on the file page in step 1. If the app only offers **Import local model weights…**, follow the file import steps. |
| File dimmed or reported incomplete | Check that the entire `.gguf` is local. Look for a duplicate suffix such as ` (1)` or a `.download` extension and verify the size. For multiple files, select their parent folder. |
| Import succeeded but the chat picker is empty | Check **On Device · This iPhone** in a regular chat. Complete verification if offered. Confirm the app includes the matching inference engine. |
| File no longer accessible after restarting | Check the original in Files and import again from a stable location. Keep your only copy until the new reference works. |
| Disabled picker or app closes while loading | Wait for generation to finish. If memory is tight, close memory-intensive apps, start a new chat, shorten the context, or switch to a smaller installed model. |

To report a problem, include the app version and build, iPhone model, iOS version, weight filename and size, the step that failed, and the error shown. Remove device identifiers, account details, keys, and conversation content.

---

**Version note** · 2026-12-28 · Build 93. Import and selection logic, the Qwen3.6 release file, and its checksum were checked. The app passed a launch check. A fresh import through the first offline reply still needs an on-device test. When the menus, formats, or engines change, update the [Chinese edition](iphone-quick-start.zh-CN.md) and retest steps 1–4.
