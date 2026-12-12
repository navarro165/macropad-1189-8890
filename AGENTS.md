# AGENTS.md

Guidance for AI coding agents (and humans) using or changing this repo.

## What this is

`macropad.swift` is a single-file macOS CLI that programs the 6-key + 1-knob USB macropad with USB ID `1189:8890`. It writes key bindings into the keypad's own memory. Read `README.md` for user-level usage.

## Ground rules

1. **Never run `upload`, `led` or `reset` without the user's go-ahead.** The first two write to the keypad; `reset` disconnects it for about half a second. Use `self-test` and `dry-run` to check your work; both are offline.
2. **Show the `dry-run` output to the user** before an `upload` that you wrote the config for.
3. **Only interface 1, endpoint `0x02` may be written.** Interfaces 0, 2 and 3 are the live HID interfaces (keyboard, keyboard + media keys, mouse); never open them.
4. **No dependencies.** Only Foundation, IOKit and IOUSBHost; build with `./build.sh` (`swiftc`). Do not add Swift packages, Homebrew or a vendor tool.
5. **No sudo and no TCC prompts are needed.** If an approach needs them, it is the wrong approach.
6. **Do not try to record keystrokes to verify a binding.** On macOS that needs Input Monitoring, and it is invasive. Ask the user to press the key in a text field and tell you what appeared. For media keys you can check state yourself, e.g. `osascript -e "get volume settings"`. Note that volume 0 also reports `output muted:true`, so raise the volume before testing mute.

## Typical tasks

### Change what a key does

1. Edit (or copy) a config file; grammar is in `README.md` -> "Config format".
2. `./macropad dry-run <file>` and check the packets.
3. With the user's OK, `./macropad upload <file>`.
4. Ask the user to test the key.

Each binding is written separately, so a one-line file should change one key (expected from the protocol; not yet tested on hardware, so ask the user to check the other keys afterwards).

### Trigger an app or script from a key

The keypad only sends input events. Bind the key to an otherwise unused chord (`f13` to `f20`, or something like `ctrl+alt+cmd+f13`), then bind that chord in a host-side automation tool (Hammerspoon `hs.hotkey.bind`, Keyboard Maestro, Shortcuts, ...). Leave the keypad mapping generic and put the logic in the automation tool.

### Add a key name or media code

- Keyboard names live in `keyCodes` (HID Usage Page 0x07, Keyboard/Keypad).
- Media names live in `mediaCodes` (HID Usage Page 0x0C, Consumer). Values are 16-bit and sent little-endian.
- Update the lists in `README.md` too, and add a `self-test` vector if the encoding path is new.

### Add a test vector

`cmdSelfTest()` holds `(config line, expected packets)` pairs. Packets are listed without their zero padding; the test pads them to 64 bytes. Keep vectors in sync with the protocol table below. Coverage is thin (4 vectors, no multi-chord, knob-press or layer 1-2 vector yet); adding those is a good first change.

## Protocol (1189:8890)

Every packet is exactly 64 bytes: the bytes shown, then zeros. Send them one at a time as interrupt OUT transfers to endpoint `0x02` of interface 1.

1. **Init**: one packet of 64 zero bytes, before anything else.
2. For each binding, with `LW = layer + 1` (layer 0..2 on the config side):

| Packet | Bytes |
|---|---|
| START | `03 FE LW 01 01` |
| keyboard, N chords (1..5) | N+1 packets: `03 KEY (LW<<4 \| 01) N i MOD CODE` for `i = 0..N`; packet `i = 0` is empty (`MOD = CODE = 0`), packet `i` carries chord `i` |
| media | `03 KEY (LW<<4 \| 02) CODE_LO CODE_HI` |
| FINISH | `03 AA AA` |

3. **LED** (experimental): `03 A1 01`, `03 B0 18 MODE`, `03 AA A1`.

Key ids: `key1`..`key6` = `0x01`..`0x06`; knob CCW `0x0D`, press `0x0E`, CW `0x0F`.
Modifier bits (standard HID): ctrl `0x01`, shift `0x02`, alt `0x04`, gui/cmd `0x08`, right-hand versions `0x10`, `0x20`, `0x40`, `0x80`.

Known limits on this model: no delays inside a chord sequence; at most 5 chords per key. The protocol also has a mouse binding kind (`0x03`: click, move, drag, wheel) that this tool does not implement yet. Its layout is in the reference project below; if you add it, also add self-test vectors.

Source of the protocol: [kriomant/ch57x-keyboard-tool](https://github.com/kriomant/ch57x-keyboard-tool), `src/keyboard/k8890.rs` (MIT). This repo is a separate implementation; treat that file as documentation and do not vendor its code.

## Other keypad models

The `1189:8840` / `1189:8842` family (and some `514c:*` boards) use a different packet layout, and most of them use endpoint `0x04` instead of `0x02` (see `src/config.rs` in the reference project). Do not just change `PID`: implement the other layout separately, behind a check on the detected product ID, with its own self-test vectors, and confirm the interface/endpoint with `list` first.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `macropad not found` | Not plugged in, or a different product ID (`ioreg -p IOUSB -l -w0 \| grep -A3 -B3 '"idVendor" = 4489'`) |
| `USB interface 1 ... not found` | Different firmware/model; run `list` and compare to the README table |
| Interface open fails with an exclusive-access error | Another program holds interface 1 (e.g. a vendor tool); quit it |
| Transfer timed out | Replug the keypad, try another port or cable, rerun |
| Upload succeeds but nothing changed | Check the layer: only `layer 0` has been verified to be the active one |
| macOS "Keyboard Setup Assistant" pops up on first plug-in | Harmless; quit it |
