# trackfx — system sounds from your MacBook trackpad

> This fork adds **trackfx**: a small background tool that plays short, quiet sounds through the trackpad's
> haptic motor when things happen on your Mac. It's built on [NO SPEAKER](https://github.com/os6/nospeaker)
> by Cody Collier (a90.com); the original README follows below.

| Event | Sound |
|---|---|
| USB drive or disk plugged in / ejected, disk image (.dmg) mounted / ejected | three bell notes up / down |
| Bluetooth device or wired headphones connected / disconnected | two bell notes up / down |
| Focus mode changes (via Shortcuts) | a short hunting-horn call |
| Evening / Sleep focus turns on (via Shortcuts) | a soft horn going down |
| Message from chosen contacts (via Shortcuts) | `... -- ...` (SMS in morse) as a low vibrate buzz |
| Screen unlocked, or login after start-up | a 7-note greeting |
| Every hour, 08:00–22:00 | two strikes |
| Charger plugged in / unplugged | quick notes filling up / draining |
| Battery drops to 20 / 10 / 5 % | a heartbeat, faster as it gets lower |
| macOS plays its alert sound | "beep-beep": two short steady notes |

Everything plays at 0.4 of the motor's normal maximum, one sound at a time, never longer than 2 seconds,
and nothing plays 23:00–08:00. As a safety net it stops after 10 sounds in a minute or 3 minutes of motor time in
a day (a normal day uses about a minute). The same event twice within 2 seconds plays once (5 seconds for
Bluetooth, where one device often reports itself twice).

### Install

Needs a Mac with a Force Touch trackpad, Apple Silicon, and Xcode or the Command Line Tools.
Tested on a MacBook Air (Mac16,12) with macOS 27.2.1.

```sh
git clone <this repo> && cd <repo>
./install.sh
```

This builds `trackfx`, copies it to `~/Library/Application Support/trackfx/`, links `~/.local/bin/trackfx`,
and starts it as a LaunchAgent (`local.trackfx`) that runs at login. The first time, macOS asks for Bluetooth
access: allow it. `./install.sh uninstall` removes the LaunchAgent.

To type just `trackfx` instead of `~/.local/bin/trackfx`, add that folder to your PATH and open a new terminal
window:

```sh
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

Or link it into `/usr/local/bin`:

```sh
sudo mkdir -p /usr/local/bin
sudo ln -sf ~/Library/Application\ Support/trackfx/trackfx /usr/local/bin/trackfx
```

Don't move the binary itself: the LaunchAgent runs it from `~/Library/Application Support/trackfx/`, and macOS
ties the Bluetooth permission to that path.

### Use

```sh
trackfx status          # on/off, motor time today, last health check, last events
trackfx health          # look for haptic driver errors in the last 7 days
trackfx off | on        # silence everything / turn it back on
trackfx play focus      # ask the daemon to play a sound (what Shortcuts uses)
trackfx test hello      # play a sound right now, for listening
trackfx help            # all commands, including tone / morse / chime / horn for trying your own sounds
```

Log: `~/Library/Logs/trackfx.log`.

### Settings and files

Everything lives in `~/Library/Application Support/trackfx/`:

- `bt-ignore.txt`: Bluetooth devices that should stay silent (a phone that keeps reconnecting, say), one name per
  line, exactly as macOS shows it. Read on every connect, so no restart is needed. Devices with no name are
  always ignored.
- `state.json` (motor time used today), `health.txt` (last health check), `off` (present while trackfx is off).

The level, limits and quiet hours are constants at the top of the trackfx section in
[trackfx.swift](trackfx.swift); change them and run `./install.sh` again.

### How events are detected

- Drives and disk images: macOS mount / unmount notifications, plus `diskutil` to skip internal volumes.
- Bluetooth: IOBluetooth connect / disconnect notifications. Bluetooth Low Energy mice and keyboards never send
  the disconnect one, so trackfx also watches their input devices disappear from the I/O registry.
- Headphone jack: CoreAudio's built-in output source.
- Charger and battery: IOPowerSources. Greeting: screen unlock, or login within 5 minutes of start-up.
- Alert sound: macOS has no event for it, so trackfx follows the sound server's log (`log stream` on
  `systemsoundserverd`, which logs every alert sound as system sound 4096). It also plays when the Mac is muted.
- Focus modes and messages: Shortcuts, below.

### Focus modes and messages (Shortcuts)

macOS doesn't tell apps which Focus mode is on, so these come from Shortcuts (macOS 26 or later, where
triggers go straight into a shortcut). Allow scripts once: Shortcuts › Settings › Advanced › Allow Running
Scripts. Then make a shortcut with a **Run Shell Script** action:

- **Focus:** triggers "When <mode> turns on or off" for each mode (they combine with "or"), script
  `~/.local/bin/trackfx play focus`. For a calmer sound when an evening or sleep mode turns on, make a second
  shortcut with "turns on" for that mode and `~/.local/bin/trackfx play evening` (and set that mode to
  "turns off" in the first one).
- **Messages:** trigger "When I get a message" (it needs a sender; add the contacts you care about), script
  `~/.local/bin/trackfx play sms`.

To stop the "automation ran" banners: System Settings › Notifications › Shortcuts › alert style None.

### Caveats

- **Your trackpad's haptics can fail.** In [os6/nospeaker#15](https://github.com/os6/nospeaker/issues/15) a
  MacBook Air lost its click feedback for good after the full nospeaker show ran a few times in a row (minutes of
  sound at full strength). trackfx is much gentler (0.4 level, which is roughly a sixth of the power, a few seconds at
  a time), but nobody knows exactly where the motor's limit is. Don't raise the level, and use it at your own risk.
- Once a day trackfx looks in the system log for haptic driver errors. If it finds any, it switches itself off and
  shows a notification. Check by hand any time with `trackfx health`.
- MultitouchSupport is a private Apple framework; a macOS update can break this at any time.
- An eject sound means the volume has been unmounted, so it's safe to unplug. At night there's no sound, so
  check Finder instead.

---

```text
────────────────────────  a90.com presents  ─────────────────────────

    _   __ ____      _____  ____   ______ ___     __ __  ______ ____
   / | / // __ \    / ___/ / __ \ / ____//   |   / //_/ / ____// __ \
  /  |/ // / / /    \__ \ / /_/ // __/  / /| |  / ,<   / __/  / /_/ /
 / /|  // /_/ /    ___/ // ____// /___ / ___ | / /| | / /___ / _, _/
/_/ |_/ \____/    /____//_/    /_____//_/  |_|/_/ |_|/_____//_/ |_|

─  haptic voice synthesis  ─────────────────────────────  trackpad  ─
```

**Mute your Mac. Your trackpad will still talk.**

There's no speaker in a MacBook trackpad, just a small haptic motor that taps the glass so you feel a click.
NO SPEAKER drives that motor up to 4,000 times a second, fast enough to make sound you can hear, and turns it
into a voice. It talks, sings, raps, and becomes an instrument under your finger.

One command. About a minute and a half. No speakers used.

[Watch the demo on X](https://x.com/codycollier/status/2124505859883716918), with the sound on.

## 01 / before you start

```text
[ mute your mac ]        it still talks; that's the point
[ put it on a table ]    on your lap it's much quieter
[ hands off the glass ]  until it asks you to touch it
```

**Space** skips a part. **q** or **Ctrl-C** goes to the end.

## 02 / run it

`[ one line ]`

```sh
curl -fsSL a90.com/nospeaker | sh
```

Downloads the latest release to `~/.local/bin/nospeaker` and starts the show. `a90.com/nospeaker` points
to [play.sh](play.sh) in this repo, so you can read what it runs first.

`[ download ]`

Grab `nospeaker.zip` from the [latest release](https://github.com/os6/nospeaker/releases/latest),
unzip it and run `./nospeaker` in Terminal. Signed with a Developer ID and notarized by Apple.

`[ from source ]`

Needs Xcode or the Command Line Tools (`xcode-select --install`). Builds one program for Apple Silicon
and Intel Macs. Built with only the Command Line Tools, the Intel part needs macOS 13 or later.

```sh
git clone https://github.com/os6/nospeaker
cd nospeaker
./build.sh
./nospeaker
```

## 03 / play with it

```text
./nospeaker "hello there"            say anything
./nospeaker --voice Daniel "hello"   in another macOS voice
./nospeaker --sweep                  a rising tone, 100 Hz to 4 kHz

--dark                               white on black
--plain                              no visuals, plain text
--external                           play through an external Magic Trackpad
```

## 04 / needs

A Force Touch trackpad (built into MacBooks from 2015 on, or a Magic Trackpad 2 or newer), and macOS 12 or
later. Without a Force Touch trackpad, it says so and exits.

```text
tested on

MacBook Pro (Mac17,10)         M5 Max   macOS 27.2.1   everything works
MacBook Pro (MacBookPro15,1)   Intel    macOS 15.7.4   works, built from source
```

Not tested yet: a Magic Trackpad, and versions of macOS older than 15. MultitouchSupport is private, so
older systems may lack the functions it uses, and loudness differs between trackpads. If you try it on another
Mac, open an issue with your model, your macOS version and how it sounded.

## 05 / how it works

```text
say ──▶ formants ──▶ two tones ──▶ motor ──▶ glass
        per 10 ms    F1 + F2       haptics   sound
```

**Why you can hear it.** The trackpad has no speaker, but the motor moves the glass. Driven back and forth
hundreds or thousands of times a second, the glass vibrates fast enough to make sound you can hear. It's quiet
because the motor is built for short taps, not for sound.

**The motor.** `MultitouchSupport` is the private framework macOS uses for the trackpad. Its function
`MTActuationCreateFromDictionary` takes a description of a vibration, a list of sine tones with a frequency,
a strength and a length each, and `MTActuationActuate` plays it on the motor. Apple's public haptics API only
offers three fixed taps.

**The range.** Measured with the MacBook's own microphone, every semitone from 98 Hz to 3,951 Hz: how loud it
is over a quiet room, and how much of the sound is the note itself.

```text
│                                      ###
│                          #+#     +++#####        #
│                         +#+#+   .+++#####       .#
│              .       ++++#+#+   .+++#####    # #.# #
│   ++        +. . #..+++++#+#++++.+++#####+ #####.###          .#
│   +++#.     +...+#..+++++#+#++++.+++#####+ #####.####+        .#
│  ++++#...   +...+#..+++++#+#++++.+++#####+.#####.####+        .#
│ .++++#...++++...+#..+++++#+#++++.+++#####+.#####.####+  +#    .#
│..++++#...++++...+#..+++++#+#++++.+++#####+.#####.####+#.+#  .#.#
│..++++#...++++...+#..+++++#+#++++.+++#####+.#####.####+#.+#+..#.#
└─────────────────────────────────────────────────────────────────
      131         262         523         1047        2093    3951
   public notes stop at 600 Hz ─┘

across: every semitone, in Hz · up: loudness, +16 to +34 dB
# clean note   + fair   . mostly buzz
```

It's loud from about 100 Hz to 4 kHz, with a few dead spots where the glass resonates. Its loudest, cleanest
notes are around 1 kHz, which covers the most important part of a voice.

**The voice.** macOS's own voice speaks the line into memory. Every 10 ms, linear prediction finds the voice's
two strongest resonances (formants), its loudness and its pitch. The motor plays those two resonances as tones,
restarted on every beat of the pitch, so they buzz like a voice instead of whistling. Hiss sounds (s, f, t)
become quick bursts of high tones. Two resonances beat three: in a blind test they were clearer, and louder,
because the motor's strength is split fewer ways.

It sounds robotic, and it's much easier to follow when you can read along, which is why the show types every
line as it speaks.

**The code.** One Swift file, [nospeaker.swift](nospeaker.swift), with no dependencies.

## 06 / caveats

- **Is it safe?** It never drives the motor past its normal maximum strength. Going past it is possible and
  louder, but the driver starts to stall, so nospeaker doesn't.
- MultitouchSupport is private and undocumented, so a macOS update could break this.

The MultitouchSupport function names were learned from the open-source Tactile project. Everything else was
measured on a MacBook.

```text
──────────────────────  thanks for listening  ───────────────────────
```

Made by [Cody Collier](https://x.com/codycollier) · [a90.com](https://a90.com) · [MIT license](LICENSE)
