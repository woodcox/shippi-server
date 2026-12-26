# Shippi-server

An opinionated bare metal setup for debian based systems like Raspberry Pi OS Lite and Ubuntu. This has only been tested on a Raspberry Pi 5 with 8GB ram and SSD storage.

## Requirements

- Base Raspberry Pi OS Lite, Debian or Ubuntu server installation
  - Tested on Raspberry Pi OS Lite (Debian 12 - bookworm).
  - Untested Ubuntu 24.04 (noble) or newer.
  - Ubuntu 22.10 through 23.10 are not supported. On these releases,
    `ssh.socket` uses a fixed `ListenStream=22`, so a `Port` change in
    `sshd_config` is ignored. `shippi-harden` would report a port move that
    did not happen.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/woodcox/shippi-server/main/install.sh | bash

```

## What it sets up

- **Shell**: Bash with starship prompt, fzf, eza, zoxide
- **Files**: [Yazi](https://github.com/sxyazi/yazi) as the interactive file manager
- **Editor**: [MS Edit](https://github.com/microsoft/edit) installed from official GitHub release binaries as `~/.local/bin/msedit`, the default `$EDITOR`
- **Optional editor**: [Fresh](https://getfresh.dev) (`~/.local/bin/fresh`)
- **Dev tools**: bun, docker, git, github-cli, lazygit, lazydocker, mise, herdr, btop, jq and kitty-terminfo
- **Optional AI tools**: opencode, claude-code, hermes-agent and [opencode-quota](https://github.com/slkiser/opencode-quota) for OpenCode Go usage limits
- **Optional productivity/network tools**: [tuiboard](https://tuiboard.nazzareno.xyz/), a terminal kanban on plain markdown, [hunk](https://hunk.dev/), a terminal diff viewer (both installed with Bun), and [tailcat](https://github.com/tailscale/tailcat), netcat over Tailscale's data plane
- **Networking**: SSH, tailscale
- **Git**: Interactive config for user name/email, helpful aliases
- **Browser**: w3m is a simple text-based broswer

## Interactive prompts

During installation you'll be asked for:

- Git user name
- Git email address

And you'll be offered to setup:

- GitHub
- Root level user permissions for Docker
- SSH public keys
- Tailscale
- Optional editor (Fresh)
- Optional AI assistants (opencode, claude-code and hermes-agent)
- Optional opencode-quota (OpenCode usage limits, offered when opencode is installed)
- Optional tuiboard (terminal kanban on markdown)
- Optional hunk (terminal diff viewer)
- Optional tailcat (netcat over Tailscale's data plane)


> Warning - Before you install Docker, make sure you consider the security implications and firewall incompatibilities of ufw on https://docs.docker.com/engine/install/debian/#firewall-limitations

> Security note: the installer adds the user to the `docker` group which grants root-level privileges to the user. For details on how this impacts security in your system, see [Docker Daemon Attack Surface](https://docs.docker.com/engine/security/#docker-daemon-attack-surface). If you decline, use `sudo docker ...`.

## Commands
See `shippi-help` for the command list and Herdr key bindings, and the
[Herdr docs](https://herdr.dev/docs/) for the full manual.

Shippi-server provides:

 - `shippi-setup`: Git name and email and github cli
 - `shippi-refresh`: Reinstall Shippi with initial configs
 - `shippi-ssh`: Add SSH key for remote access
 - `shippi-harden`: One-time security hardening — run `shippi-harden`; it asks for sudo once. Use `--dry-run` first to see the plan. See the security hardening section for further details
 - `shippi-backup`: Back up home, Docker images and git repos to a drive

 - [opencode](https://opencode.ai/): alias `oc`
 - Claude: alias `cc=printf "\033[2J\033[3J\033[H" && claude --permission-mode bypassPermissions`
 - Hermes-agent: alias `ha=hermes`
 - Docker: alias `d`
 - Lazydocker: alias `lzd`
 - Herdr: alias `h=herdr --session Work`
      - `ic=hdl oc`
      - `ix=hdl ha`
      - `icx=hdl oc ha`
      - layouts: `hdl`, `hdlm`, `hds`, `hsl`
      - config: `~/.config/herdr/config.toml`
 - Github: alias `gh`
 - Git alias:   
      - `g=git`
      - `gcm=git commit -m`
      - `gcam=git commit -a -m`
 - [Fzf](https://junegunn.github.io/fzf/): alias `ff`
 - [Zoxide](https://github.com/ajeetdsouza/zoxide): alias `cd`
 - [Eza](https://eza.rocks/) alias:
      - `ls`
      - `lt` for listing of two-deep levels of nesting
      - `lsa` for listing including hidden files
      - `lta` for a nested listing with hidden files
 - MS Edit: alias `ed`
 - [Btop](https://github.com/aristocratos/btop)
 - [Yazi](https://github.com/sxyazi/yazi) file manager alias: `y` opens it and changes
   the shell to the last directory on exit (`Q` quits without changing)
 - [tldr](https://tldr.sh/)
 - [tuiboard](https://tuiboard.nazzareno.xyz/): alias `tb`
 - [hunk](https://hunk.dev/): review diffs with `hunk diff`
 - [tailcat](https://github.com/tailscale/tailcat): `tailcat` prints a listening address; `tailcat <addr>` connects; `tailcat serve 8080` forwards a port

## Opencode-quota

`opencode-quota` is offered by the installer when opencode is present. It reports the
quota OpenCode saved last, so it works with opencode closed and never asks a provider.

```bash
opencode-quota show                             # Go plan: 5h / Weekly / Monthly bars
opencode-quota show --provider opencode-go      # only the Opencode Go plan
opencode-quota show --json                      # the same cached data as JSON
opencode-quota show --json --threshold 5        # exit 1 when comparable quota < 5%
```

`--threshold` exit codes: `0` complete and above the threshold, `1` a comparable
percentage is below it or the command failed, `2` results were incomplete or no
comparable percentage existed.

Without the global install, `bunx --bun @slkiser/opencode-quota@latest show` does the same and
also works while opencode is closed. In opencode `/quota` and the `/tokens_*` commands open the sidebar panel; the CLI above works without it, but reports whatever the cache last held. See [opencode-quota docs](https://github.com/slkiser/opencode-quota/blob/main/docs/readme/external-integration.md) for further info.

## Backups

`shippi-backup` mirrors `$HOME`, saves every tagged Docker image plus container
and volume metadata, bundles every git repo under `$HOME`, and writes a small
system manifest to an external drive. It never needs sudo.

```bash
shippi-backup                                  # pick a mounted drive
shippi-backup --dest /media/user/USB           # or name the drive directly
shippi-backup --list                           # show candidate drives

shippi-backup --dest /mnt/big --prune 3        # keep the 3 newest snapshots
shippi-backup --verify /mnt/big/shippi-backup/<host>/<snapshot>
```

The first run copies everything, so it takes a while and needs roughly as much
free space as `$HOME` uses. Later runs into the same drive are hardlinked
deltas: unchanged files share their blocks with the previous snapshot, so each
new snapshot only costs space for what changed. `--prune N` keeps the N newest
snapshots (`0`, the default, deletes nothing), and `--verify` re-checks the
saved checksums and git bundles. See
`docs/research/2026-12-01-shippi-backup.md` for what is and is not covered and
for a restore runbook.

## Security hardening

After installing you can run `shippi-harden` which applies the following hardening: 
sshd hardening, ufw with only the ports you actually run exposed, fail2ban, automatic
security updates, AppArmor, kernel and network sysctls, password quality
checks, and service minimisation (it offers to disable things a headless server
does not need, such as cups, Bluetooth and triggerhappy).

Passwords do not expire on a timer. Forced rotation mostly produces predictable
increments, and on a headless key-only box an expired password can lock out the
next login; set a maximum yourself with `chage -M <days> <user>` if your policy
requires one. Password changes are checked by `pam_pwquality` (enabled through
`pam-auth-update`) instead: 15 characters minimum, at least three character
classes, no username or dictionary matches, and no trivial repeats or sequences,
so a replacement cannot be the old password plus a digit. Undo the PAM profile
with `sudo pam-auth-update --disable pwquality`.
The users task also reads `/etc/sudoers` and `/etc/sudoers.d` and warns — it
never edits those files — when a `NOPASSWD` rule or `!authenticate` makes root
reachable from a shell without a password; if it cannot read them it says the
check was not performed rather than reporting a clean result. It also reports
console autologin from getty or LightDM (`--autologin`, `autologin-user=`),
because a Pi left at a logged-in console hands a shell to anyone with physical
access; it never disables one, since kiosk setups rely on it.
`UMASK` is deliberately left alone: a group-restricted umask saves
nothing on a single-admin box and breaks anything the box writes for others to
read.

Service minimisation only touches units that are installed and asks for every
one it can disable. Units systemd cannot disable (static, indirect, masked) are
skipped, but a running one is reported with the `systemctl stop` command rather
than left running silently. It deliberately never touches avahi (`.local`
discovery), rpcbind (NFS), or the apport/whoopsie crash-report pair.
`ModemManager.service` is in the list but warns first: stopping it can drop a
cellular uplink, including the session you are using. Each disable prints the
exact `systemctl enable --now` command to undo it.

File-integrity monitoring (aide) is opt-in — ask for it by name, since building the baseline reads the whole
filesystem. Add `--report` to save the resulting audit to `~/security-audit/`.
The audit is skipped by default and offered again at the end of a run; `--audit`
runs it directly. It reports failed systemd units, whether a reboot is pending
(with the packages that requested it), and whether the running kernel is the
newest one installed — the three checks that matter most on a headless box
after an update.

The `filesystem & storage` section shows free space for `/`, `/boot` and
`/boot/firmware` (whichever are separate mounts), the kernel versions and
images accumulating in `/boot`, and world-writable files outside homes,
caches, temp dirs, and container layers. A boot filesystem under 100M free or
at 90% used is called out explicitly, because apt may then fail the kernel
step, keep the old kernel, and silently stop receiving kernel security fixes.

Run `shippi-harden` normally. It asks for sudo once and caches the credential
for the privileged steps, so prefixing it with `sudo` is optional. It needs root
to read `/etc/ufw/after.rules` (`0640 root:root`); without it the `DOCKER-USER`
rules are reported as unverified rather than checked.

```bash

shippi-harden                                     # apply the defaults; asks for sudo once
shippi-harden --list                              # available tasks
shippi-harden --dry-run                           # print the plan, change nothing
shippi-harden ssh firewall                        # just these two
shippi-harden --yes                               # recommended defaults, no hardening prompts
shippi-harden --ssh-from 192.168.1.0/24 firewall
./test/shippi-harden-test.sh                      # test suite does not need root access
```

If you would rather do it by hand, please see the three hardening guides below:
  - [chrisapproved.com](https://chrisapproved.com/blog/raspberry-pi-hardening.html) blog post or other similar advice. The repo is on [GitLab](https://gitlab.com/cgoff/raspberry-pi-hardening) but was last updated Aug 2019
  - [Raspberry Pi Security Hardening Complete Guide](https://ohyaan.github.io/tips/raspberry_pi_security_hardening_complete_guide/)
  - [Raspberry Pi hardening tips](https://raspberrytips.com/security-tips-raspberry-pi/)

Some deliberate choices worth knowing before you run it:

- **It will not lock you out.** The sshd block is key-only by default, and that
  default is flagged: before writing it the ssh task looks for a non-root
  account with an `authorized_keys` entry that `ssh-keygen` actually accepts.
  An empty file, a truncated paste or a private key pasted in all look like a
  key to a naive check, and the result is a headless Pi you cannot reach. With
  no usable key it stops and asks — and that question defaults to *no*, so
  `--yes` cannot talk its way past it. **If you genuinely
  log in with an ssh password, run with `--password-ssh`** — that keeps
  `PasswordAuthentication yes` in the block, skips the key-backdoor check
  (passwords staying on is the way back in), and relies on fail2ban and ufw for
  the brute force. It also checks that a non-root account actually has a usable
  password before writing, and asks first (default no) if none does, because
  `PermitRootLogin no` is still in the block. Every config is validated before
  its service restarts, and rolled back if it fails.
- **UseDNS stays on for hostname-restricted keys.** The block normally writes
  `UseDNS no`. If the verified admin key uses a hostname-based `from=`
  restriction, sshd would match it against the IP only and reject the key, so
  the task warns and writes `UseDNS yes` instead. IP/CIDR `from=` rules are not
  affected.
- **SSH is not exposed to the world after a successful run.** The firewall task
  rate-limits SSH from the LAN prefixes on the interface carrying the default
  route, and allows it on `tailscale0`; it removes the blanket `ufw allow`
  and `ufw limit` rules for both `<port>/tcp` and protocol-unspecified
  `<port>` written by earlier versions, and it removes scoped permits left by
  an earlier `--ssh-from`
  choice. If no usable LAN or tailnet permit can be established, the firewall
  task stops before changing the default policy; if a requested source fails,
  it keeps the existing blanket rule and reports the task incomplete. If no LAN
  prefix is detected but Tailscale is available, it closes the blanket rule
  anyway and leaves SSH reachable over `tailscale0` only; new LAN logins will
  be refused, so verify a tailnet session first. It also reports incomplete
  when a stale scoped or blanket rule cannot be removed. `.local` names keep
  working because UFW's stock `before.rules` already permits mDNS on 5353, and
  the LAN rule covers the private IPv4 subnet and the on-link IPv6 prefixes
  avahi advertises. IPv6-only and public-IPv4 LANs are not auto-detected; pass
  `--ssh-from <cidr>` one or more times to replace the detected prefixes.
  Existing sessions stay up, but verify a new login from each allowed source
  before closing the old one.
- **Prompts use `gum`**, reading `/dev/tty` directly, so they still appear when
  the script is iterating over ports or accounts. Without a terminal at all it
  says so and takes the documented default rather than silently guessing.
- **Docker and ufw are reconciled.** Docker writes its own DNAT and ACCEPT
  rules ahead of ufw's, so a published port is reachable from the internet no
  matter what ufw says — `ufw deny 8080` does not stop it. The script installs
  the [`DOCKER-USER` rules from
  chaifeng/ufw-docker](https://github.com/chaifeng/ufw-docker) into
  `/etc/ufw/after.rules`, which closes every published port by default, then
  offers each one by container name. Opening one takes a `ufw route allow`
  rule, which matches on the **container** port, not the host port. The
  block is appended to the file rather than prepended, because ufw restores
  `after.rules` as a single ruleset and a `COMMIT` in the middle would leave
  ufw's own rules outside any table. `after6.rules` gets the same treatment
  when ufw has IPv6 enabled, so the bypass is not just closed on one family.
  The rules are written inline rather than by installing the upstream script — it is a
  handful of static iptables lines, and fetching and running a third-party
  script as root on every hardened box is a supply-chain risk. The upstream
  block markers are used verbatim, so `ufw-docker check` and `ufw-docker
  uninstall` still recognise it if you install the real tool later.
  See [this write-up](https://blog.jarrousse.org/2023/03/18/how-to-use-ufw-firewall-with-docker-containers/)
  for the background.
- **Automatic updates reach the kernel too.** `Allowed-Origins` normally gets
  `debian:bookworm-security` and nothing else, but on a Pi the kernel, the
  bootloader and the EEPROM are not Debian packages — they come from
  `archive.raspberrypi.com`, which publishes no `-security` suite at all, only
  `bookworm` main. Omitting it means `linux-image-*`, `rpi-eeprom` and
  `raspi-firmware` never get a patch, unattended-upgrades stays green, and
  nothing anywhere says so. So the archive is added when it is configured, with
  its Origin and Suite read out of apt rather than hardcoded — a wrong value
  produces a config that looks right and matches nothing. Docker, tailscale,
  github-cli, charm and gierens are deliberately **not** added; auto-upgrading
  those unattended is how a working stack dies at 3am, and they are not where
  this box's kernel-level exposure lives. Anything `apt upgrade` defers because
  it needs a new dependency is named out loud, because that class of hold is
  silent by nature. The audit also flags a kernel image
  in `/boot` that no package owns — the signature of `rpi-update`, which
  installs a kernel outside
  apt's management so it quietly stops receiving patches. That check is scoped
  to kernel images: a Pi's `initrd.img-*`, `cmdline.txt` and `overlays` are
  untracked by design, and a check that fires on every machine is one nobody
  reads. The audit also reports `/var/run/reboot-required` and the packages
  that set it, because a package-owned `/boot` with zero pending updates still
  looks clean while a just-installed kernel waits for a reboot.
- **`net.ipv4.ip_forward` is left alone** when the Docker service is *running*,
  since the container bridge needs it. If Docker is installed but stopped when
  you run the script, forwarding is turned off; start Docker and re-run if that
  matters. There is a test that fails if this ever regresses.
- **`AllowTcpForwarding` stays on**, because `config/shell/fns/ssh-port-forwarding`
  depends on it. Agent forwarding is a different feature and is off by default:
  `AllowAgentForwarding no` stops a compromised remote host from using every key
  loaded in your local agent. If a workflow genuinely needs `ssh -A` into this
  box, add `--agent-forwarding` to the shippi run. Both values are always written
  into the managed block, so the setting sticks: the block is prepended and sshd
  takes the first value it reads, which is also why a drop-in cannot override it.
- **Wi-Fi and Bluetooth radios are not disabled.** That needs a `sudo nano /boot/config.txt`
  dtoverlay and a reboot, and getting it wrong drops the box off the network you
  are managing it over. The exact lines are printed at the end of a run. The
  service minimisation task can stop `bluetooth.service` and `hciuart.service`,
  but that is not the same as switching the radio off.
