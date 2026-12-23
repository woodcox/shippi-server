# Dev containers on the Pi: the Dev Container CLI, not DevPod

**Date:** 2026-11-29
**Scope:** `woodcox/shippi-server` — a new `install/devcontainers.sh` module, its call site in `install.sh`, the `PATH` entry in `config/shell/envs`, and `test/devcontainers-test.sh`. Measured on the Pi itself (Raspberry Pi 5, aarch64, Debian 12 bookworm, Docker 29.10.1).
**Question:** the board note asked for `containers.dev` and `devpod.sh` to be researched, a decision made on the best approach, and the result installed by the shippi-server installer.
**Method:** read the upstream installer and CLI sources, queried the npm registry and the GitHub API for release dates and asset support, installed the CLI through the new shippi module on this box, then built and ran a real `devcontainer.json` in it. Sources were checked on 2026-11-29; every version and date below came from the registry or the API, not from prose.

---

## Executive summary

- **Recommendation: install the Dev Container CLI (`@devcontainers/cli`), not DevPod.** The CLI is the reference implementation of the containers.dev specification, it is what DevPod and Codespaces call underneath, it runs on arm64 Linux with a bundled Node.js runtime, and on this box it built and started a real container without touching the host.
- **DevPod is not a viable dependency in 2026.** Upstream `loft-sh/devpod` has had no stable release since **v0.6.15 on 2025-03-10** and no commit since **2025-11-14**; the repository is neither archived nor marked deprecated, so nothing warns you. The community fork `skevetter/devpod` is alive (**v0.26.3, 2026-10-02**) and its author has moved on to a successor, **Devsy (v1.27.1, 2026-11-16)**.
- **What DevPod buys you is the part this box does not need.** Its value is a provider abstraction — Kubernetes, SSH hosts, AWS/Azure/GCP VMs — and a desktop app. Shippi is one Pi with Docker on it; the CLI's `devcontainer up` is the whole requirement.
- **Shipped:** optional module `install/devcontainers.sh` (prompts, idempotent, version-pinned, never downgrades, degrades to "skip" with no tty), wired into `install.sh` after Docker, on `PATH` via `config/shell/envs`, covered by `test/devcontainers-test.sh` (**76 checks, all passing**).

---

## 1. What the two things actually are

**containers.dev** is a specification, not a program: a `devcontainer.json` in a repo that describes a development environment — base image, features, mounts, forwarded ports, lifecycle commands. The **Dev Container CLI** (`devcontainers/cli`) is the reference implementation: it reads that file and creates a Docker container that mounts the workspace, runs `postCreateCommand`, and can `exec` into it. VS Code's Dev Containers extension and GitHub Codespaces use the same file, so a repo stays portable.

**DevPod** is a client that wraps that workflow with *providers*: local Docker, Kubernetes, any SSH-reachable machine, or a cloud VM. It adds a desktop app, workspace lifecycle (start/stop/delete), and IDE auto-connect. It does not replace the devcontainer spec; it orchestrates it on backends.

For "keep my system clean while I work on a project", the requirement is the first: a container that holds the toolchain, with the workspace mounted in and nothing installed on the host.

## 2. The maintenance picture (the deciding factor)

| Project | Latest stable | Date | Notes |
|---|---|---|---|
| `devcontainers/cli` (npm `@devcontainers/cli`) | **0.91.0** | current on 2026-11-29 | Reference implementation; spec changes land here first |
| `loft-sh/devpod` | v0.6.15 | 2025-03-10 | Last commit to `main`: 2025-11-14. Not archived, no deprecation notice |
| `skevetter/devpod` (fork) | v0.26.3 | 2026-10-02 | Maintained fork; author's focus is now Devsy |
| `devsy-org/devsy` | v1.27.1 | 2026-11-16 | Successor to the fork, young and moving fast |
| `coder/coder` | v2.38.11 | 2026-11-25 | Self-hosted platform for teams; a server, not a single-box tool |

Two facts worth stating plainly, because they are easy to miss:

- `loft-sh/devpod` looks maintained — the repo is open, the README carries no banner — but the release history stopped 20 months ago and the code 12 months ago. Adopting it means adopting a frozen artifact that no longer tracks the spec, IDE releases, or provider APIs.
- The Dev Container CLI publishes **no GitHub releases** (`/releases/latest` is a 404); its versions exist on npm and its git tags. Any installer must therefore resolve the version from `registry.npmjs.org` and download the installer from the matching tag, which is exactly what `install/devcontainers.sh` does.

## 3. What was verified on this box, not assumed

1. `npm view @devcontainers/cli version` → `0.91.0`.
2. Upstream installer (`scripts/install.sh` at tag `v0.91.0`, HTTP 200) declares support for `linux` and `darwin` on `x64` and `arm64`, refuses 32-bit ARM, and installs a bundled Node.js (`--node-version 20`, resolved to 20.20.2 here) plus the CLI tarball from the npm registry into `~/.devcontainers`. No pre-existing Node.js is required — `devcontainer --version` reports `0.91.0` on a box whose only Node is mise-managed.
3. A real run: `devcontainer up --workspace-folder .` on a two-line `devcontainer.json` (`"image": "alpine:3.20"`, one `postCreateCommand`) pulled the arm64 image, started the container, ran the lifecycle command (`{"outcome":"success", ...}`), and `devcontainer exec` returned the file it wrote inside the container. The host gained one image and one container; removing the container left nothing behind.
4. Second run of the module answered `✓ devcontainer 0.91.0 already up to date` without prompting or downloading — the installer is safe to re-run.

## 4. What was built

`install/devcontainers.sh`:

- **Offered, not forced** — `gum confirm`, like Fresh, tuiboard and hunk. A box that declines gets nothing.
- **Version-pinned** — resolves the latest version from the npm registry, downloads the upstream installer *at that tag*, and passes `--version` and `--prefix` explicitly, so the install cannot drift from the version it checked.
- **Idempotent, and one-way** — compares the managed binary's `--version` with the registry's latest; skips when equal, updates when older, and **skips when newer** (a pinned build or a dist-tag rollback must not be silently downgraded). The probe is `~/.devcontainers/bin/devcontainer` rather than `command -v`, so an unrelated global npm install is never mistaken for this one.
- **Fails soft, loudly** — an unreachable registry, a failed download, a failed installer or a binary that reports no version all print a reason to stderr and leave the rest of the Shippi run alone. It never installs an unpinned version.
- **No tty, no prompt** — with `/dev/tty` unavailable (piped install) the install step is skipped with a reason instead of a raw bash error; an *update* still proceeds, because it needs no answer, and neither does an update need `gum` at all.

Wiring: `install.sh` sources the module and calls `install_optional_devcontainer_cli` after `install_docker`/`configure_docker_access`/`configure_memory_cgroup` (it drives the daemon, so the group membership must exist first); `config/shell/envs` puts `~/.devcontainers/bin` on `PATH`.

Tests (`test/devcontainers-test.sh`, 76 checks): the whole flow with faked `curl`/`sh`/`gum`/`docker` — install, up-to-date skip, update-without-prompt, downgrade refusal, registry-unreachable in both states, declined prompt, missing gum (with and without an update to do), missing docker, installer failure, failed download, silent installer, no-tty in both states, a HOME containing a space, the policy helper, and the wiring.

## 5. Costs and open risks

- **Docker socket is root-equivalent.** A dev container is not a sandbox. The isolation bought here is *host cleanliness* — no Node, no compilers, no Python packages in `$HOME` — not security from untrusted code.
- **arm64 images.** Every image in the devcontainer must publish an `arm64` manifest; `mcr.microsoft.com/devcontainers/*` and `alpine`/`debian` do. An x86-only image will fail to run rather than silently emulate.
- **Features pull at build time.** Dev Container Features and `postCreateCommand` need the network on first build; the resulting image is cached afterwards, so re-`up` is fast.
- **Bundled Node.** The CLI carries its own Node 20; it is not the mise-managed Node, and upgrading one does not touch the other. That is the price of not adding a runtime dependency to the installer. Node 20 reaches end of life in April 2026, so this depends on upstream moving its default — the module does not pin `--node-version`, because a major version this repo cannot test is a worse bet than the one upstream ships and tests.
- **The installer script is fetched from a git tag, not verified.** `raw.githubusercontent.com/devcontainers/cli/v0.91.0/scripts/install.sh` is first-party and the version is pinned, but git tags are mutable and there is no checksum in the repo to verify against. The alternative — vendoring the 584-line script — would rot faster than the risk is worth. Shippi already trusts `bun.sh/install` and `mise.run` the same way.
- **DevPod could still be adopted later** without redoing this work: it consumes the same `devcontainer.json`, so the files a project commits stay valid either way. If remote/cloud providers ever matter, evaluate Devsy then — not today, on a single Pi.

## 6. Decision

Install the Dev Container CLI via shippi-server. Do not add DevPod: its upstream is unmaintained, its successor is six weeks old, and its distinguishing feature — provider abstraction — has no consumer here.
