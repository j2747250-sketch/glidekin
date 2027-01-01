# Design

```
 mic ─► speech ─► endpointer ─┬─► instant command ──────────────┐
 text ────────────────────────┴─► model, streaming ─► parser ─► safety gate ─► hands ─► macOS
                                   ▲                                 │            │
            warm frames + button list (display-aware)            Allow / Don't    every event needs a permit
                                                                                   ▲
 your mouse and keys ─► input tap ─► permit revoked ───────────────────────────────┘
```

`GlidekinCore` holds every decision and has no AppKit, so it is tested without a screen. `Glidekin` is the
thin native layer.

## Choices

**Where the time goes.** The screen is already captured when you ask. The front window's buttons are read
through accessibility in at most about 120 ms (300 ms the first time in an app). The model streams small
JSON objects and each one runs at its closing brace. While you finish a sentence the request is already on
its way; it is dropped if you say more. *Cost:* some wasted tokens. There is a switch.

**Buttons by identity, not by pixel.** The model gets a list such as `e12 button "Save"` as well as the
picture. Ids stay with the same element between reads. Coordinates are for things with no accessible name,
such as canvases, video and games. *Cost:* apps with poor accessibility fall back to pixels.

**Look, then click, then look again.** The target is re-read when the cursor arrives. If it moved, the
cursor follows. If its name changed, the click is not made. After anything that can move the page, old
coordinates are void. An accessibility press that times out is treated as done, never repeated as a click.

**Several displays.** Models answer 0-1000 within one display's picture. That is mapped to macOS's global
space in one tested function, so resolution, Retina scale and negative origins cannot leak in. If a display
is plugged in or out, the current task pauses.

**Letting go.** Each run holds a permit. Events are posted under the same lock that revokes it, so after
you touch the mouse nothing further is sent. The one exception releases a held drag at its starting point.
Mouse-down and up are sent together, so nothing is left pressed.

**A cursor of its own.** The orange cursor is drawn by Glidekin and moves at your display's refresh rate.
Native buttons are pressed without moving your pointer. Other clicks borrow it for about 50 ms and put it
back. *Limit:* macOS has one real pointer, so this is an illusion.

**Asking first.** A local rule set decides, using the label actually under the click, so text on a web
page cannot talk it out of asking. The model can add caution but not remove it. An approval covers one
action on one unchanged target. Password fields are refused.

**Hearing whole sentences.** While you talk, the sentence so far is re-read by Parakeet on the Mac about every
quarter second. Nothing runs until you have stopped speaking and every spoken moment has been read, so "scroll" is
never acted on while you are still saying "up". *Cost:* a 600 MB model. CI plays spoken commands through this path
on every change.

## Privacy

- The screen is captured only while the bar is open; the microphone only while its light is on.
- Frames and audio stay in memory. The picture and button list go to the model you chose, over https.
- Protected apps (password managers by default) are removed from the picture, and cannot be controlled.
  If one can't be hidden, no picture is sent.
- Password contents are never read. OpenAI requests are sent with `store: false`.
- Your provider's own retention policy still applies.

## How it differs from Skydive

| | Skydive | Glidekin |
|---|---|---|
| Input to the model | continuous video and audio | one fresh frame per decision, plus the button list |
| Knows you are talking to it | the model hears you | the model reads the words and can ignore them |
| Starts before you finish | yes, acts mid-sentence | thinks mid-sentence, acts when the sentence ends |
| Interjections ("no", "wait") | yes | yes, freezes on the first word |
| Model | fixed | your choice |
| Hides chosen apps | no | yes |

Fast-moving content (games, live video) is where one frame per decision will show most.

## Measured on a real Mac

One MacBook Air with Apple silicon, one display, macOS 27.3, version 0.2.0, from the built-in self-test:

| | median | 95% within | worst |
|---|---|---|---|
| Cursor flight plus click | 261 ms | 297 ms | |
| Mouse moved to control returned (30 simulated movements) | 0.1 ms | 0.4 ms | 1.1 ms |

All 14 reachable 16-point targets were hit exactly once, with no double clicks. The other two of the 16 were
hidden under the Dock, a flaw in that version of the test. This is one run on one machine. Speed from speech to
action depends on your model and is not included yet.

## Known limits

- Confirmation is based on words and rules. An unlabelled icon that sends something can slip through unless
  the model flags it. Use "Every click and keystroke" for sensitive work.
- Text is typed as Unicode, but shortcuts assume a QWERTY layout.
- No pinch, no multi-touch.
- The OpenAI speech option follows the published protocol but has not been run against the live service.
- Reading very large windows is capped; the model is told when the list is cut short.
