# Love for NAI Launcher

<p align="center">
  <a href="README.md">简体中文</a> · <a href="README.zh-TW.md">繁體中文</a> · English
</p>

<p align="center">
  <img src="assets/icons/Icon.png" alt="Love for NAI Launcher icon" width="112">
</p>

<p align="center">
  <strong>Generate images, upscale them in tiles, organize your originals, and submit selected work to LFN Gallery.</strong>
</p>

<p align="center">
  <a href="https://nai.lycoris-radiata.fans">LFN website</a> ·
  <a href="https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases"><img src="https://img.shields.io/badge/LFN-Releases-5865F2" alt="LFN releases and downloads"></a>
  <a href="https://github.com/fuilyha56-wq/L.F.Novel.launcher"><img src="https://img.shields.io/badge/GitHub-LFN-373a40?logo=github" alt="LFN · GitHub"></a>
  <img src="https://img.shields.io/badge/license-MIT-5b8c5a" alt="MIT License">
</p>

<p align="center">
  <a href="https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases">LFN releases and downloads</a> ·
  <a href="CHANGELOG.md">Read the changelog</a> ·
  <a href="https://github.com/fuilyha56-wq/L.F.Novel.launcher/issues">Report an issue</a>
</p>

The **Love for NAI Launcher** is based on [NAI Launcher](https://github.com/Aaalice233/Aaalice_NAI_Launcher) by Aaalice233 and community contributors. It retains all **16 themes** from the original. Choose separate light and dark themes in **Settings → Appearance**. You can organize your local gallery and tag library without signing in.

> The launcher is official for LFN only. It also works as a third-party NovelAI client and is not an official NovelAI product. Follow the terms and content rules of each service you use, as well as local laws.

## Using the launcher's native LFN tools

1. **Choose an account.** Select **LFN** on the sign-in screen, check the HTTPS site address, and select **Get sign-in options**. Register or sign in with a method the site offers and complete two-step verification if prompted. Switch accounts from the account menu. LFN and NovelAI have separate sessions, model access, and balances. AFF and Anlas are not interchangeable.
2. **Generate an image.** Pick a standard model available to your account and enter your prompt and settings. If an old draft or queued job uses a retired model, choose a model and create a new job. The launcher won’t automatically switch models and charge you. **Confirm each batch separately. The AFF estimate is not a locked price.** Check the site, account, and amounts drawn from your package and personal balances. The site determines the final charge. Cancelling after submission may still incur charges. If the outcome is unclear, check your billing history before retrying. The generation panel shows the estimated cost and total balance separately in AFF.
3. **Enlarge an image.** Open the dedicated **Tiled upscale** page from **More** or the desktop sidebar. Choose a source image, magnification, and model, then review the tile count and estimated cost. Once you confirm, LFN redraws and joins the tiles. You can track progress or cancel. Each tile is billed separately, and cancelling does not refund completed tiles. You can also request tiled upscaling in Agent Chat. You still need to approve the upload and cost. Both prompt fields accept tag library entries. If the original exceeds the site’s signature verification limit, keep the task and retry delivery when the site supports it. You do not need to redraw the image.

> If a site uses NewAPI without strict billing, it may be unclear which balance will be charged. The launcher pauses submission instead of silently switching balances.

| What you want to do | Where to go |
| --- | --- |
| **Browse artwork and event rankings** | In **Online Gallery**, select **LFN Gallery (Love for NAI)**. Search by title, author, or tags, preview images, and save favorites. Only this source shows **Current event rankings**, with filters for event, period, and board. |
| **Filter by rating** | Use the colored dots in the gallery toolbar. G, R13 and R17 are selected by default. Select R18 and R18G independently, or choose **All**. Follow the menu instructions if sign-in or age confirmation is required. The site groups R17 and R18 together, but the launcher filters them separately. Filters are saved locally per site and account. |
| **Send to agent** | From the More menu in a generation preview or image details, attach the original to the current chat draft. Review the draft and send it yourself. |
| **Submit artwork** | The top right of image details offers separate actions: **Copy Image**, **Create a copy without metadata**, and **Upload to LFN Gallery**. Choose Upload, check the image, rating, and which parameters will be public, then confirm. Copying or saving does not submit anything. |
| **Manage submissions** | Open **LFN Creator Studio** from **More** or the desktop sidebar. Check review status in **My submissions**, see contest entries in **Event entries**, and review likes, imports, and downloads in **Analytics**. |
| **Save originals and copies** | The launcher keeps signed LFN originals byte for byte to preserve the official watermark and signature. You can save eligible ordinary still images as PNG copies without metadata. Signed LFN images do not currently support this option because the site does not provide verifiable proof for a signed copy. The launcher never substitutes the original. |
| **Set a personal watermark** | Manage layered text and logo presets under **Settings → Privacy & Sharing**. Saving a separate watermarked copy after generation is optional and off by default. Your original stays intact. Apply and Save are separate actions. The management menu lets you save as, rename, duplicate, set a default, create from the default, or delete. |

## ✨ What you can do today

| What you want to do | How the LFN launcher helps |
| --- | --- |
| **Start creating** | Write a Prompt, choose a model and parameters, then add characters, Vibes, Precise References, or a source image. |
| **Keep refining** | Use image-to-image, inpainting, outpainting, variations, and enhancement, or restore selected settings from an older image. |
| **Process a batch** | Track, pause, resume, reorder, or retry queued jobs. NovelAI uses Anlas. LFN generation requires separate confirmation of the AFF estimate. |
| **Build a library** | Organize artwork in the local gallery and turn tags, Vibes, and references into searchable personal libraries. |
| **Find inspiration** | Search multiple online galleries. Where permitted, view or reuse public prompts and settings. |
| **Move between tools** | Connect Krita, ComfyUI, and cloud backup so the same workflow can continue on Android. |

## 🚀 Feature guide

### 🎨 NovelAI generation and editing

- Text-to-image, image-to-image, regular Inpaint, Focused Inpaint, Outpaint, variations, and enhancement are supported.
- Common NovelAI V5 Curated / Full, V4.5, V4, and V3 workflows are available. Controls, defaults, Token limits, and reference features follow the selected model's capabilities. When you switch back to a model you've used before, the app restores its locally saved sampling parameters.
- V5 Full offers the Medium / High effort switch: Medium costs fewer Anlas and less of the Opus allowance, and like the official site it fixes the steps, sampler and Undesired Content preset. V4 and later models offer Anime / Furry mode; Furry mode adds the fur dataset tag to the start of the prompt and is recognized automatically when importing images.
- Configure size, sampler, Steps, CFG, Seed, noise schedule, and related parameters. Invalid NovelAI dimensions are caught early with a usable size suggestion.
- Estimated Anlas cost appears before generation. Important paid actions require separate confirmation, and balances and statistics refresh afterward.
- Built-in history and previews let you reuse Prompts, Seeds, models, or selected settings without overwriting work still being edited.
- Previews and history images support "Save as": pick a location and file name for one image from its context menu, More menu, or the full-screen detail toolbar, or save a multi-selection into one folder. Save as exports a copy with its full generation parameters and does not add it to the app gallery. With Protection Mode and "Avoid overwriting existing files on export" enabled, name conflicts are numbered automatically.

### ✍️ Prompts, pinned tags, and characters

- Positive Prompts, negative Prompts, positive and negative pinned tags, and character content have clear editing areas, even in complex setups.
- Each character can have separate positive and negative Prompts, reference images, and a position. Character count and positioning adapt to the current model.
- The offline Danbooru / e621 catalog and aliases show completion, tag type, popularity, and translations. Optional Chinese and related-tag data packs add more context.
- Related-tag completion helps explore composition, clothing, poses, and visual elements, while Danbooru online results can fill in newer tags.
- Personal tag, pinned-tag, and random-tag libraries support categories, search, batch editing, and quick insertion.
- Switch between text and tag mode at the bottom-right of the input to edit original text, adjust weights, long-press and drag selected tags to reorder them, and undo. Simplified and Traditional Chinese interfaces display the same local Chinese translations below tags; other languages show only the original text. Selecting a complete tag in text mode also displays its translation when using a Chinese interface.
- Drag the bottom edge of the main prompt editor to resize it, or double-click the handle to restore automatic height. Text and tag modes share the same height.
- Disable and restore tags without losing their content. The `/*disabled:original fragment*/` notation is saved and cloud-synced with the Prompt, while disabled content is excluded from generation, effective previews, and Token counts. This is Launcher editing syntax; older clients and external tools may not recognize it. Choose “Copy effective prompt” from the menu for external use.
- Local translation misses can be sent to a configured AI translation service.
- Prompt Assistant tasks, including reverse prompting, optimization, and translation, share a configurable response wait timeout: 1, 2, 5, 10, 15, or 30 minutes, with a 5-minute default.
- Each Prompt Assistant provider saves its own automatic or manual concurrency mode. Automatic mode starts at 5 concurrent requests, and independent tag batches translate in parallel. Each task offers the thinking levels supported by its model. Manage providers, API keys, and models under Settings → Integrations → Model services, and task routing and thinking levels under Settings → Integrations → Prompt Assistant. Both stay on this device.
- Models outside the catalog start at Model default in Agent Chat and Prompt Assistant. Choose Low, Medium, or High directly on OpenAI-compatible providers. For native Gemini and Anthropic providers, first open Configure reasoning and select the format your model accepts.
- If a provider rejects a reasoning level, choose Model default in the chat menu and select Retry on the error card. The new request omits reasoning parameters. Models that support explicitly disabling reasoning also offer Off.

### 🧬 Vibe, Precise Reference, and image editing

- Vibe Transfer accepts images, pre-encoded Vibes, and Bundles, with information extraction and reference strength controls and model-aware encoding reuse.
- V4.5 and V5 support Precise Reference. V5 adds outfit references and a same-outfit preference. The library supports multi-select, batch type changes, and portable packages that include their images.
- Dedicated Vibe and Precise Reference libraries provide categories, search, previews, batch management, import/export, and direct use in the current generation.
- The inpaint editor includes brushes, masks, Magnetic Lasso, Focused Inpaint regions, and canvas expansion. Agent Chat can prepare a mask or outpaint draft for review.
- NovelAI image metadata can restore selected model, size, sampler, Steps, CFG, Seed, pinned tags, and character content; the next import reuses the items you last checked. Imported characters can replace your existing characters or be appended in the order they appear in the image.
- On Android, share a single image or a direct image link from apps such as Discord to the LFN launcher, then choose metadata import, img2img, or reference use. Direct links must be accessible, and restoring parameters requires an original image with metadata intact.
- In the generation preview or gallery image menu, choose **Share to Discord** or **Share to X (Twitter)** next to it. The default sharing flow removes generation parameters. Android opens the selected app or the system share sheet if the app is unavailable. On desktop the launcher copies the image and opens the site. Paste it and confirm before sending.

### 🗂️ Local gallery and artwork organization

- Scan only the folders you choose, then find artwork by folder, album, favorite status, Prompt, or generation metadata.
- Image details separate positive and negative Prompts, pinned tags, character content, and full parameters for all-at-once or selective copying.
- Batch categorization, favorites, moving, and deletion sit alongside comparison, slideshows, watermarks, redacted copies, and several viewing modes.
- In the local gallery viewer, use Delete in the toolbar or the ⋮ menu on narrower screens. The default keyboard shortcut is Delete. Confirming permanently deletes the current image file.
- Open **Settings → Privacy & Sharing → Manage presets and layers**. Combine and reorder text and logo layers, then name, save, and switch between watermark presets.
- Turn on **Enable watermark tool** before choosing **Save a watermarked copy after generation**. **Automatic copies are off by default.** When enabled, the launcher saves the original first and then a separate copy with the active preset. Automatic watermarking excludes LFN images, protected images, and images of uncertain origin.
- **Add watermark when copying or dragging** is a separate switch for eligible output copies. Adding a watermark does not remove metadata. To remove it, enable Protection Mode and **Remove all metadata when copying or dragging**. Metadata is removed before the watermark is applied.
- The watermark editor offers Auto placement: the anchor you set is preferred, and when another corner is clearly cleaner, the whole watermark is mirrored there. Text and logo each have Auto grayscale, which picks a gray from the background beneath them, with Tone difference controlling how far it stands out.
- Desktop gets context menus, hover previews, and drag-and-drop; touch devices get equivalent menus instead of losing features.
- Persistent sidebars in the local gallery, Vibe library, Precise Reference library, and tag library can be resized by dragging. Each page remembers its width on this device only, outside cloud sync.
- Local gallery folders, albums, Vibe categories, and tag-library categories support original order or ascending/descending name and count sorting, remembered separately on this device only. Folders default to descending names, placing consistently formatted date folders newest first. Dragging to reorder starts from the displayed order and switches to original order automatically. Drag directly on desktop or long-press and drag on touchscreens; folders, albums, and tag-library categories also support nesting, while Vibe categories remain flat.
- Under Custom Sort, tag-library entries can be reordered by dragging: drag cards directly on desktop, or long-press and drag on touchscreens, where multi-select is entered from the card's More menu instead. Dragging a selected entry moves the whole selection, favorites always stay first, and in the grouped view dropping onto another category moves the entry into that category at the drop position.
- Image and resource cards use consistent actions across context menus, More menus, and batch toolbars. Selected cards open batch actions; unselected cards act only on themselves. Desktop supports Ctrl/Cmd toggling, Shift range selection, and selecting the current page, with selection preserved across pages.
- Dragging a selected card includes the entire selected set: actual images for image cards and portable resource files for Vibes, Bundles, and Precise References. In-app targets include compatible generation references, Agent, categories, and albums; single-item targets reject multiple items.
- Local images can go directly to generation, Agent Chat, or Krita without repeated exports and file picking.
- Choose how the gallery stores images in Settings → Data & Storage → Folders & File Names: subfolders by date, by month, by year then month, or none; file names as time + seed, date and time + seed, or prompt + seed, or a custom template using the same syntax as the NovelAI website (for example `{prompt} s-{seed}` or `{model}/{date}`), with a live preview of the full path. By default images still go into date folders and are named by time and seed; changes only apply to images saved afterwards, and existing files are not renamed or moved.
- On Android, saved images are copied to the photo gallery by default. Turn off "Sync to photo gallery" in Settings → Data & Storage to keep generated and saved images in the app gallery only; you can still save individual images to the photo gallery when needed.

### 🔎 Online galleries and inspiration

- Alongside LFN Gallery, browse Danbooru, Safebooru, Gelbooru, AI TAG, and Codex Gallery (NovelAI QuickTagCloud).
- Search, popular, random, ranking, date, rating, blacklist, and output filters appear according to each source's real capabilities.
- Local favorites work independently. Danbooru sign-in and Gelbooru API settings unlock the matching account features.
- Some sources support multi-image posts, downloads of entire sets, and parameter reuse. LFN favorites are specific to the current identity. Only prompts and parameters the site makes visible are shown.
- Codex Gallery includes public codices, categories, versions, multi-image and text entries, contributor credits, and recently viewed items.

### 🤖 Agent Chat

- From a desktop sidebar or mobile drawer, the agent can search tags, organize Prompts, inspect generation history, use libraries, and prepare generation tasks.
- Images, Vibes, and Precise References can be added directly as context. Images can also be pasted into the input with Ctrl/Cmd+V or dragged onto the panel from a file manager or browser, and Android keyboards can insert them. The agent can also prepare masks, expanded canvases, and inpaint drafts, or upscale and enhance images directly.
- For NovelAI, the agent checks the Anlas cost during preparation. Full Access runs verified zero-Anlas tasks directly. Autopilot asks for approval when a request reaches the Protection Mode high-cost threshold. Both modes ask before deleting saved data. LFN generation and tiled upscaling still require separate cost approval.
- The default character research workflow combines online identity verification, canonical tag lookup, and gallery appearance evidence, noting disabled web access or missing evidence.
- Customize the system prompt by adding plain-language instructions or replacing the built-in body; no placeholders are needed. The working directory, web availability, Skills, and app execution rules are added automatically, with a preview of the final prompt. Customization does not bypass app permission checks.
- Structured questions offer three feasible directions, one Recommended marker, and a custom-answer option per question. Answer sequentially, then review and submit the full set. After two minutes without submission, all recommended options are selected automatically. New questions show a Toast, a question-mark entry icon, and an Android system notification.
- On Windows and macOS, a local MCP server can be enabled under Settings → Integrations → MCP, letting external agents such as Claude Code, Codex CLI, Cursor, Cherry Studio, Pi, Antigravity, and Claude Desktop drive Launcher through the same tools. The server is off by default; approvals and Anlas cost confirmations still happen inside Launcher. See [MCP server](docs/mcp_server.md).
- These MCP output options apply only to exportable non-LFN images. MCP generation and image retrieval return original-resolution images by default. Clients may show them inside collapsed tool details. Inline answers can use temporary loopback HTTP image URLs for same-machine clients such as Cherry Studio, or optional display-cache files for Codex, without saving gallery copies. HTTP links last at most one hour and are revoked on server shutdown or cache eviction. With Protection Mode and "Remove all metadata when copying or dragging" enabled, MCP images, HTTP display, display-cache files, saved exports, and clipboard output all remove metadata and NAI steganographic watermark data without exposing original file paths. Local originals remain unchanged. Sanitized exports use PNG and retain destination-permission and no-overwrite checks.
- Supports OpenAI-compatible APIs, Google's native Gemini API, Google Vertex AI (service account JSON, gcloud ADC credentials, or an API key), third-party Gemini-compatible relays, and OpenRouter. Pick models from each provider's list or add a model ID by hand, with thinking levels and tool calls when supported.
- Your provider controls API keys, regional availability, and fees. Extra network tools such as web search are off by default.

### 📋 Queue, history, and statistics

- Queue multiple generations, pause, resume, reorder, cancel, and retry failures.
- See per-job status, overall progress, and failure details without supervising every request.
- Review creation activity by time, image size, sampler, model, and Anlas usage.

### 🧩 Krita and ComfyUI

- **Krita Bridge** sends a Krita canvas to Launcher for generation or inpainting, then returns the result.
- **ComfyUI** connects to a local server for regular upscale or SeedVR2 workflows. Models and custom nodes stay under your ComfyUI installation.
- **DLSSNR image enhancement (Windows)**: Install the public runtime on demand and test your NVIDIA GPU under Settings → Integrations → DLSSNR. Supports automatic enhancement after generation (off by default), manual image-card enhancement, and a draggable before/after divider. The shared comparison viewer offers a Follow mouse toggle for inspecting details while zoomed in; the toggle preference is saved on this device. SR scale defaults to 2× and accepts manual input. SR upscaling is followed by a single NR evaluation, then enhancement/color blending. Includes seven built-in style presets, with Texture & light as the default and alternatives such as Color-preserving enhancement and Vivid, plus custom presets you can save, rename, and delete; the current selection and adjustments are saved automatically. Parameters include explanations and numeric input. Images are processed locally; manual saves create a new file, add it to the generation history as the latest result, and never overwrite the original.
- Gallery, preview, and editing flows can open these tools directly instead of requiring repeated manual exports.

### ☁️ Sync and backup

- Supports OneDrive, GitHub, and WebDAV. New Google Drive connections are temporarily disabled pending authorization approval. Connecting an account never uploads, downloads, or overwrites content by itself.
- Push, pull, and restore start only when requested, with change previews and conflict handling.
- Select settings, Prompts and libraries, previews, online-gallery settings and favorites, local albums, fixed-tag usage records, Agent Prompts and Skills, and optional Vibe or Precise Reference content independently.
- Original local and remote gallery images, credentials, caches, and logs never enter a backup.
- **Watermark presets, assets such as logos, and the automatic copy switch stay on this device.** Only legacy watermark settings sync to the cloud. Set up presets and assets again on each device.
- Backups use readable plain data and need no separate recovery key. Check the destination's permissions before syncing.

## 🖼️ Interface preview

### 🖥️ Desktop

<table>
  <tr>
    <td width="50%" align="center">
      <img src="docs/screenshots/overview-generation-desktop.png" alt="Generation workspace and Agent Chat" width="100%"><br>
      <sub>Generation workspace: Prompts, parameters, preview, and Agent Chat together</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/screenshots/overview-local-gallery-desktop.png" alt="Local gallery" width="100%"><br>
      <sub>Local gallery: search, albums, folders, and batch organization</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <img src="docs/screenshots/overview-online-gallery-desktop.png" alt="Online galleries" width="100%"><br>
      <sub>Online galleries: multiple sources, filters, and masonry browsing</sub>
    </td>
    <td width="50%" align="center">
      <img src="docs/screenshots/overview-statistics-desktop.png" alt="Statistics dashboard" width="100%"><br>
      <sub>Statistics dashboard: artwork, settings, and Anlas usage</sub>
    </td>
  </tr>
</table>

## 💻 Platform support

Platform availability varies by version. Check the file list for the release you want to install.

| Platform | Device | Notes |
| --- | --- | --- |
| **Windows** | x64 | Use the desktop sidebar, batch actions, Krita, ComfyUI, and MCP. |
| **macOS** | macOS 12 or later | Use the desktop interface and follow system security prompts during installation. |
| **Android** | Phones and tablets | Use touch controls in portrait or landscape. Open Tiled upscale and LFN Creator Studio from More. |
| **Linux** | — | No official package is currently available. |

## ⚡ Download and get started

### 1. Check the release source and package

Open [LFN Releases](https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases) and check the version, device architecture, and file checksum. The names below are examples. Only files listed on that release page are available for download.

| Platform | File name pattern | Usage |
| --- | --- | --- |
| Windows x64 | `LFN_Windows_x64_<version>_Portable.zip` | Portable version: extract and run. |
| Windows x64 | `LFN_Windows_x64_<version>_Setup.exe` | Installer: follow the setup wizard. |
| macOS | `LFN_macOS_<version>_Portable.zip` | Extract and open `Love for NAI.app`. |
| Android | `LFN_Android_<version>_<abi>.apk` | Choose `<abi>` for your device. Prefer `arm64-v8a` for phones and tablets. Use `armeabi-v7a` for older 32-bit devices or `x86_64` for compatible desktop emulators. The first sideload may require permission to install unknown apps. |

Find your package by file name in `release_manifest.json` and verify its size and SHA-256. Do not use packages or checksums from [the original NAI Launcher](https://github.com/Aaalice233/Aaalice_NAI_Launcher/releases) to update LFN.

The Android package is now `com.lfn.launcher`. Both versions can stay installed. Export your settings and back up your artwork from the old app before installing the new one. Sign in again and verify your data before uninstalling the old app. The desktop app identifiers have also changed. You can select existing custom folders again in Settings.

### 2. Choose how to sign in

- **LFN**: Depending on the site, sign in with a username and password or a system token, or register by email or invitation. After adding an account, check which account is active before submitting a job.
- **NovelAI**: To use NovelAI directly, use your own NovelAI account or **Persistent API Token**. Do not enter these in the LFN sign-in form.
- **Local use only**: Skip sign-in and add an account later.

### 3. Set up the resources you use

- Select your artwork folders in Settings, then open the local gallery to start scanning.
- Manage the Chinese translation catalog, related-tag data pack, and online caches under **Settings → Data Sources & Cache**.
- For Krita, enable Krita Bridge and follow the [Krita plugin guide](krita_plugin/README.md).
- For ComfyUI, enter the local address and choose a workflow under **Settings → ComfyUI**.
- For cross-device use, connect a destination on the cloud-sync page and carefully select what should be included.

## 🔒 Data and privacy

Your local gallery never submits artwork automatically. **What the site receives differs from what the gallery shows.** Even if you limit public parameters, the site may receive the original image with all embedded metadata.

| Feature in use | Where the data goes |
| --- | --- |
| LFN generation and tiled upscaling | The selected LFN site receives the prompts, parameters, and source or reference images needed for the task. Signature verification sends the entire generated image back to the site. |
| LFN verification and submissions | Verification sends the full original to the LFN site, including embedded prompts and metadata. When you confirm a submission, the site receives your selected original and submission details or uses an existing generation record from your account. After approval, the gallery applies your disclosure choice. Choosing **All parameters** may expose values not shown in the preview. |
| Signed originals or images of uncertain origin | To avoid re-encoding, these submissions require readable NAI parameters and **All parameters**, with no like requirement or proof attachment. If you want to keep any parameters private, do not submit the image. |
| NovelAI generation, image-to-image, inpainting, and Vibe encoding | NovelAI receives the prompts, parameters, and source or reference images required for the request. |
| Online gallery searches and downloads | Your selected LFN site or third-party gallery. Each site determines visibility, rate limits, and content rules. |
| AI translation or Agent Chat | The model service you configured. Conversations, attached images, and tool results required by the task may incur provider fees. |
| Sync and backup | Your selected Google Drive, OneDrive, GitHub, or WebDAV destination. Only explicitly selected content is uploaded. |

- NovelAI Tokens, OAuth access/refresh tokens, WebDAV passwords, GitHub Tokens, and model service API keys and Vertex AI credentials use device secure storage and are never written into backups.
- Local Prompts, gallery indexes, tags, resource libraries, and Agent sessions stay on the device by default.
- Cloud backups store selected data in plaintext. Local gallery image files are not uploaded; albums, categories, membership references, and fixed-tag usage records can sync as lightweight data.
- Online galleries can contain third-party content. Rating filters do not replace user judgment.
- WebDAV security depends on the server and transport you configure. Keep a local copy of important data.

## 🆘 Support and feedback

- Report the version, platform, and steps to reproduce the problem in [LFN Issues](https://github.com/fuilyha56-wq/L.F.Novel.launcher/issues). Export logs from **Settings → About → Export diagnostic logs**. Remove personal information, tokens, and private images before posting.
- [Upstream issues](https://github.com/Aaalice233/Aaalice_NAI_Launcher/issues): report problems you can also reproduce in the original app.
- [Upstream releases](https://github.com/Aaalice233/Aaalice_NAI_Launcher/releases): download the original app, verify files, and read release notes.

## 🙏 Acknowledgments

Thanks to original author [Aaalice233](https://github.com/Aaalice233) and the NAI Launcher Contributors for the work this project builds on.

Thanks to [NovelAI](https://novelai.net/), [Codex Gallery](https://novelai.quicktagcloud.com/), [AgIzT/NovelAI-Tag](https://github.com/AgIzT/NovelAI-Tag), [Flutter](https://flutter.dev/), [Riverpod](https://riverpod.dev/), and all contributors and testers.

## 📄 License

This project is open source under the [MIT License](LICENSE) and retains the upstream copyright notice: Copyright (c) 2026 NAI Launcher Contributors. Third-party code and assets retain their own licenses. See [Third-Party Notices](THIRD_PARTY_NOTICES.md).
