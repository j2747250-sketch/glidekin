**Voice now works far better.** Glidekin uses Parakeet Ultra, a speech model that runs on your Mac. The first time you turn on the microphone it asks to download the model (about 600 MB, once).

- Words appear as you speak, and it waits for you to finish instead of acting on half a sentence.
- If Apple's speech recognition hears you but returns nothing, Glidekin says so instead of staying silent.
- The self-test keeps clear of the Dock.

## Install

1. Download **Glidekin.dmg**, open it and drag Glidekin onto Applications.
2. Open Glidekin. macOS says it can't verify the app, because it isn't signed with a paid Apple Developer account. Click **Done**.
3. Go to **System Settings > Privacy & Security**, scroll down and click **Open Anyway**. You do this once per version.
4. Allow Accessibility and Screen Recording, then choose a model in Settings.

Needs macOS 14 or later. Used so far on Apple silicon; the Intel half of the app is untested.

**Updating?** macOS treats each version as a new app. In Privacy & Security, remove Glidekin from Accessibility and Screen Recording, then allow it again.

This is an early version that controls your real mouse and keyboard. Start with harmless tasks. **Esc twice** stops it.

This download was built by GitHub from the public source. If you'd rather not bypass the macOS warning, build it yourself: see the README.
