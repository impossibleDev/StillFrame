# Stillframe

A native macOS studio for shooting cutout and textile stop-motion animation with an iPhone as the camera.

- **Stillframe** (macOS 14+): capture, frame strip, playback, onion skinning, scenes/takes, export.
- **Stillframe Camera** (iOS 17+): companion app giving full manual camera control and full-resolution capture over USB or Wi-Fi.
- Continuity Camera and a mock image-folder camera are also supported.

See [docs/PHASE0_PLAN.md](docs/PHASE0_PLAN.md) for the investigation, architecture and milestones.

## Building

Requires Xcode 27+. The Xcode project is generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (a build-time tool only; the generated project is committed):

```bash
brew install xcodegen
xcodegen generate
open Stillframe.xcodeproj
```
