# SibionicsKit

An independent, MIT-licensed CGM kit for SiBionics sensors. It reads the sensor directly over
Bluetooth Low Energy through LoopKit, with no account and no vendor app involved.

SibionicsKit is **unofficial**. It is not affiliated with, endorsed by or supported by
SiBionics, and it makes no accuracy claim. Readings feed an automated insulin delivery system,
so treat it as experimental software: keep a working alternative available and never act on a
number you have reason to doubt.

## Supported sensors

| Variant | Notes | Hardware validation |
| --- | --- | --- |
| GS1 (EU) | Label printed as GS1 data matrix | Experimental — not yet tested on hardware |
| Hematonix | Hematonix-branded GS1 sensor | Experimental — not yet tested on hardware |
| GS1 (Chinese) | Chinese-market GS1 sensor | Experimental — not yet tested on hardware |
| SiBionics 2 | Requires the 14-character probe code from the QR label | Experimental — not yet tested on hardware |
| GS3 | GS3 sensor family | Experimental — not yet tested on hardware |

A variant without a passed hardware row stays labelled experimental and requires explicit
confirmation during setup. Wear beyond the official sensor lifetime is never advertised or
supported.

## Upgrade notice

If you used SiBionics through a sensor kit bundled with your Loop app before, your existing
sensor is kept across the upgrade: the kit reads the previously persisted manager state and
continues the wear instead of starting over. If that state cannot be read, setup starts fresh
rather than guessing.

## Requirements

- iOS 17.6 or later.
- LoopKit and LoopKitUI built alongside the kit (the kit resolves both frameworks through
  `$(BUILT_PRODUCTS_DIR)`; there is no SwiftPM dependency on LoopKit).

## Development

The protocol, setup and pipeline code lives in `SibionicsCore`, a dependency-free SwiftPM
package that builds on macOS:

```bash
cd SibionicsCore && swift test
```

The iOS targets are generated from `project.yml` with XcodeGen. Use the wrapper script, not
bare `xcodegen`: XcodeGen cannot express the plugin's `.loopplugin` product reference, and the
script fixes it after generation (bare `xcodegen generate` leaves the plugin referenced as a
`.framework`).

```bash
Scripts/generate-project.sh
```

To build and test outside a Loop app, open `SibionicsKit.xcworkspace`. It references this
project and a sibling LoopKit checkout; adjust the workspace if your LoopKit checkout lives
elsewhere.

## License

MIT — see [LICENSE](LICENSE). Provenance, the two-tier licensing of the protocol layer and the
recovered conversion pipeline, and the pending written permission are recorded in
[NOTICE](NOTICE).
