<p align="center">
  <img src="docs/icon.png" width="128" alt="Ampli icon">
</p>

<h1 align="center">Ampli</h1>

<p align="center">
  <a href="https://github.com/gekich/ampli/actions/workflows/build.yml"><img src="https://github.com/gekich/ampli/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/gekich/ampli/releases/latest"><img src="https://img.shields.io/github/v/release/gekich/ampli?display_name=tag&sort=semver" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-15%2B-000?logo=apple" alt="macOS 15+">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <a href="LICENSE"><img src="https://img.shields.io/github/license/gekich/ampli" alt="MIT License"></a>
</p>

<p align="center">
  <img src="docs/screenshot.png" width="273" alt="Ampli menu: a keyboard, a mouse and a headset with their charge, Refresh, Launch at Login, Show in Batteries Widget, About and Quit">
  <img src="docs/widget.png" width="222" alt="macOS Batteries widget listing the Mac, the headset and the mouse from Ampli, and the Bluetooth keyboard">
</p>

A lightweight macOS menu-bar app that shows the battery charge of your Logitech mice,
keyboards and headsets, without Logitech's own software.

## Why

Logitech's apps (Logi Options+, G HUB) can show battery levels, but only while they run:
background services, an updater and a full device-configuration suite stay resident,
whether or not you use any of their settings. If all you want to know is which device
needs charging, that is a lot of software to keep running for one number.

Ampli does only that one thing. It reads the charge straight from the devices, needs no
macOS permission, never touches the network, and stays out of the way:

| | Approximate |
|---|---|
| Memory (Activity Monitor's "Memory" column) | about 20 MB |
| CPU while idle | ~0% |
| App size | under 1 MB, native on Apple Silicon and Intel |

Readings are taken every 5 minutes and whenever the menu opens. A refresh usually takes a
fraction of a second; a headset that is off adds up to a second while Ampli waits for it.

## What it shows

The menu bar shows the device to charge next: the symbol and charge of the most discharged
device, with a bolt while it charges. The menu lists:

- every device, by the name it reports, with its charge; a device that was seen since
  Ampli started but is now off or out of range stays listed as "not connected";
- **Refresh**, which reads the devices again without closing the menu, and how long ago
  the last reading was taken;
- **Launch at Login**, off until you turn it on;
- **Show in Batteries Widget**, off until you turn it on: adds the devices on a receiver
  and the headsets to macOS's Batteries widget (Bluetooth devices are there already),
  with the charge of the last reading; they leave the widget when Ampli quits;
- **About Ampli** and **Quit**.

## Supported devices

Devices are found automatically; there is nothing to configure.

| Connection | Devices | How the charge is read |
|---|---|---|
| USB receiver: Unifying, Bolt, LIGHTSPEED | any paired device that reports its battery over Logitech's HID++ 2.0 protocol (most current mice and keyboards) | HID++ features `0x1004` Unified Battery or `0x1000` Battery Status, through the receiver |
| Bluetooth | Logitech devices whose charge macOS itself tracks | from macOS (`system_profiler SPBluetoothDataType`); charge only, no charging bolt |
| Headset dongle, Centurion protocol | PRO X 2 LIGHTSPEED, PRO X 3 LIGHTSPEED, G522 LIGHTSPEED, ASTRO A20 X | the headset reports its charge; each model's product ID is listed in `centurionHeadsets` |
| Headset dongle, HID++ voltage | G533, G535, G633, G635, G933, G935, G733, G PRO, G PRO X and some G PRO X 2 variants | the headset reports its battery voltage, turned into a charge by the model's discharge curve; listed in `voltageHeadsets` |

Headsets come with their own dongles, which are not receivers, so each model is listed by
its USB product ID. Their protocols, product IDs and discharge curves come from
[HeadsetControl](https://github.com/Sapd/HeadsetControl), which verified them on the
headsets; most have not been tried with Ampli yet, so reports are welcome.

## Install

Requires macOS 15 or later, on Apple Silicon or Intel.

Download `Ampli-<version>.zip` from the [latest release](https://github.com/gekich/ampli/releases/latest),
unzip it and move `Ampli.app` to `/Applications`.

Release builds are signed ad-hoc and not notarized, so macOS blocks the first launch
("Apple could not verify…"). Either open **System Settings → Privacy & Security** and click
**Open Anyway** next to the Ampli message, or clear the download quarantine flag:

```sh
xattr -dr com.apple.quarantine /Applications/Ampli.app
```

Ampli asks for no permissions, so updating it needs nothing more than replacing the app.

## Build from source

Needs Xcode 16 or later (the universal build uses its build system; the Command Line Tools
alone may not build both architectures).

```sh
./build.sh     # universal release build, assembled as .build/Ampli.app
./install.sh   # build, replace /Applications/Ampli.app and launch it
```

## How it works

Everything is in `Sources/Ampli/main.swift`. Only vendor-defined HID collections are
opened (a receiver's HID++ interface, the headset's vendor interface), never keyboard or
mouse input, which is why no permission prompt appears. That is also why Bluetooth
devices are read through macOS: their HID++ interface is part of the keyboard or mouse
device and would need the Input Monitoring permission.

## Project structure

```
Sources/Ampli/main.swift      the whole app: device discovery, reading, menu
Package.swift                 SwiftPM package (no Xcode project)
Info.plist, Ampli.icns        app bundle metadata and icon
build.sh                      universal release build, assembled as .build/Ampli.app
install.sh                    build.sh, then install to /Applications and launch
make-icon.sh                  redraws Ampli.icns
docs/                         icon, menu and Batteries widget screenshots shown in this README
.github/workflows/build.yml   CI build; a pushed v* tag publishes a release with the zipped app
AGENTS.md                     rules the code depends on, for coding agents and contributors
```

## License

MIT. Ampli is not affiliated with or endorsed by Logitech; Logitech product names are
used only to say which devices work.
