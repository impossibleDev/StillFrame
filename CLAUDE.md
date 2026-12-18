# Stillframe — working notes for agents

Read docs/PHASE0_PLAN.md first: it holds the verified camera findings, architecture, storage format and milestones (M1–M7). Post-M7 features (the Sequence editor) and the constraints they put on current work are in docs/ROADMAP.md.

## Layout
- `project.yml` → XcodeGen spec; run `xcodegen generate` after adding/removing files or targets. Commit the generated `Stillframe.xcodeproj`.
- `Apps/Stillframe-macOS/` macOS app (SwiftUI + AppKit), deployment target macOS 14.
- `Apps/StillframeCamera-iOS/` companion app, deployment target iOS 17.
- `Packages/StillframeKit/` one local Swift package, one library target per module:
  `StillframeCore`, `CameraKit`, `LinkProtocol`, `LinkTransport`, `ProjectStore`, `FrameCache`, `Playback`, `Compositing`, `Export`.
  `LinkProtocol` is shared by both apps and must stay platform-neutral.

## Rules
- No third-party runtime dependencies. Apple frameworks only.
- Never use APIs newer than macOS 14 / iOS 17 without `#available` gating.
- Files on disk are the source of truth; metadata is a rebuildable JSON index. All writes atomic (temp + rename).
- Delete = move to Trash. Retake = old file to `.history/`. Duplicate = independent copy.
- Shortcuts go through SwiftUI `.commands`; never override standard macOS shortcuts (⌘W, ⌘Q, ⌘Z…).
- Every camera feature is gated by `CameraCapabilities`; never assume an API works without a runtime check.
- Tests: `swift test --package-path Packages/StillframeKit` for package logic; `xcodebuild` for app targets.
