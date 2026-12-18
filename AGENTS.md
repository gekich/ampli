# Notes for coding agents and contributors

What the code needs you to know before changing it. What the app does for its users is in
[README.md](README.md).

## What this is

Ampli is a macOS menu-bar app that shows the battery charge of Logitech devices without
Logitech's software (Options+ / G HUB). Devices are discovered, not configured. The menu bar
shows the most discharged device (its SF Symbol and charge); the menu lists every device seen
since launch (one that disappears stays as "not connected"), with a Refresh row that keeps
the menu open and shows how long ago the readings were taken.

The code is meant to stay concise and lightweight: write the least code that does the job
well, and keep the app itself light to run.

## Build and install

```sh
./build.sh       # universal (arm64 + x86_64) release build, assembled and ad-hoc signed as .build/Ampli.app
./install.sh     # build.sh, then replace /Applications/Ampli.app and launch it
./make-icon.sh   # only to change the icon: redraws Ampli.icns (committed)
```

SwiftPM only, no Xcode project; `swift build` alone is enough to see whether it compiles.
`Package.swift` sets Swift 5 language mode on a Swift 6 toolchain: don't switch it as a side
effect of another change. The app bundle is assembled under `.build/`, not in the repo root,
so Spotlight does not list a second copy of the app.

There are no automated tests. A change is checked by hand with `./install.sh`: the menu
must list every connected device with its charge, and a device turned off must change to
"not connected" after Refresh. Test HID access from the installed app, not from a terminal
(see Input Monitoring below).

Ad-hoc signing is enough: the app needs no macOS permission (see below), so there is no
signing identity to keep stable. Bundle identifier: `io.github.gekich.Ampli`.

## How devices are found and read

All code is in `Sources/Ampli/main.swift`.

| Connection | Method |
|---|---|
| Bluetooth | `system_profiler SPBluetoothDataType -json`: every connected device with `device_vendorID` `0x046D` and a `device_batteryLevelMain`; kind from `device_minorType` |
| USB receiver (Unifying, Bolt, LIGHTSPEED) | every HID device with primary usage page `0xFF00` and a `0xFF00`/`0x02` (long HID++) collection; device indexes 1–6 asked over HID++ 2.0: root `getFeature` for Unified Battery `0x1004` (else Battery Status `0x1000`) and Device Name & Type `0x0005` |
| Centurion headsets | by USB product ID (`centurionHeadsets`, with each model's frame prefix: `51` or `50 23`), HID device with a `0xFFA0` collection. 64-byte frames `<prefix> <length> <flags> <payload>`; Root `getFeature` finds the dongle's bridge `0x0003`, then, through the bridge, the headset's battery `0x0104` (function 0 -> `[percent, ?, state]`, state 1 or 2 = charging) |
| Voltage headsets | by USB product ID (`voltageHeadsets`): HID++ 2.0 long report to device index `0xFF` with each model's fixed feature index and function; reply `[11 ff <index> <function> <mV hi> <mV lo> <state>]` (state 3 = charging), turned into percent linearly on the model's discharge curve |

A device on a receiver works without being listed anywhere; headsets are listed by product
ID, because their dongles are not receivers and their protocol is per model.

The headset protocols, product IDs, feature indexes and discharge curves are unofficial,
taken from HeadsetControl (`github.com/Sapd/HeadsetControl`, `lib/devices/logitech_*.hpp`,
`lib/devices/protocols/logitech_centurion_protocol.hpp`, `logitech_calibrations.hpp`),
which verified them on the headsets. HeadsetControl is GPL-3.0 and Ampli is MIT: take
protocol facts from it, never its code. Centurion feature lookup and the exact frame
length were verified on a Centurion headset with a bridge (HeadsetControl itself sends the
PRO X 2 LIGHTSPEED a fixed 0x41 length and falls back to fixed indexes, bridge 3 and battery 4, on firmware
where the lookup fails); the voltage headsets are untested in Ampli.

When a Centurion headset is off its dongle stays connected, and the bridge rejects a
request at once (`ff <bridge> <function> 0b`); HeadsetControl also handles a bridge that
acknowledges and then sends nothing, which ends in a timeout. Battery
Status `0x1000` has been read only from a Bluetooth keyboard's own HID++ collection (by a
process that has Input Monitoring), not yet through a receiver.

Non-obvious facts, verified on the real devices:

- On macOS a device's vendor-defined HID collections are not separate `IOHIDDevice`s: the
  receiver's HID++ collection is part of the device whose *primary* usage page is `0xFF00`,
  and the headset's `0xFFA0` collection is inside its only device (primary page `0x000C`).
  So a receiver is matched by primary page `0xFF00` (IOHIDManager's `DeviceUsagePage` /
  `DeviceUsage` keys then match any of the device's usage pairs), a headset by product ID.
  `HIDDevice.all` never opens a device whose primary page is Generic Desktop (keyboard,
  mouse): that would need Input Monitoring.
- Opening these vendor collections needs no Input Monitoring permission; opening the
  keyboard/mouse collections would. A Bluetooth device's HID++ collection (`0xFF43`) is
  part of its keyboard or mouse HID device, so without that permission `IOHIDDeviceOpen`
  fails with `kIOReturnNotPermitted`: Bluetooth devices are read via `system_profiler`.
  (A terminal that has Input Monitoring hides this: test HID access from an app bundle.)
- A receiver answers for an empty slot, and for a paired device that is off, at once with a
  HID++ 1.0 error (`10 <index> 8f … 08`), so asking all six indexes costs milliseconds.
- Every request gets the next software ID (1–15). A mouse that was asleep answered a
  getFeature after the 1 s wait had ended; that late reply was taken for the answer to the
  next getFeature (the two differ only in software ID), and a capabilities reply was read
  as "15%, charging". HID++ requests through a receiver now also wait 3 s.
- A device that doesn't answer within the wait (1 s; 3 s through a receiver) counts as absent. HID++ errors (`0xFF`, or `0x8F`
  from the receiver, in the feature-index byte) are matched too, so they end the wait at once.
- HID reads spin the run loop of the thread that calls them, so `refresh()` runs them on a
  detached thread.

## Batteries widget

macOS's Batteries widget lists the system's accessory power sources (`pmset -g accps`):
Bluetooth devices whose charge macOS reads itself appear there without Ampli. Any process
can add its own with `IOPSCreatePowerSource` / `IOPSSetPowerSourceDetails` /
`IOPSReleasePowerSource`: exported by IOKit but not in its public headers (declared in
`main.swift` with `@_silgen_name`), needing no entitlement or permission. A source stays
until it is released or its process exits. Ampli's sources are typed `"Accessory Source"`.
The widget's icon comes from `"Accessory Category"`: `Keyboard`, `Mouse` and `Headset`
draw a keyboard, a mouse and headphones; `Headphones`, any other value or none draw a plug.
(A Bluetooth keyboard that macOS lists itself is drawn with a mouse.)
Ampli adds only the devices it reads on a receiver or a headset dongle, so a Bluetooth
device is not listed twice, and updates them on each refresh (every 5 minutes, or when the
menu opens). The switch is stored in `UserDefaults` (`showInBatteriesWidget`).

## Menu quirks (AppKit)

- Menu items are only added (a device row when a device is first seen) and retitled, never
  rebuilt. Rebuilding the items of an open menu left empty space under Quit.
- Device rows have a do-nothing action: an item without an action is drawn greyed out.
- Refresh is a view-based item (`RefreshRow`): a plain item always closes the menu.
  View-based items get no key equivalent and draw their own highlight.
- Launch at Login is `SMAppService.mainApp`, off until the user turns it on. Its row
  (`SwitchRow`) is view-based, so toggling keeps the menu open, and its state is re-read in
  `menuWillOpen`, since it can be switched off in System Settings. The switch is drawn by
  hand: an `NSSwitch` draws "on" in the accent colour only in the key window, and a menu's
  window isn't key until clicked (making it key from code didn't help), so "on" showed grey.
  While it is on, `open` of a just-replaced app sometimes fails with -600 for a moment, so
  `install.sh` retries.
- The 1-second timer that updates "Ns ago" is added in `.common` run-loop modes; a
  default-mode timer is paused while the menu is open.

## Things that must change together

- The bundle identifier `io.github.gekich.Ampli` is in `Info.plist`. macOS keys the Launch
  at Login registration by it, so changing it turns Launch at Login off for every user.
- The GitHub URL `github.com/gekich/ampli` is in the About panel (`showAbout`) and the
  README badges.
- A new, removed or renamed file goes into the "Project structure" list in `README.md`.
- A supported headset added to `centurionHeadsets` or `voltageHeadsets` also goes into the
  "Supported devices" table in `README.md`.

## Commits and releases

- Commit subject in the imperative, describing the user-visible effect. The body explains
  why and any non-obvious behaviour.
- Releases are cut by pushing a `vX.Y.Z` tag (semver, still `0.x`). The CI workflow
  `.github/workflows/build.yml` writes the version from the tag into `Info.plist` (the run
  number becomes the build number), runs `build.sh`, and publishes a GitHub release with
  the zipped app; the About panel shows that version. Keep `CFBundleShortVersionString` in
  `Info.plist` at the latest released version.
