# tools

A monorepo of personal tools. Each tool is self-contained under `tools/<tool-name>/`
with its own README, docs, and build setup. Code shared by more than one tool goes in `shared/`.

## Layout

```
tools/                      ← repo root
├── README.md               ← this file: index of tools + conventions
├── docs/
│   └── CONVENTIONS.md      ← repo-wide rules (naming, languages, CI, adding a tool)
├── shared/                 ← code reused by 2+ tools (Swift packages, Python libs)
└── tools/
    └── remote-desktop/     ← iPhone/iPad → Mac remote desktop over Tailscale
```

## Tools

| Tool | Status | Platforms | Description |
|---|---|---|---|
| [remote-desktop](tools/remote-desktop/README.md) | Planning | iOS (incl. iPhone Duo), iPadOS, macOS | Control a MacBook from an iPhone or iPad from anywhere, over Tailscale |

## Adding a tool

See [docs/CONVENTIONS.md](docs/CONVENTIONS.md).
