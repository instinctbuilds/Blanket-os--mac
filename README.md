# Blanket OS for Mac

The macOS app that runs Blanket OS in a window: one 1024x640 screen, scaled to
fit, with the mouse and keyboard going into the guest, and an Update button that
installs a newer Blanket OS build, when the build is packaged with an update
source. Without one the button is not shown.

This repository holds the window only. Blanket OS itself is a separate system
image of about 6 MB, and it is not in this repository. On first launch the app
asks you to choose that file from disk. The app does not download it.

## What it is

A native AppKit app on Apple's own virtualization framework. No bundled emulator,
no kernel extension, no root, no third-party virtual machine engine, no packages
fetched at build time. The guest runs in memory the app owns, and nothing is
installed into macOS.

It is signed ad-hoc with the `com.apple.security.hypervisor` entitlement, which
is what the virtualization framework requires. That is why macOS may say the
developer cannot be verified on first launch: right-click the app, choose Open,
then Open again.

## Build it

Needs Apple's Command Line Tools. Nothing else.

    ./build-app.sh --out ~/Applications

The workflow in `.github/workflows/macapp.yml` does the same thing on GitHub's
`macos-15` Apple Silicon runner. A push builds the app and keeps the disk image
as a workflow artifact; it publishes nothing. A release is created only when
the workflow is started by hand and asked for one:

    gh workflow run macapp.yml -f publish=true

## Requirements

macOS 13 or later on Apple Silicon. Intel Macs are not supported.

## State

Early. The app has been built and run on a macOS runner; whether the guest boots
on a particular Mac is what the first run on that Mac tells you. Logs go to
`~/Library/Logs/BlanketOS-host.log` and `~/Library/Logs/BlanketOS-guest.log`.

## Licence

The app source in this repository is published as-is for use with Blanket OS.
Blanket OS itself, including its system image, is not part of this repository
and is not licensed by it.
