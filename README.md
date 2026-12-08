# zig-winrt

Generic **WinRT projection generator + COM primitives** for Zig, built on
[`marlersoft/zigwin32`](https://github.com/marlersoft/zigwin32).

This repository owns the **generator implementations** in `gen/` and the
low-level projection primitives in `src/winrt/`. It owns **zero project
manifests and zero generated artifacts**:

- `whitelist.txt`, `whitelist.facts.txt`, `controls.txt`,
  `controls.facts.txt` and all `generated*.zig` files belong to the consumer
  package (`zig-winui-reactor`).
- Generators are exposed as host-target executables with no built-in paths:
  the consumer supplies inputs/outputs from its own `build.zig`.

WinAppSDK is pinned at **2.6.5.0** (`winappsdk_version` in `build.zig`,
`WINAPPSDK_VERSION` in `src/root.zig`). The consumer package must keep an
identical pin so its WinMD and these bindings agree.

## Layout

Full directory-tree walkthrough and per-file responsibilities: [STRUCTURE.md](STRUCTURE.md).

- `src/winrt/` — `abi`, `hstring`, `activation`, `delegate`, `piid`,
  `async_op`, `collections`, `string_vector`, `extras`
- `src/log.zig` — cross-layer log gating
- `src/root.zig` — public module surface (primitives + aliases + version pin)
- `gen/` — generator implementations; `zigwinui_core.zig` is the facade that
  re-exports the shared IR types for consumer-side UI generators

## Build

```sh
zig build                    # library + generator executables
zig build test --summary all # unit tests
```

Generator exes are installed as `zigwinrt-gen`, `zigwinrt-gen-graph`,
`zigwinrt-gen-whitelist-facts`, `zigwinrt-gen-check`,
`zigwinrt-gen-guid-probe`, `zigwinrt-gen-method-probe`.

## Fact layers are owned by the consumer

This repo deliberately has **no** `whitelist.txt` / `whitelist.facts.txt` /
`controls.txt` / `controls.facts.txt`: they describe *what a particular
application wants projected*, so they live in the consumer repo and are passed
to the generator executables as arguments.

Two generated fact layers exist in the consumer, both committed as **self-seeding
baselines** (generated files, never hand-edited):

- **`whitelist.facts.txt`** — emitted by `zigwinrt-gen-whitelist-facts`. It tags
  every original whitelist row `fact` (auto-derived) or `decision` (human).
  The A-set has three sources: (A1) WinMD graph + the control roster, including
  `extends` ancestors; (A2) **src seeds** — the consumer's `src/**/*.zig` is
  scanned for `gen.<Symbol>` references, stripped of `IID_` / `class_id_` /
  `_Vtbl` / `_iid`, and a short name only re-tags a row when it maps to exactly
  one FullName in the frozen whitelist; (A3) IIDs / signatures / enum members
  come straight from the graph at emit time. A2 does **not** discover new types
  — it only prevents already-listed rows from being demoted when the human
  whitelist is thinned. Row order is frozen from the previous fact file so
  regeneration is byte-identical.
- **`controls.facts.txt`** — emitted by the consumer's `gen-manifest-facts`. Its
  slot assignments are seeded from `controls.txt` **and** the previous fact
  file; a fresh clone without the baseline re-derives slots in metadata order
  and downstream generators fail with `?gen_ctrl. = null`.

See `zig-winui-reactor/docs/generator/15-generators.md` §4.3.1 and §8.1 for the
full mechanism.
