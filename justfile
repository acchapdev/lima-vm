# Lima VM helper. Run `just` to list recipes.
# Templates live in ./templates (rocky9, rocky9-hpc, ubuntu26.04, arch,
# fedora44). VM name defaults to the template name.

set shell := ["bash", "-euo", "pipefail", "-c"]

tpl_dir   := justfile_directory() / "templates"
share_dir := justfile_directory() / "share"
lima_home := env("LIMA_HOME", home_directory() / ".lima")

# <repo>/share is mounted read-write at /share in every VM created by this justfile.
share_mount := "--set '.mounts += [{\"location\": \"" + share_dir + "\", \"mountPoint\": \"/share\", \"writable\": true}]'"

# Default: list available recipes
default:
  @just --list

# -------------------------------------------------------------------- setup

# New Mac: install Lima + tools via Homebrew, then socket_vmnet + sudoers (prompts for sudo)
[group('setup')]
install:
  #!/usr/bin/env bash
  set -euo pipefail
  command -v brew >/dev/null || { echo "Install Homebrew first: https://brew.sh" >&2; exit 1; }
  brew install lima just jq yq
  mkdir -p {{share_dir}}
  just install-network
  just validate
  just doctor

# Install socket_vmnet to /opt (root-owned) and (re)generate /etc/sudoers.d/lima. Needed by the -hpc shared network
[group('setup')]
install-network:
  #!/usr/bin/env bash
  set -euo pipefail
  dst=/opt/socket_vmnet/bin/socket_vmnet
  if [ ! -x "$dst" ]; then
    brew install socket_vmnet
    # Lima requires a root-owned copy outside Homebrew's user-writable prefix.
    sudo install -d -o root -g wheel -m 755 /opt/socket_vmnet/bin
    sudo install -o root -g wheel -m 755 "$(brew --prefix)/opt/socket_vmnet/bin/socket_vmnet" "$dst"
    echo "installed $dst"
  else
    echo "socket_vmnet already at $dst"
  fi
  if limactl sudoers --check >/dev/null 2>&1; then
    echo "/etc/sudoers.d/lima is up to date"
  else
    tmp=$(mktemp); limactl sudoers >"$tmp"
    sudo install -o root -g wheel -m 0444 "$tmp" /private/etc/sudoers.d/lima
    rm -f "$tmp"; echo "wrote /etc/sudoers.d/lima"
  fi

# Check host setup: versions, socket_vmnet, sudoers
[group('setup')]
doctor:
  #!/usr/bin/env bash
  ok() { printf "  %-28s %s\n" "$1" "$2"; }
  echo "Host setup:"
  for t in limactl just jq yq; do ok "$t" "$(command -v $t >/dev/null && "$t" --version 2>&1 | head -1 || echo MISSING)"; done
  ok "socket_vmnet" "$([ -x /opt/socket_vmnet/bin/socket_vmnet ] && echo ok || echo 'MISSING (just install-network)')"
  ok "sudoers.d/lima" "$(limactl sudoers --check >/dev/null 2>&1 && echo ok || echo 'OUT OF SYNC (just install-network)')"
  ok "share dir" "$([ -d {{share_dir}} ] && echo {{share_dir}} || echo MISSING)"
  ok "LIMA_HOME" "{{lima_home}}"

# ---------------------------------------------------------------- templates

# List available templates with descriptions
[group('templates')]
templates:
  #!/usr/bin/env bash
  for f in {{tpl_dir}}/*.yaml; do
    printf "%-14s %s\n" "$(basename "$f" .yaml)" "$(head -1 "$f" | sed 's/^# //')"
  done

# Validate all templates (or one: just validate rocky9)
[group('templates')]
validate template="":
  #!/usr/bin/env bash
  set -euo pipefail
  if [ -n "{{template}}" ]; then files="{{tpl_dir}}/{{template}}.yaml"; else files="{{tpl_dir}}/*.yaml"; fi
  for f in $files; do printf "%-18s " "$(basename "$f")"; limactl validate "$f" >/dev/null 2>&1 && echo ok || { echo FAIL; limactl validate "$f"; }; done

# Show a template fully expanded (bases merged)
[group('templates')]
render template:
  limactl template copy --embed-all {{tpl_dir}}/{{template}}.yaml -

# Browse Lima's built-in templates, optionally filtered by name or description (e.g. just lima-templates rocky)
[group('templates')]
lima-templates filter="":
  #!/usr/bin/env bash
  set -euo pipefail
  dir="$(dirname "$(readlink -f "$(command -v limactl)")")/../share/lima/templates"
  # Descriptions come from Lima's templates/README.md ("- [`name`](./x.yaml), `alias`: Description").
  descs=$(perl -ne '
    next unless /^- \[`([^`]+)`\]\([^)]*\)(.*)$/;
    my ($n, $rest) = ($1, $2);
    my ($pre, $d) = $rest =~ /^(.*?):\s*(.*)$/ ? ($1, $2) : ($rest, "");
    $d = $1 if $d eq "" && $pre =~ /\((.*)\)\s*$/;
    if ($d eq "" && $pre =~ /^,\s*([^`].*)$/) { ($d, $pre) = ($1, "") }   # "- [`x`](x.yaml), Desc"
    $d =~ s/[\x{2B50}\x{2606}]|\xe2\xad\x90|\xe2\x98\x86//g;
    $d =~ s/\[([^\]]+)\]\([^)]*\)/$1/g;
    print "$n\t$d\n";
    print "$_\t$d (alias of $n)\n" for ($pre =~ /`([^`]+)`/g);
  ' "$dir/README.md" 2>/dev/null || true)
  limactl create --list-templates | while read -r name; do
    d=$(awk -F'\t' -v n="$name" '$1==n{print $2; exit}' <<<"$descs")
    if [ -z "$d" ] && head -1 "$dir/$name.yaml" 2>/dev/null | grep -q "^# "; then
      d=$(head -1 "$dir/$name.yaml" | sed "s/^# //" | cut -c1-80)   # fall back to the file's first comment
    fi
    printf "%-34s %s\n" "$name" "$d"
  done | grep -i -- "{{filter}}" || { echo "no built-in templates match '{{filter}}'" >&2; exit 1; }
  echo
  echo "View one:   just lima-template <name>"
  echo "Try one:    limactl start --name=<vm> template:<name>"
  echo "Adopt one:  copy a templates/*.yaml and point its first base at template:_images/<distro>"

# Show a Lima built-in template's YAML (e.g. just lima-template rocky-10)
[group('templates')]
lima-template name:
  #!/usr/bin/env bash
  set -euo pipefail
  if command -v bat >/dev/null; then
    limactl template copy "template:{{name}}" - | bat --language yaml --style plain --paging never
  else
    limactl template copy "template:{{name}}" -
  fi

# ------------------------------------------------------------------ lifecycle

# Create a VM from a template without starting it. Extra args go to limactl (e.g. --cpus 8 --memory 16 --disk 100)
[group('lifecycle')]
create template name=replace(template, ".", "") *args:
  @mkdir -p {{share_dir}}
  limactl create --tty=false {{share_mount}} --name={{name}} {{args}} {{tpl_dir}}/{{template}}.yaml

# Create (if needed) and start a VM, then report its IP
[group('lifecycle')]
up template name=replace(template, ".", "") *args:
  #!/usr/bin/env bash
  set -euo pipefail
  mkdir -p {{share_dir}}
  if ! limactl list -q | grep -qx "{{name}}"; then
    limactl create --tty=false {{share_mount}} --name={{name}} {{args}} {{tpl_dir}}/{{template}}.yaml
  fi
  limactl start --tty=false {{name}}
  just check {{name}}
  just terminfo {{name}} || true
  echo "IP: $(just ip {{name}} 2>/dev/null || echo n/a)"

# Check that a VM's provisioning scripts succeeded (Lima reports READY even if they fail)
[group('inspect')]
check name:
  #!/usr/bin/env bash
  if limactl shell {{name}} sudo grep -q "Failed to execute /mnt/lima-cidata/provision" /var/log/cloud-init-output.log; then
    echo "WARNING: provisioning failed in {{name}}; see: just provision-log {{name}}" >&2
    exit 1
  fi
  echo "provisioning OK: $(limactl shell {{name}} ls /var/lib | grep lima-provisioned | tr '\n' ' ')"

# Start an existing VM
[group('lifecycle')]
start name:
  limactl start --tty=false {{name}}
  -just terminfo {{name}}

# Stop (shut down) a VM. `just stop <vm> yes` kills it
[group('lifecycle')]
stop name force="no":
  limactl stop {{ if force == "yes" { "--force" } else { "" } }} {{name}}

# Restart a VM
[group('lifecycle')]
restart name:
  limactl restart --tty=false {{name}}
  -just terminfo {{name}}

# Delete a VM (asks first; pass yes to skip the prompt)
[group('lifecycle')]
delete name confirm="no":
  #!/usr/bin/env bash
  set -euo pipefail
  if [ "{{confirm}}" != "yes" ]; then
    read -r -p "Delete VM '{{name}}' and its disk? [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "aborted"; exit 1; }
  fi
  limactl delete --force {{name}}

# Delete and re-create a VM from a template (asks first)
[group('lifecycle')]
rebuild template name=replace(template, ".", "") *args:
  just delete {{name}}
  just up {{template}} {{name}} {{args}}

# Throwaway VM: create, shell in, delete on exit
[group('lifecycle')]
scratch template="rocky9":
  #!/usr/bin/env bash
  set -euo pipefail
  name="tmp-{{replace(template, '.', '')}}-$(date +%H%M%S)"
  trap 'limactl delete --force "$name"' EXIT
  limactl create --tty=false {{share_mount}} --name="$name" {{tpl_dir}}/{{template}}.yaml
  limactl start --tty=false "$name"
  just terminfo "$name" || true
  limactl shell "$name"

# Clone a (stopped) VM
[group('lifecycle')]
clone src dst:
  limactl clone --tty=false {{src}} {{dst}}

# Rename a (stopped) VM
[group('lifecycle')]
rename old new:
  limactl rename {{old}} {{new}}

# Reset a VM to its first-boot state (re-runs provisioning)
[group('lifecycle')]
factory-reset name:
  limactl factory-reset {{name}}

# Protect a VM from deletion
[group('lifecycle')]
protect name:
  limactl protect {{name}}

# Remove deletion protection
[group('lifecycle')]
unprotect name:
  limactl unprotect {{name}}

# Start every stopped VM
[group('lifecycle')]
start-all:
  #!/usr/bin/env bash
  for n in $(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk '$2=="Stopped"{print $1}'); do
    limactl start --tty=false "$n"
    just terminfo "$n" || true
  done

# Stop every running VM
[group('lifecycle')]
stop-all:
  #!/usr/bin/env bash
  for n in $(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk '$2=="Running"{print $1}'); do
    limactl stop "$n"
  done

# ------------------------------------------------------------------- access

# Open a shell in a VM, or run a command: just sh rocky9 uname -a
[group('access')]
sh name *cmd:
  limactl shell {{name}} {{cmd}}

# SSH into a VM with plain ssh (uses Lima's generated ssh config)
[group('access')]
ssh name *args:
  ssh -F {{lima_home}}/{{name}}/ssh.config {{args}} lima-{{name}}

# Install your terminal's terminfo ($TERM, e.g. xterm-rex) in a VM so clear/vim/htop work.
# Runs automatically after up/start/restart/cluster; harmless to re-run.
[group('access')]
terminfo name term=env("TERM", ""):
  #!/usr/bin/env bash
  set -euo pipefail
  t="{{term}}"
  case "$t" in ""|dumb) exit 0 ;; esac
  infocmp -x "$t" >/dev/null 2>&1 || { echo "no local terminfo for $t; skipping" >&2; exit 0; }
  limactl shell {{name}} infocmp "$t" >/dev/null 2>&1 && exit 0   # guest already knows it
  # Compile system-wide (as root) so it also works under sudo.
  infocmp -x "$t" | limactl shell {{name}} sudo tic -x - 2>/dev/null
  echo "installed terminfo $t in {{name}}"

# Print the Include line to add to ~/.ssh/config so `ssh lima-<name>` works everywhere
[group('access')]
ssh-config:
  @echo "Add this to the top of ~/.ssh/config:"
  @echo "  Include {{lima_home}}/*/ssh.config"

# Show a VM's reachable IP (vzNAT or shared, on lima0). `just ip <vm> yes` lists every interface
[group('access')]
ip name all="no":
  #!/usr/bin/env bash
  set -euo pipefail
  # eth0 is Lima's internal user-mode NIC (192.168.5.x); the extra network is lima0.
  addrs=$(limactl shell {{name}} ip -4 -o addr show scope global | awk '{split($4,a,"/"); print $2, a[1]}')
  if [ "{{all}}" = "yes" ]; then
    net=$(yq -r '[.networks[] | (.lima // (select(.vzNAT) | "vzNAT"))] | join(",")' {{lima_home}}/{{name}}/lima.yaml 2>/dev/null || true)
    echo "network: ${net:-none}"; echo "$addrs"
  else
    ip=$(awk '$1=="lima0"{print $2; exit}' <<<"$addrs")
    [ -n "$ip" ] || ip=$(awk '$1!="eth0"{print $2; exit}' <<<"$addrs")
    [ -n "$ip" ] || { echo "no host-reachable IP found for {{name}}" >&2; exit 1; }
    echo "$ip"
  fi

# Show name, network and IP of every running VM
[group('access')]
ips:
  #!/usr/bin/env bash
  for n in $(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk '$2=="Running"{print $1}'); do
    net=$(yq -r '[.networks[] | (.lima // (select(.vzNAT) | "vzNAT"))] | join(",")' {{lima_home}}/$n/lima.yaml 2>/dev/null)
    printf "%-16s %-8s %s\n" "$n" "${net:-none}" "$(just ip "$n" 2>/dev/null || echo -)"
  done

# Copy files between host and VM, e.g. just cp ./f rocky9:/tmp/  or  just cp rocky9:/etc/os-release .
[group('access')]
cp src dst:
  limactl copy -r {{src}} {{dst}}

# Open the shared host directory (mounted at /share in every VM)
[group('access')]
share:
  open {{share_dir}}

# --------------------------------------------------------------- inspection

# List VMs
[group('inspect')]
ls:
  limactl list

# Show one VM's full config/status as JSON
[group('inspect')]
info name:
  limactl list --json {{name}} | jq .

# Tail host-agent and serial logs for a VM
[group('inspect')]
logs name lines="50":
  @echo "== ha.stderr.log =="; tail -n {{lines}} {{lima_home}}/{{name}}/ha.stderr.log || true
  @echo "== serial.log ==";    tail -n {{lines}} {{lima_home}}/{{name}}/serial*.log || true

# Show cloud-init provisioning output from inside the VM
[group('inspect')]
provision-log name lines="100":
  limactl shell {{name}} sudo tail -n {{lines}} /var/log/cloud-init-output.log

# Disk space used by each VM on the host
[group('inspect')]
du:
  @du -sh {{lima_home}}/* 2>/dev/null | grep -v '/_' || true

# ---------------------------------------------------------------- maintenance

# Upgrade all packages inside a VM
[group('maintenance')]
upgrade name:
  limactl shell {{name}} sudo sh -c 'if command -v dnf >/dev/null; then dnf -y upgrade; elif command -v apt-get >/dev/null; then apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y full-upgrade; elif command -v pacman >/dev/null; then pacman -Syu --noconfirm; fi'

# Re-run the base (and hpc) provisioning scripts on next boot, then restart
[group('maintenance')]
reprovision name:
  limactl shell {{name}} sudo rm -f /var/lib/lima-provisioned-base /var/lib/lima-provisioned-hpc
  limactl restart --tty=false {{name}}
  -just terminfo {{name}}

# Edit a VM's lima.yaml (VM must be stopped)
[group('maintenance')]
edit name:
  limactl edit {{name}}

# Remove cached images and other unused Lima data
[group('maintenance')]
prune:
  limactl prune

# ------------------------------------------------------------------ cluster
# Multi-VM clusters on the socket_vmnet "shared" network (use an -hpc template).
# Nodes are named <prefix>1..<prefix>N, e.g. node1 node2 node3.

# Create + start N nodes, then wire up /etc/hosts and passwordless ssh between them
[group('cluster')]
cluster template="rocky9-hpc" count="3" prefix="node" *args:
  #!/usr/bin/env bash
  set -euo pipefail
  tpl={{tpl_dir}}/{{template}}.yaml
  [ -f "$tpl" ] || { echo "no such template: {{template}}" >&2; exit 1; }
  if ! limactl validate --fill "$tpl" 2>/dev/null | yq -e '.networks[] | select(.lima == "shared")' >/dev/null; then
    echo "template {{template}} is not on the shared network; nodes could not reach each other (use an -hpc template)" >&2
    exit 1
  fi
  mkdir -p {{share_dir}}
  logdir=$(mktemp -d -t lima-cluster)
  nodes=$(seq -f "{{prefix}}%g" 1 {{count}})
  for n in $nodes; do
    limactl list -q | grep -qx "$n" || limactl create --tty=false {{share_mount}} --name="$n" {{args}} "$tpl" >"$logdir/$n.create.log" 2>&1
  done
  # Start the first node alone (it brings up socket_vmnet via sudo), then the rest in parallel.
  first=$(head -1 <<<"$nodes")
  echo "starting $first ..."; limactl start --tty=false "$first" >"$logdir/$first.log" 2>&1
  pids=()
  for n in $(tail -n +2 <<<"$nodes"); do
    echo "starting $n ..."; limactl start --tty=false "$n" >"$logdir/$n.log" 2>&1 & pids+=($!)
  done
  fail=0; for p in "${pids[@]}"; do wait "$p" || fail=1; done
  [ "$fail" = 0 ] || { echo "a node failed to start; logs in $logdir" >&2; exit 1; }
  for n in $nodes; do just check "$n" || true; done
  just cluster-sync {{prefix}}

# Re-write /etc/hosts and ssh keys on every <prefix>N node (run after IPs change)
[group('cluster')]
cluster-sync prefix="node":
  #!/usr/bin/env bash
  set -euo pipefail
  nodes=$(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk -v re='^{{prefix}}[0-9]+$' '$1 ~ re && $2=="Running"{print $1}' | sort -V)
  [ -n "$nodes" ] || { echo "no running {{prefix}}N nodes" >&2; exit 1; }

  # One ssh key per cluster, kept in the shared dir (mounted at /share in every VM).
  keydir={{share_dir}}/.cluster/{{prefix}}
  mkdir -p "$keydir"; chmod 700 {{share_dir}}/.cluster "$keydir"
  [ -f "$keydir/id_ed25519" ] || ssh-keygen -q -t ed25519 -N "" -C "lima-cluster-{{prefix}}" -f "$keydir/id_ed25519"

  hosts="# BEGIN just-cluster {{prefix}}"$'\n'
  for n in $nodes; do hosts+="$(just ip "$n") $n lima-$n"$'\n'; done
  hosts+="# END just-cluster {{prefix}}"
  echo "$hosts"

  for n in $nodes; do just terminfo "$n" >/dev/null || true; done

  for n in $nodes; do
    printf '%s\n' "$hosts" | limactl shell "$n" sudo bash -c \
      'sed -i "/^# BEGIN just-cluster {{prefix}}$/,/^# END just-cluster {{prefix}}$/d" /etc/hosts; cat >> /etc/hosts'
    limactl shell "$n" bash -c '
      set -e
      install -d -m 700 ~/.ssh
      install -m 600 /share/.cluster/{{prefix}}/id_ed25519 ~/.ssh/id_cluster_{{prefix}}
      pub=$(cat /share/.cluster/{{prefix}}/id_ed25519.pub)
      touch ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys
      grep -qxF "$pub" ~/.ssh/authorized_keys || echo "$pub" >> ~/.ssh/authorized_keys
      touch ~/.ssh/config; chmod 600 ~/.ssh/config
      sed -i "/^# BEGIN just-cluster {{prefix}}$/,/^# END just-cluster {{prefix}}$/d" ~/.ssh/config
      printf "%s\n" "# BEGIN just-cluster {{prefix}}" "Host {{prefix}}* lima-{{prefix}}*" \
        "  IdentityFile ~/.ssh/id_cluster_{{prefix}}" "  StrictHostKeyChecking no" \
        "  UserKnownHostsFile /dev/null" "  LogLevel ERROR" "# END just-cluster {{prefix}}" >> ~/.ssh/config'
  done

  # Verify: first node can ssh to every node by name.
  first=$(head -1 <<<"$nodes")
  for n in $nodes; do
    printf "%s -> %-10s " "$first" "$n"
    limactl shell "$first" ssh -o BatchMode=yes -o ConnectTimeout=5 "$n" hostname 2>&1 || echo FAILED
  done

# List cluster nodes with their IPs
[group('cluster')]
cluster-ls prefix="node":
  @just ips | awk -v re='^{{prefix}}[0-9]+$' '$1 ~ re' | sort -V

# Run a command on every node, e.g. just cluster-run node 'nproc; free -g'
[group('cluster')]
cluster-run prefix +cmd:
  #!/usr/bin/env bash
  for n in $(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk -v re='^{{prefix}}[0-9]+$' '$1 ~ re && $2=="Running"{print $1}' | sort -V); do
    echo "== $n"; limactl shell "$n" bash -lc {{quote(cmd)}}
  done

# Start all stopped <prefix>N nodes and re-sync hosts/ssh
[group('cluster')]
cluster-start prefix="node":
  #!/usr/bin/env bash
  set -euo pipefail
  for n in $(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk -v re='^{{prefix}}[0-9]+$' '$1 ~ re && $2=="Stopped"{print $1}' | sort -V); do
    echo "starting $n ..."; limactl start --tty=false "$n" >/dev/null 2>&1
  done
  just cluster-sync {{prefix}}

# Stop all <prefix>N nodes
[group('cluster')]
cluster-stop prefix="node":
  #!/usr/bin/env bash
  for n in $(limactl list --format '{{{{.Name}} {{{{.Status}}' | awk -v re='^{{prefix}}[0-9]+$' '$1 ~ re && $2=="Running"{print $1}'); do
    limactl stop "$n" & done; wait

# Delete all <prefix>N nodes and their cluster ssh key (asks first; pass yes to skip)
[group('cluster')]
cluster-delete prefix="node" confirm="no":
  #!/usr/bin/env bash
  set -euo pipefail
  nodes=$(limactl list -q | grep -E '^{{prefix}}[0-9]+$' | sort -V || true)
  [ -n "$nodes" ] || { echo "no {{prefix}}N nodes"; exit 0; }
  if [ "{{confirm}}" != "yes" ]; then
    read -r -p "Delete $(echo $nodes)? [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]] || { echo "aborted"; exit 1; }
  fi
  for n in $nodes; do limactl delete --force "$n"; done
  rm -rf {{share_dir}}/.cluster/{{prefix}}
