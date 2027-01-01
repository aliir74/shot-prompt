# ShotPrompt on iPhone

## Native app and Share Extension

Use iOS 18 or later, a Mac running this version of ShotPrompt with a compatible `t3-dispatch`, and Tailscale on both devices. The [Mac setup](#mac-turn-on-the-receiver) below also applies to the app. If you already use the Shortcut, keep the same URL and token.

1. Open [ShotPrompt.xcodeproj](../Apps/iOS/ShotPrompt.xcodeproj) in Xcode. Select the ShotPrompt scheme. The simulator needs no developer account.
2. For an iPhone, use an Apple development team that supports App Groups and Keychain Sharing. Create an untracked `Apps/iOS/Local.xcconfig` with the two settings below. Xcode derives the extension ID, App Group and shared Keychain group from the same bundle ID.
3. Select the phone and run. In **Set up connection**, enter the Mac’s HTTPS address including its port and the receiver token. Tap **Test and connect**. The app stores the connection in the device Keychain shared with its extension.
4. In Photos, the screenshot preview, Safari or Files, choose **Share → ShotPrompt**. Under **More** you can add it to Favorites. You can also start in ShotPrompt with a typed or dictated prompt.

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
SHOT_BUNDLE = com.example.shotprompt
```

To use a screen recording, stop recording in Control Center, then share the clip from Photos or select it in the composer. ShotPrompt samples up to four still frames in order, reserving space for other selections. Review the frames before sending. By default only the JPEGs reach T3.

Turn on **Include original video** to also send the MOV or MP4 file, including any sound and metadata such as location. Each video has its own switch. Removing any frame discards the associated original from the draft. Share the clip again to restore it. Saved drafts keep available originals and your choices on this iPhone until you send or delete the draft.

The 25 MB request limit includes the frames, video and base64 encoding. Trim larger recordings or leave the switch off. Video needs an updated Mac receiver and a `t3-dispatch` that accepts `--media` and uploads the file to T3. The selected agent may need a video tool to inspect it.

The composer accepts up to four images, web URLs, UTF-8 text and selectable PDF text. It downsamples photos to at most 3000 pixels on the long side and sends JPEGs without location metadata. Swipe between images. Tap an image to expand it, the text icon to extract text on the device, or the × to remove the current image. Shared web links keep page IDs (`id` and `page`) and YouTube video, playlist and time parameters. They omit credentials, other query parameters and fragments. Shared plain text is sent as supplied. Review each item before sending. The prompt plus context is limited to 64 KB and the encoded request to 25 MB.

Tap the Mac name at the top to choose a Mac for this prompt. **Settings → Default environment** applies to new prompts in both the app and the Share Extension. The initial choice is **Work Mac** (the host named `work-mac`) when listed, otherwise the connected Mac. Switching Macs keeps your text and attachments and loads that Mac’s projects and models. A retry stays on the original Mac.

For multiple environments, configure [receiverPeers](#several-macs-fall-back-when-one-is-off) on the Mac in Settings. Each Mac needs a current receiver with the same token. The app accepts HTTPS peers on that Mac’s Tailscale network and caches the list in the shared Keychain. Tap **Test and connect** again after changing the list. Older receivers and connections without peers work as a single Mac.

The app and Share Extension show the last folders and model lists saved on this iPhone while the selected Mac refreshes them. The protected cache is separate for each receiver and token. Disconnecting clears the known receivers’ lists. If a folder disappears, choose a new destination. “Saved” marks the last known default until the Mac replies. Choosing a model by name keeps that choice even if the default changes. Choose **Project default** to follow the Mac again. Sending still needs a live connection.

Tap the destination above the prompt to find recent threads or search threads and projects. New threads use project defaults unless you choose a model and effort. Press the effort and drag up or down to change it, or tap it to keep the slider open. The level marked **Default** follows T3. The last project is suggested for 15 minutes on the same Mac. Select an existing thread explicitly to continue it, including a thread on a linked Mac. It keeps its own environment and model.

Tap the bookmark to save a protected local draft. Open the tray at the top left of the app to find it. Sending saves a copy first and removes it on confirmation. If the connection drops, open the draft and tap the retry arrow with the same Mac. Its receipt prevents repeat dispatch for that request ID. If the Mac quit during dispatch, check T3 before starting a fresh prompt. Open a confirmed conversation from the app with **Open in T3**. The extension returns to the source app with **Done**.

If your Mac’s name changes, including after a receiver update, you may need to pick the destination again for an unsent draft. For a send awaiting confirmation, tap the retry arrow on the original Mac first.

For automatic capture, make a Shortcut with **Take Screenshot → Compose in ShotPrompt** and assign it to Back Tap or the Action button. On iOS 27 you can also pass a screenshot automation’s image into **Compose in ShotPrompt**. You can also pass a screen recording to the same action. Shortcuts asks whether to open ShotPrompt and attach the capture. Cancel to leave the app closed and the draft untouched. Confirm to review it. Remove any separate **Open App** step from the automation. If you start typing before the capture arrives, the capture joins your prompt. If the draft has too few free image slots or is awaiting confirmation, the capture waits in **Saved**. It does not send automatically.

### Return to the captured app after sending

1. Install [ShotPrompt Return](ShotPrompt%20Return.shortcut) on the iPhone. Keep that name. ShotPrompt uses this helper only when it cannot open the app directly.
2. In the screenshot automation, add **Get Current App** before **Compose in ShotPrompt**. Leave **Open When Run** on. Pass the screenshot from the trigger to **Screenshot or recording**.
3. In **Return App Bundle ID**, insert the **Current App** variable. Tap that variable and select **Bundle Identifier**. Keep **Compose in ShotPrompt** as the last action.

After the Mac confirms the send, ShotPrompt tries to reopen Discord, Photos, Obsidian, Slack, Telegram, WhatsApp, Spotify, YouTube, Instagram and Gmail directly. Existing automations need no changes. For other apps, or if iOS rejects the link, the helper briefly opens Shortcuts and switches back to the captured app. The app controls which screen it restores. The identifier stays on the phone. If multiple apps register the same link, iOS chooses which one opens.

A failed send leaves the composer open for retry. Switching apps, saving for later or removing the capture cancels the return. Leave the field empty for the usual receipt with **Open in T3**.

To recreate the helper, run `python3 scripts/make-shortcut.py --capture return --output "ShotPrompt Return.shortcut"` on a Mac signed into iCloud.

### Receiver API

All native endpoints use authenticated JSON POSTs. `/v1/environments` returns the configured receiver URLs. `/v1/projects` returns signed folders without querying linked environments. With older Macs the app falls back to `/v1/destinations`. Opening the picker requests recent threads. `/v1/destinations` accepts a search string (empty for recent items), `/v1/models` takes a project ID, `/v1/send` takes a [PhoneShot](../Shared/ShotPromptKit/PhoneAPI.swift), `/v1/send-video` takes the same payload with an array of original videos, and `/v1/status` takes the request UUID. Receipt files under Application Support/ShotPrompt/Receipts store a digest of the request, the outcome and optional T3 link. The Mac removes temporary attachments after dispatch. It keeps receipts so an old draft cannot repeat a send. Keep the receiver token private. It authorizes thread searches and agent requests. Use HTTPS over the tailnet.

## Original Shortcut

Take a screenshot on the iPhone, type a prompt, and a new T3 Code thread opens on your Mac with the screenshot and the prompt. The Mac app's receiver takes the request; the phone reaches it over Tailscale.

```
iPhone screenshot → Shortcuts automation → Ask for Input → save the prompt → connect Tailscale → GET /route → POST /shot (tailnet) → ShotPrompt.app → $SHOT_PROMPT_DISPATCH → T3 thread
```

The prompt is saved before anything touches the network: it goes to the clipboard and, with the time, to the end of `iCloud Drive/Shortcuts/ShotPrompt-drafts.txt` (newest last). A failed request stops an iPhone shortcut on the spot, so a Mac that is off or a VPN that is down never loses what you typed.

Start the prompt with `@project` to send the thread to that T3 project, for example `@shot-prompt why is this icon blurry?`. Case does not matter and names may have spaces. A title T3 shows twice matches the first one in the picker: the default project, then the most recently used. Without it, the thread goes to `$SHOT_PROMPT_CWD`.

## Mac: turn on the receiver

```sh
defaults write io.github.aliir74.shot-prompt receiverPort -int 8790
defaults write io.github.aliir74.shot-prompt receiverToken -string "$(openssl rand -hex 24)"
launchctl kickstart -k gui/$(id -u)/io.github.aliir74.shot-prompt
tailscale serve --bg --https=8444 http://127.0.0.1:8790
```

The receiver listens on 127.0.0.1 only and needs the token on every request. `tailscale serve` publishes it to your tailnet, never the internet. Pick any free HTTPS port; T3's own Tailscale setting owns `:443`. Check it:

```sh
curl -H "Authorization: Bearer $(defaults read io.github.aliir74.shot-prompt receiverToken)" \
  https://<your-mac>.<tailnet>.ts.net:8444/projects
```

## Several Macs: fall back when one is off

Point the phone at a Mac that is always on and give that Mac the receivers to try, in order (its own URL included). Every Mac takes the same token:

```sh
defaults write io.github.aliir74.shot-prompt receiverPeers -array \
  https://work-mac.<tailnet>.ts.net:8444 https://home-mac.<tailnet>.ts.net:8444 https://office-mac.<tailnet>.ts.net:8444
```

The shortcut asks it `GET /route` and sends the shot to the first receiver whose `/projects` answers within 3 seconds. On a Mac that only stands in, `defaults write io.github.aliir74.shot-prompt receiverOnly -bool true` runs the receiver without watching captures or showing the menu bar icon. If ShotPrompt's dispatch reads a project under `~/Downloads`, macOS may hold the dispatch on a privacy prompt, ShotPrompt's own or another app's (on 2026-12-09 a Claude Code update's Downloads prompt on a locked screen held a shot for 7 minutes). Make the dispatch command a script that runs `t3-dispatch` over `ssh <this mac>` instead: an SSH session may read `~/Downloads`.

Routes:

- `GET /route`: `{"ok": true, "url": "<first receiver that answers>"}`, or 503 with `{"ok": false, "message": ...}` when none does. Without `receiverPeers` it names this receiver.
- `GET /projects`: a JSON array of the picker's project names.
- `POST /shot`: JSON `{"prompt": "...", "image": "<base64 PNG/JPEG/GIF/WebP>", "project": "<optional name>"}`, or a multipart form with the same fields (`image` as a file). Replies with JSON: `{"ok": true, "message": "Started a T3 thread in <project>.", "project": ..., "threadUrl": ..., "appLink": "t3code://threads/<environment>/<thread>"}`, or `{"ok": false, "message": "<error>"}`. An explicit `project` wins over an `@project` prefix. If the dispatch takes longer than 20 seconds, the reply is `202` with `"pending": "true"` and no `appLink`: the Mac has the shot and the thread opens when T3 gets to it, so the shortcut says "still starting" and you should not send it again. The log shows `late dispatch finished` (or `failed`) when it ends.

## iPhone: install the shortcut

1. Get Tailscale on the iPhone and turn on VPN On Demand, so the shortcut reaches the Mac without opening Tailscale first. Or build your copy with `--vpn-id`: the shortcut then connects Tailscale itself before sending. The id is the `identifier` inside the `WFVPN` of a Set VPN action you made for Tailscale on the phone.
2. Open `ShotPrompt.shortcut` on the iPhone (AirDrop, a chat, or a tailnet URL in Safari; a Taildrop file in Files asks for Face ID first). When asked, paste the receiver URL (`https://<your-mac>.<tailnet>.ts.net:8444`) and the token.
3. Shortcuts → Automation → New Automation → the screenshot trigger (iOS 27.2 words it "When I save a screenshot to Photos, Files or Clipboard") → Run ShotPrompt. Keep **Automation** on; leave **Notify** off.

Every screenshot now asks for a prompt; Cancel skips it. After sending, an **Open in T3?** alert names the project: OK opens the new thread in the T3 Code app (`t3code://threads/<environment>/<thread>`), Cancel stays where you are. The first run asks to allow sending the photo to your Mac and opening T3 Code: choose Always Allow / Allow.

iOS runs the automation only once the screenshot is saved, which is when the corner thumbnail goes away (about 3 seconds). Swipe the thumbnail off the screen to save it, and get the prompt, at once.

Before iOS 27, or to send only when you choose: install `ShotPrompt-BackTap.shortcut` instead. It takes the screenshot itself, so put it on Settings → Accessibility → Touch → Back Tap, or on the Action button.

Make your own copies (for example with your URL and token as the import defaults) with `scripts/make-shortcut.py --help`. It signs them with `shortcuts sign`, which needs a Mac signed in to iCloud.
