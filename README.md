<img src="docs/images/icon.png" width="96" alt="Glidekin icon: two cursors flying side by side, one white and one orange">

# Glidekin

A Mac assistant you talk or type to. It sees the screen, uses its own cursor and keyboard, draws on
the screen to show you things, and lets go the moment you touch the mouse.

macOS 14 or later. Swift only: no Python service, no Electron. One dependency, FluidAudio, for speech. MIT licensed.

**[Download for Mac](https://github.com/j2747250-sketch/glidekin/releases/latest/download/Glidekin.dmg)** (macOS 14 or later)

**[Website, with a demo you can try](https://j2747250-sketch.github.io/glidekin/)**

[<img src="docs/images/demo.jpg" width="720" alt="Watch the demo: Glidekin opening Street View on the Brooklyn Bridge from a spoken command">](https://j2747250-sketch.github.io/glidekin/#video)

**[Watch the 48-second demo](https://j2747250-sketch.github.io/glidekin/#video)**: a real recording, with waits shortened.

<p>
<img src="docs/images/glidekin-working.png" width="480" alt="The floating bar showing the current action and a three-step plan">
<img src="docs/images/glidekin-confirm.png" width="480" alt="The floating bar asking whether to allow clicking Send in Mail">
</p>

> **Early version.** It controls your real mouse and keyboard. It asks before sending, paying or deleting,
> but that check isn't perfect. Try it on harmless tasks first. **Esc twice** stops it.
>
> An independent project inspired by OpenAI's Skydive. Not affiliated with or endorsed by OpenAI.

## Set up

**With the download:** open the DMG and drag Glidekin onto Applications. The first time you open it, macOS says it
can't verify the app, because it isn't signed with a paid Apple Developer account. Click Done, then go to System
Settings > Privacy & Security and click **Open Anyway**. Continue from step 3. Intel Macs are untested.

**From source:**

1. **Tools.** If you don't have them: `xcode-select --install`. Full Xcode is not needed.
2. **Build and open.** Building takes about a minute.
   ```sh
   git clone https://github.com/j2747250-sketch/glidekin.git
   cd glidekin
   scripts/build_app.sh --install
   ```
   Or double-click `Install Glidekin.command`. Either one puts Glidekin in `~/Applications` and opens it. Look for the two cursors in the menu bar.
3. **Permissions.** The setup window asks for two. If Screen Recording still shows as off after you
   allow it, press Restart Glidekin.
   - Accessibility: to click, type, read button names and notice your mouse.
   - Screen Recording: to see the screen while the bar is open.
4. **Model.** In Settings, choose a preset, paste its API key and save. The key goes to your Keychain.
5. **Voice.** Press the microphone, or ⌘D while the bar has the keyboard. macOS asks for Microphone
   the first time, and Glidekin asks to download its voice model.

**Keep permissions across rebuilds.** macOS ties them to the app's signature. Once: Keychain Access >
Certificate Assistant > Create a Certificate, name `Glidekin Local`, type Code Signing. The build script
finds it. Without it, remove and re-add Glidekin in both permission lists after each rebuild.

**If ⌃Space switches your keyboard language,** turn that off in System Settings > Keyboard > Keyboard
Shortcuts > Input Sources, or open Glidekin from the menu bar.

## Use

| Do | How |
|---|---|
| Open or close | ⌃Space |
| Type or talk | text field, or microphone (⌘D) |
| Correct it mid-task | just say it: "no, the other one" |
| Take over | move the mouse, click, scroll or press a key |
| Give it back | say "continue", or press play |
| Pause | say "wait", or the pause button |
| Stop | Esc twice within a second, the stop button, or say "stop" |
| Be shown, not helped | "show me where…" draws on the screen and touches nothing |

These run without a model: scroll up/down, open <app>, click <exact button name>, copy, paste, undo,
select all, new tab, press enter/escape/tab, clear.

## Models

| Preset | Notes |
|---|---|
| GPT-6.1 Terra (default) | the model Skydive itself runs on, with reasoning off for speed |
| Claude Haiku 5.5 | cheaper; effort set to low |
| OpenRouter, or any Chat Completions address | includes DeepSeek-style services. Choose "Never" for images if the model is text-only; it then works from button names alone |
| DeepInfra | API: Chat Completions. Address: `https://api.deepinfra.com/v1/openai`. DeepSeek V4.1 Flash 1214 works well and costs far less than the default |
| Ollama, LM Studio | nothing leaves the Mac. Small local models are noticeably less reliable |

Speech, chosen under Settings > Voice:

- **Parakeet Ultra** (default) runs on your Mac. English and 24 other European languages. The first time you turn on the
  microphone it asks to download the model, about 600 MB, once. A Parakeet model already in the shared FluidAudio
  folder is reused. Needs Apple silicon.
- **Apple**, on this Mac. Used automatically for languages Parakeet doesn't cover, such as `hi-IN`.
- **OpenAI** streaming, which sends your voice to OpenAI.

## Test and measure

- `scripts/test.sh`: logic tests, including real HTTP streaming against a mock provider.
- `swift run -c release glidekin-bench --ttft 600 --chunk 15`: the engine against a **simulated** Mac and
  model. Use it to compare design changes, not to predict real speed.
- **Diagnostics** in the menu bar, for real numbers:
  - *Run self-test* clicks 16 small targets on every display, counts exact and double hits, and measures
    mouse movement to control returned. No model needed.
  - After normal use it shows voice to action, first token, action success and task outcomes, with p50 and
    p95. The log (`~/Library/Application Support/Glidekin/metrics.jsonl`) holds timings and counts only.

See `docs/DESIGN.md` for how it works, the trade-offs and the known limits.

## Contributing

Issues and pull requests are welcome. Please run `scripts/test.sh` first. For a wrong click or a slow
response, include the text from **Diagnostics**: it holds timings and counts only. Never paste an API key.

## Licence

[MIT](LICENSE). Speech uses FluidAudio and the Parakeet Ultra model; see [credits](THIRD_PARTY_LICENSES.txt).
