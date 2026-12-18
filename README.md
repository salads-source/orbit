# Orbit

Orbit is a native macOS assistant for tasks you can describe by voice or text. Use it to find a file in an approved folder, read an app window, or work in a Chrome tab while you use another one.

<img src="docs/images/automatic.png" alt="Orbit command bar in Dry run mode with automatic targeting and the offline mock provider" width="646">

**Developer preview · 0.1.16**

Background control depends on the app. Some tasks still need your input, and Spotify playback remains unverified. See [what’s been tested](IMPLEMENTATION_STATUS.md).

## Quick start

You’ll need an Apple Silicon Mac running macOS 14 or later, Xcode with Swift 6, [uv](https://docs.astral.sh/uv/), and Node.js 24 with npm. The first setup downloads Python 3.12, dependencies, and Chromium.

```sh
git clone https://github.com/salads-source/orbit.git
cd orbit
make bootstrap
make demo
make dev
```

`make demo` runs an offline search in an isolated browser using the **Mock** provider. It needs no API key. `make dev` builds and opens `build/Orbit.app`.

## Try it

1. Press **Control–Option–Space** to open the command bar.
2. Leave **Automatic** and **Dry run** selected. Type `Start the offline demo` and press Return to preview the first action.
3. Switch to **Background** and send the same command. Look for **Results for Orbit** in the agent’s activity.

Open **What Orbit sees** to inspect the filtered input. Press **Escape twice** to stop all tasks. For that shortcut to work outside Orbit, enable Input Monitoring.

## Learn more

[Setup and commands](docs/GUIDE.md) · [Chrome](docs/BROWSER.md) · [Voice](docs/VOICE.md) · [Models](docs/GATEWAY.md) · [Privacy](PRIVACY.md) · [Security](SECURITY.md) · [Build and tests](docs/GUIDE.md#build-and-verification)

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY.md)
