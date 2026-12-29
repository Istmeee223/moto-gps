# Moto GPS

Free motorcycle GPS for iPhone — a Detecht-style app with curvy route generation, crash detection, and lean angle. No voice guidance, no accounts, no paywall, no API keys.

## Download

Grab the latest `MotoGPS.ipa` from the [Releases page](https://github.com/Istmeee223/moto-gps/releases), or build it yourself (below).

## Install (TrollStore)

The IPA is unsigned, so it installs via [TrollStore](https://github.com/opa334/TrollStore) on a compatible jailbroken/permasigned iPhone (built for iOS 15.0+):

1. Download `MotoGPS.ipa` onto the iPhone (Files app, AirDrop, etc.).
2. Open TrollStore → tap **+** (top right) → **Install IPA File** → pick `MotoGPS.ipa`. (Or in Files: long-press the IPA → Share → TrollStore.)
3. Tap **Install**. "Moto GPS" appears on the home screen.
4. First launch: allow Location and Motion & Fitness.
5. In the Safety tab, set your emergency contact number and test the crash countdown before riding.

## Features

- **Curvy loop generator** — pick a distance (20–200 km), it scouts candidate round-trip loops on the free OSRM router, scores them by bendiness (heading change per km), and keeps the twistiest. Regenerate for a different loop.
- **Tap-to-route** point-to-point routing with alternatives, sorted by bendiness.
- **Follow-the-line ride mode** — distance remaining, off-route warning, no voice.
- **Crash detection** — hard-impact (accelerometer) + violent sudden-stop (GPS) detection while recording, 30-second countdown with a big "I'M OK" button, then an SOS screen with your coordinates, a pre-filled SMS to your emergency contact, and a Call 111 button.
- **Lean angle** — live lean (L/R) from device motion, auto-calibrated at ride start, max lean per ride.
- **Ride recording + stats** — track, distance, duration, avg/max speed, max lean, corner count. Saved rides and routes stored on-device.
- **GPX export** via the share sheet.
- Dark UI, big glove-friendly buttons, heading-up follow, speed in km/h.

## Honest limits

- No voice guidance (by design).
- Routing (OSRM public server) and map tiles (Apple Maps) need a data connection — no offline maps.
- Crash SOS cannot auto-send an SMS: iOS doesn't let any app do that. It shows a pre-filled message you send with one tap.
- Crash detection and lean angle are best-effort sensor heuristics, not safety-certified. Don't rely on them as your only safety net.
- Unsigned IPA: TrollStore (or your own signing) required; not on the App Store.

## Build from source

No Xcode project needed — it's plain Swift compiled with `swiftc`. On a Mac:

```sh
# Run the pure-logic tests
swiftc -O -o /tmp/geotests Sources/Geo.swift Tests/main.swift && /tmp/geotests

# Build the unsigned app
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p Payload/MotoGPS.app
swiftc -O -whole-module-optimization \
  -target arm64-apple-ios15.0 \
  -sdk "$SDK" \
  -parse-as-library \
  -o Payload/MotoGPS.app/MotoGPS \
  Sources/Geo.swift Sources/MotoGPS.swift
cp Info.plist Payload/MotoGPS.app/Info.plist
swift scripts/make-icon.swift Payload/MotoGPS.app/AppIcon60x60@3x.png
zip -r MotoGPS.ipa Payload
```

CI does exactly this on every push to `main` (see `.github/workflows/build-ipa.yml`) and attaches the IPA to the `v1.0` release.

No API keys anywhere: Apple Maps/MapKit is built into iOS, OSRM's public demo server needs no key, and GPS/motion are on-device sensors.
