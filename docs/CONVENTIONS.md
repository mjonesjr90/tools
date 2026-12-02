# Repo conventions

## Where things go

- **One folder per tool** at `tools/<kebab-case-name>/`. A tool owns everything it needs: source, docs, scripts, and Xcode projects or Python packaging.
- **Every tool has** a `README.md` (what it is, how to build and run it, status) and a `docs/` folder for design docs.
- **Shared code** moves to `shared/` only when a second tool needs it. Don't extract it early.
  - Swift: `shared/swift/<PackageName>/` as a local Swift package.
  - Python: `shared/python/<package_name>/`.
- **Scripts** that support one tool live in `tools/<name>/scripts/`. Repo-wide scripts live in `scripts/` at the root, which you create when the first one is needed.

## Languages

- Apps: Swift (SwiftUI first, with UIKit or AppKit where SwiftUI falls short).
- Scripts and small utilities: Python 3.

## Swift tool layout

```
tools/<name>/
├── Apps/<AppName>/          ← one Xcode project (or target folder) per app
├── Packages/<Name>Kit/      ← local Swift package with the logic, tested with `swift test`
├── <Name>.xcworkspace       ← ties the apps and packages together
├── docs/
└── scripts/
```

Keep logic in the Swift package and keep the app targets thin. That way most code
builds and tests with `swift test` without a simulator.

## CI (when added)

GitHub Actions with one workflow per tool (`.github/workflows/<tool-name>.yml`), filtered by
`paths: ['tools/<tool-name>/**', 'shared/**']` so a tool only builds when it or the shared code changes.

## Branches and commits

- Branch names: `<tool-name>/<short-description>`, for example `remote-desktop/video-pipeline`.
- Start commit messages with the tool name: `remote-desktop: add QUIC transport`.
