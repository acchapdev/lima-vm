# lima-vm

A [`just`](https://github.com/casey/just) wrapper and set of templates for
[Lima](https://lima-vm.io) Linux VMs on Apple Silicon Macs.

- **Five templates:** Rocky 9, an HPC variant of Rocky 9, Ubuntu 26.04, Arch and Fedora 44. Each comes with dev tools and rootless podman.
- **HPC templates** add Lmod, OpenMPI, Apptainer and a dev toolchain, on a network where VMs can reach each other.
- **One-command clusters:** `just cluster` brings up N nodes with `/etc/hosts` and passwordless ssh between them.
- **Recipes for the whole VM lifecycle:** create, start, stop, delete, rebuild, clone, shell, ssh, copy, IPs, logs, upgrades and more.
- **New-Mac setup:** `just install` installs Lima, its dependencies and the `socket_vmnet` networking.

```console
$ just up rocky9
$ just sh rocky9
$ just cluster rocky9-hpc 3      # node1..node3, ready for MPI / Slurm experiments
```

## Requirements

- macOS on Apple Silicon (VMs use Apple's Virtualization.framework (`vz`) and virtiofs)
- [Homebrew](https://brew.sh)
- Lima 2.x (`minimumLimaVersion: 2.0.0`); `just install` installs it

## Install

```sh
git clone https://github.com/acchapdev/lima-vm.git
cd lima-vm
brew install just         # if you don't have it yet
just install              # lima, jq, yq + socket_vmnet + /etc/sudoers.d/lima (asks for sudo)
just doctor               # verify
```

`just install` runs `just install-network`. That step copies `socket_vmnet` to
`/opt/socket_vmnet`, where Lima requires a root-owned binary, and writes
`/etc/sudoers.d/lima`. Only the HPC templates use it. Run it in a real terminal, because sudo has to prompt for your password.

## Quick start

```sh
just templates                         # list templates
just up rocky9                         # create + start VM "rocky9", check provisioning, print IP
just up rocky9-hpc hpc1 --cpus 8 --memory 16 --disk 100   # custom name / resources
just sh rocky9                         # interactive shell
just sh rocky9 cat /etc/os-release     # run a command
just ssh rocky9                        # plain ssh
just cp ./file rocky9:/tmp/            # copy in (or rocky9:/path . to copy out)
just stop rocky9                       # shut down
just delete rocky9                     # asks for confirmation
```

The VM name defaults to the template name with dots removed (`ubuntu26.04` becomes `ubuntu2604`).
Extra arguments after the name go straight to `limactl create`.

## Templates

| Template      | Distro           | Network            | Extras |
|---------------|------------------|--------------------|--------|
| `rocky9`      | Rocky Linux 9    | vzNAT              | base tools, podman |
| `rocky9-hpc`  | Rocky Linux 9    | shared (socket_vmnet) | + HPC extras |
| `ubuntu26.04` | Ubuntu 26.04 LTS | vzNAT              | base tools, podman |
| `arch`        | Arch Linux       | vzNAT              | base tools, podman |
| `fedora44`    | Fedora 44        | vzNAT              | base tools, podman |

**Base tools:** git, vim, curl, wget, tmux, htop, jq, rsync, make, gcc, unzip,
bash-completion and rootless podman. On Rocky, EPEL and CRB/PowerTools are enabled too.

**HPC extras:** the Development Tools group, Lmod, Python 3 with headers, OpenMPI
(`module load mpi/openmpi-aarch64`), Apptainer, CMake, gfortran, hwloc, numactl and
common `-devel` libraries. `/opt/modulefiles` and `/share/modulefiles` are added to `MODULEPATH`.

**Every VM gets:**
- 4 CPUs, 8 GiB RAM and a 50 GiB disk (override with `--cpus/--memory/--disk`)
- one mount: this repo's `share/` directory, **read-write** at `/share`, for passing files back and forth.
  Your Mac home directory is **not** mounted, so VMs are isolated from it.

### How templates are built

Each template is a short list of `base:` layers:

```yaml
# templates/rocky9-hpc.yaml
base:
- template:_images/rocky-9      # Lima's built-in image list (stays current as Lima updates)
- ./_common/base.yaml           # resources, base packages + podman
- ./_common/hpc.yaml            # HPC extras
- ./_common/net-shared.yaml     # exactly one network file
```

| File | Purpose |
|------|---------|
| `_common/base.yaml` | vz/virtiofs, resources, no host mounts, base-package provisioning (dnf / apt / pacman) |
| `_common/hpc.yaml` | HPC extras (EL 9+ only) |
| `_common/net-vznat.yaml` | vzNAT: reachable from the Mac, no sudo needed |
| `_common/net-shared.yaml` | socket_vmnet `shared`: reachable from the Mac **and from other VMs** |

The `/share` mount isn't in the templates. The justfile adds it when it creates a VM
(`--set '.mounts += ...'`), so the repo can be cloned anywhere. If you run
`limactl create templates/<x>.yaml` directly, the VM won't get `/share`.

Provision scripts run only once per VM; marker files `/var/lib/lima-provisioned-{base,hpc}` guard them.
`just reprovision <vm>` runs them again. `just render <template>` prints the fully merged template.

**To add a template**, copy one of the existing files, change the `_images/...` line
(browse with `just lima-templates <distro>` and `just lima-template <name>`) and pick a network file.

## Networking

| Network | Mac → VM by IP | VM ↔ VM | Needs sudo |
|---------|:---:|:---:|:---:|
| vzNAT (standard templates) | ✅ | ❌ | no |
| `shared` via socket_vmnet (`-hpc` templates) | ✅ | ✅ | via `/etc/sudoers.d/lima` |

`just ip <vm>` prints the address the Mac can reach. `just ip <vm> yes` shows every
interface, and `just ips` lists all running VMs.

## Clusters

The cluster recipes use the `-hpc` templates, because those are on the shared network.

```sh
just cluster                         # node1..node3 from rocky9-hpc
just cluster rocky9-hpc 4 c          # c1..c4
just cluster-ls node                 # names + IPs
just cluster-run node 'hostname; nproc'
just sh node1 ssh node2 hostname     # passwordless ssh between nodes
just cluster-stop node
just cluster-start node              # also re-syncs /etc/hosts
just cluster-delete node
```

`just cluster` starts the first node on its own and the rest in parallel. It then checks
provisioning and runs `cluster-sync`, which:

- writes an `/etc/hosts` block on every node (`<ip> nodeN lima-nodeN`)
- creates a per-cluster ssh key in `share/.cluster/<prefix>/`, which git ignores
- installs the key on every node and checks that ssh works from the first node to all the others

Every VM gets the same user and UID as you have on the Mac, so files on `/share` have matching ownership on every node.

Cross-node MPI (tested):

```sh
just sh node1 bash -lc 'module load mpi/openmpi-aarch64; \
  mpirun --prefix /usr/lib64/openmpi -np 2 -H node1,node2 \
    --mca btl_tcp_if_include lima0 --mca oob_tcp_if_include lima0 hostname'
```

## Recipe reference

Run `just` for the full list. Arguments are positional, for example `just stop vm1 yes`.

| Group | Recipes |
|-------|---------|
| setup | `install`, `install-network`, `doctor` |
| templates | `templates`, `validate [template]`, `render <template>`, `lima-templates [filter]`, `lima-template <name>` |
| lifecycle | `create`, `up`, `start`, `stop <vm> [yes=force]`, `restart`, `delete <vm> [yes]`, `rebuild`, `scratch [template]`, `clone`, `rename`, `factory-reset`, `protect`, `unprotect`, `start-all`, `stop-all` |
| access | `sh <vm> [cmd]`, `ssh <vm>`, `ssh-config`, `terminfo <vm>`, `ip <vm> [yes]`, `ips`, `cp <src> <dst>`, `share` |
| inspect | `ls`, `info <vm>`, `check <vm>`, `logs <vm>`, `provision-log <vm>`, `du` |
| maintenance | `upgrade <vm>`, `reprovision <vm>`, `edit <vm>`, `prune` |
| cluster | `cluster`, `cluster-sync`, `cluster-ls`, `cluster-run`, `cluster-start`, `cluster-stop`, `cluster-delete` |

`just scratch fedora44` creates a throwaway VM, opens a shell in it, and deletes the VM when you exit.

## Troubleshooting

- **The VM says READY but packages are missing.** Lima reports READY even when a provision script fails.
  `just check <vm>` detects the failure (`just up` runs it for you), and `just provision-log <vm>` shows the cloud-init output.
- **The shared network won't start, or `doctor` says "sudoers OUT OF SYNC".** This usually happens after a Lima
  upgrade. Run `just install-network` again in a real terminal.
- **Why is there no Rocky 8?** The EL8 aarch64 kernel uses 64 KB memory pages, and Apple Silicon CPUs only support
  4 KB, so it can't boot under `vz` or qemu (`EFI stub: ERROR: This 64 KB granule kernel is not supported`).
  EL9 uses 4 KB pages and works.
- **Want your Mac home inside a VM?** Add `--mount ~` (read-only) or `--mount ~:w` to `just up`/`just create`.
  Lima will then warn that `share/` overlaps `~`. The warning is harmless.
- **Rocky packages such as htop, Lmod or Apptainer aren't found.** Lima installs `epel-release` but disables the
  repo. The provisioning scripts turn it back on; if you write your own, run `dnf config-manager --set-enabled epel`.
- **`clear` or `vim` says `'xterm-foo': unknown terminal type`.** Your terminal (Rex, Ghostty, kitty, ...) sets a `$TERM`
  that the guest doesn't know about. `just up`, `start` and `restart` copy your local terminfo into the VM automatically, and
  `just terminfo <vm>` does it by hand (for example for VMs created outside this justfile). New VMs also fall back to
  `xterm-256color` when `$TERM` is unknown.
- **You want the same setting on every VM.** Put it in `~/.lima/_config/override.yaml` (applied on every start).

## License

[MIT](LICENSE)
