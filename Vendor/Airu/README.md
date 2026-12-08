# Airu export engine

Vendored from the local Airu app, commit `fa208d9c192fdc730bf85876333f4f90459a5967`. AiruCore and the bundled
encoders are reused without changing their compression or quality verification
algorithms. AiruCore is MIT licensed; see LICENSE. Encoder dependency notices
are in Encoders/licenses.

The bundled tools currently require Apple Silicon and macOS 27. Compositor's
other export commands remain available on earlier supported systems.

To update, replace AiruCore's Sources, Tests and Package.swift and Encoders
from a tested Airu revision together. Do not include SwiftPM build artifacts.
The Xcode build copies and signs the tools with inherited sandbox access.

The copied resize tests accept AIRU_ENCODER_DIR to locate the vendored tools.
Run the image engine regression suites from the repository root:

```sh
AIRU_ENCODER_DIR="$PWD/Vendor/Airu/Encoders" swift test --package-path Vendor/Airu/AiruCore --filter 'EngineTests|ResizeTests'
```

Video and neural-upscaling tests require Airu's separate model/video resources,
which are deliberately not bundled with this still-image export integration.
