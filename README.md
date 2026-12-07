# glassLink

Turn a compatible Intel iMac into a second display for your MacBook over a direct cable. glassLink runs on both Macs. Choose **Sends** on the MacBook and **Displays** on the iMac.

### Build for both Macs

Download the source from [Releases](https://github.com/kfpv/glassLink/releases). Set up Xcode and an Apple Development certificate using the [build guide](App/README.md), then run:

```sh
bash App/build.sh
```

Copy `build/glassLink.app` to Applications on both Macs. The build includes the audio installer, Bluetooth helper, and camera extension. For camera sharing with a Personal Team certificate, use OBS Virtual Camera.

On the 2017 27-inch iMac (iMac18,3), **Settings → Bluetooth → Speaker** lets you use the iMac speakers from a paired phone, even while the display is connected. The tested receiver runs macOS Ventura.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY.md)

Apple product names describe compatibility. glassLink is an independent project.
