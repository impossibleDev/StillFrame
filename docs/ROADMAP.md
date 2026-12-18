# Stillframe roadmap

Milestones M1–M7 are defined in [PHASE0_PLAN.md](PHASE0_PLAN.md) §7. This file holds features agreed for **after M7**. They are not scheduled yet; do not build them until they are planned.

## Two-view app (requested 2026-12-18)

The finished app has two top-level views:

1. **Scene view** (M1–M7): shoot and refine a single scene/take. It has the camera canvas, frame strip, onion skin and playback.
2. **Sequence editor** (new): arrange several scenes into one film.
   - Drag and drop scenes (a chosen take of each) onto a sequence timeline, and reorder them.
   - **Destructive trimming:** removing frames from a scene's take in the editor really removes them. It follows the project's existing rules: removed frames go to the macOS Trash and can be undone. It is not a non-destructive in/out point.
   - Play the whole sequence across scene boundaries, and export the sequence (builds on M6 export).
   - Further editor features were mentioned but not yet listed. Gather them from the user before planning this milestone.

### Design constraints to respect now (so the editor fits later)

- Scenes and takes keep **stable ids** in `project.json` / `scene.json`, independent of folder names, so a sequence can reference them across renames.
- The project model must allow a future `sequences` list in `project.json`, for example `{ id, name, items: [{ sceneID, takeID }] }`. Unknown keys in project metadata must survive rewrites (the same rule as `take.json`).
- Playback (`PlaybackController`) takes an ordered list of `FrameImageKey`s. A sequence can feed it the concatenated frames of several takes without changes to the engine.
- Destructive trims reuse `TakeStore` operations (`FrameOperation.delete`), so undo, Trash and journaling come for free.
- The app's window structure should leave room for a view switcher (Scene / Sequence) in the toolbar.
