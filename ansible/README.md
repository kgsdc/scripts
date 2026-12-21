# Ansible: bootstrap syslog-enhanced

Deploys and runs `bootstrap-syslog-enhanced.sh` on Oracle Linux 9 (and other RPM/Debian) syslog relays. The script is installed to `/usr/local/sbin/bootstrap-syslog-enhanced.sh`; scheduled jobs live in `/etc/cron.d/bootstrap-syslog-enhanced`.

## Prerequisites

- Ansible control node with this repo and `bootstrap-syslog-enhanced.sh` one directory above `ansible/` (or override `bootstrap_script_src` in group vars).
- Target VMs reachable only via **Azure Bastion** with **Microsoft Entra ID** SSH certificate authentication.
- Local `az` CLI logged in with permission to open bastion tunnels and issue SSH certs.

## Per-host Bastion tunnel

Open one local port per VMSS instance (or VM). Replace placeholders with your bastion name, resource group, and target resource ID (VM or scale set instance):

```bash
az network bastion tunnel \
  --name <bastion-name> \
  --resource-group <resource-group> \
  --target-resource-id <vm-or-vmss-instance-resource-id> \
  --resource-port 22 \
  --port <local-port>
```

Use a distinct `<local-port>` for each host (for example `10022`, `10023`). Keep the tunnel process running while Ansible connects.

## Entra ID SSH certificate

In a dedicated directory (for example `ansible/bastion-ssh/`):

```bash
mkdir -p ansible/bastion-ssh
ssh-keygen -t rsa -b 4096 -f ansible/bastion-ssh/id_rsa -N ""
az ssh cert --file ansible/bastion-ssh/id_rsa.pub-aadcert.pub --public-key-file ansible/bastion-ssh/id_rsa.pub
```

Alternatively, `az ssh cert` can generate a key pair; point inventory vars at the resulting private key and certificate files.

## Inventory

Copy `inventory.example.yml` to `inventory.yml`. Each host should use:

| Variable | Purpose |
|----------|---------|
| `ansible_host` | `127.0.0.1` (traffic goes through the local tunnel) |
| `ansible_port` | Local port from `az network bastion tunnel` |
| `ansible_user` | Entra ID UPN (for example `admin@example.com`) |
| `ansible_ssh_private_key_file` | Path to the SSH private key |
| `ansible_ssh_common_args` | `-o CertificateFile=<cert.pub> -o StrictHostKeyChecking=accept-new` |
| `ansible_python_interpreter` | `/usr/bin/python3` |

Copy `group_vars/syslog_servers.example.yml` to `group_vars/syslog_servers.yml` for tuning and secrets. Defaults also live in `group_vars/all.yml`.

### `bootstrap_mode`

| Value | Script flag | When to use |
|-------|-------------|-------------|
| `fix_existing` (default) | `--fix-existing` | Existing relays: logrotate, cron.d, dnf keepcache, disk check—**no AMA/CEF reinstall** |
| `ama` | `--ama` | New host or intentional forwarder install |
| `cef` | `--cef` | CEF collector; requires `workspace_id` and `primary_key` (vault recommended) |

## Run the playbook

Syntax check only (no connections):

```bash
ansible-playbook --syntax-check -i inventory.yml bootstrap_syslog_enhanced.yml
```

Apply (after tunnels are up):

```bash
ansible-playbook -i inventory.yml bootstrap_syslog_enhanced.yml
```

Override mode or secrets:

```bash
ansible-playbook -i inventory.yml bootstrap_syslog_enhanced.yml \
  -e bootstrap_mode=ama

ansible-playbook -i inventory.yml bootstrap_syslog_enhanced.yml \
  -e bootstrap_mode=cef -e workspace_id=... -e primary_key=...
```

Use `ansible-vault` for `primary_key` in production.

## Verification

After the script runs, the playbook checks (read-only):

- `logrotate -d` output does not contain `duplicate log entry`
- `/etc/cron.d/bootstrap-syslog-enhanced` exists
- Root crontab has no legacy `systemctl restart azuremonitoragent` or `find /var/log` lines
- Warns if `rsyslog` or `azuremonitoragent` is inactive; prints `df -h` for `/` and `/var/log`