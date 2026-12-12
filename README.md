# macropad-1189-8890

Program the cheap 6-key + 1-knob USB macropad (USB ID `1189:8890`, sold as "MINI KeyBoard") from macOS, with no vendor software.

![The 6-key + knob macropad](docs/keypad.jpg)

The seller's configuration tool only runs on Windows. This is a single-file Swift command-line tool that writes your key bindings straight into the keypad's own memory (the seller's manual describes its app saving bindings to the device too), so no driver or background app is needed afterwards.

## The keypad

| | |
|---|---|
| Layout | 6 keys (3x2) + 1 rotary knob that also clicks |
| Connection | USB-C, wired |
| USB ID | vendor `0x1189`, product `0x8890`, no product string |
| USB interfaces | 0: keyboard, 1: configuration (one interrupt OUT endpoint `0x02`), 2: keyboard + media keys, 3: mouse |
| Can send | key chords (up to 5 in a row) or one media key per binding (the protocol also has mouse actions; this tool does not implement them yet) |

Key numbering, looking at the keypad with the knob on the right:

```
key1  key2  key3   (knob)
key4  key5  key6
```

The knob has three bindings: `knob-ccw` (turn left), `knob-press` and `knob-cw` (turn right).

## Requirements

- macOS (tested on macOS 26, Apple Silicon; Intel should work but is untested).
- Xcode Command Line Tools (`xcode-select --install`), for `swiftc`.
- No sudo and no extra permissions. The configuration interface has no macOS driver attached, so a normal user can write to it.

## Build

```sh
./build.sh          # produces ./macropad
./macropad self-test
```

## Use

1. Plug the keypad in with a USB cable.
2. Check that it is found:
   ```sh
   ./macropad list
   ```
3. Write a config file (start from [`examples/generic.conf`](examples/generic.conf)):
   ```
   # key1 types 1, key2 copies, key3 selects all and copies; the knob controls volume
   layer 0 key1 = key 1
   layer 0 key2 = key cmd+c
   layer 0 key3 = keys cmd+a, cmd+c
   layer 0 knob-ccw = media voldown
   layer 0 knob-press = media mute
   layer 0 knob-cw = media volup
   ```
4. Preview exactly what will be sent, then upload:
   ```sh
   ./macropad dry-run my.conf
   ./macropad upload my.conf
   ```

Each binding is written separately, so a file that names only some targets should leave the others alone (expected from the protocol, not yet tested on hardware).

### Config format

One binding per line; `#` starts a comment; names are case-insensitive.

```
layer <0-2> <target> = key <chord>
layer <0-2> <target> = keys <chord>, <chord>, ...    (1 to 5 chords, pressed in order)
layer <0-2> <target> = media <name>
```

- **target**: `key1` to `key6`, `knob-ccw`, `knob-press`, `knob-cw`
- **chord**: optional modifiers joined with `+`, then one key, e.g. `a`, `cmd+shift+4`, `ctrl+alt+f13`
  - modifiers: `ctrl`, `shift`, `alt`/`opt`, `cmd`/`gui`, and right-hand versions `rctrl`, `rshift`, `ralt`/`ropt`, `rcmd`/`rgui`
  - keys: `a`-`z`, `0`-`9`, `f1`-`f24`, `enter`, `esc`, `backspace`, `tab`, `space`, `minus`, `equal`, `leftbracket`, `rightbracket`, `backslash`, `semicolon`, `quote`, `grave`, `comma`, `dot`, `slash`, `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `delete` (forward delete; the Mac "delete" key is `backspace`)
- **media**: `play`, `next`, `prev`, `stop`, `mute`, `volup`, `voldown`, `brightnessup`, `brightnessdown`

Mistakes are rejected with the line number before anything is sent, and a file with no bindings is refused.

### Running apps or scripts from a key

The keypad only sends input events (keys, media keys). To launch an app or run a script, bind the key to a chord you never type (for example `ctrl+alt+cmd+f13`), then catch that chord with an automation tool such as Hammerspoon, Keyboard Maestro, BetterTouchTool or the Shortcuts app.

## Commands

| Command | Touches the keypad? | What it does |
|---|---|---|
| `list` | opens interface 1 to read its descriptors, sends nothing | Finds the keypad and shows its interfaces and the config endpoint |
| `self-test` | no | Checks the packet encoder against reference byte sequences |
| `dry-run <conf>` | no | Prints every 64-byte packet `upload` would send |
| `upload <conf>` | **writes** | Sends the bindings |
| `led <mode>` | **writes** | Sets the LED mode (experimental, see below) |
| `reset` | resets the USB port; sends nothing on interface 1 | Makes macOS drop and re-enumerate the keypad, like unplugging it (power stays on); bindings are kept |

### After the Mac sleeps

After a Mac sleep the knob has been seen sending wrong-direction or extra volume clicks on fast turns, until the keypad was unplugged and plugged back in. [`examples/hammerspoon-wake.lua`](examples/hammerspoon-wake.lua) runs `macropad reset` 3 seconds after every wake so you do not have to replug. Whether a USB reset clears the fault as reliably as a physical replug is not verified yet.

## Status

- Verified on real hardware: digits on all 6 keys (positions as in the diagram above), volume down/up on the knob, mute on knob press, and `reset` re-enumerating the keypad with its bindings intact.
- Not verified yet: modifier chords and multi-chord sequences, brightness media keys, F13-F24, partial uploads, bindings surviving a replug or a second computer, `led` modes (the seller's printed manual says mode `0` turns the lights off), and layers 1 and 2 (the protocol has them, but it is unclear how this board switches layers).

## How it works

The keypad listens for 64-byte packets on interrupt OUT endpoint `0x02` of USB interface 1. The protocol is documented in the header of [`macropad.swift`](macropad.swift) and in [`AGENTS.md`](AGENTS.md). Thanks to [kriomant/ch57x-keyboard-tool](https://github.com/kriomant/ch57x-keyboard-tool) (MIT), which reverse-engineered this protocol family. This tool is a separate implementation using only Apple's IOUSBHost framework, with no third-party dependencies.

## Other models

Only `1189:8890` is supported. Similar keypads with other USB IDs (`1189:8840`, `1189:8842`, ...) use a different packet format; see `AGENTS.md` before trying to add one.

## License

MIT. See [LICENSE](LICENSE).
