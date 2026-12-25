# ZFVoice Flutter Client

Flutter client source for Windows and Android.

## Current status

The initial Flutter application shell is in place. It currently provides the app entry point, Material 3 light/dark theme definitions, and a widget smoke test. Account authentication, server discovery, channels, LiveKit media, audio processing, chat, attachments, and screen sharing are not implemented yet.

Android is a client-only platform. Windows will also host the separate Go service-management experience.

## Requirements

- Flutter SDK with Dart 3.5 or newer.
- Windows desktop support enabled when building on Windows.
- Android SDK and an Android toolchain for Android builds.

Platform runner projects still need to be generated and validated with the Flutter SDK. This repository's current build environment does not include Flutter, so no Flutter build is claimed yet.
