# OL-Hub on OpenShift — installer

Installs OL-Hub and any of its apps into one OpenShift namespace, upgrades an OL-Hub 3.x that
runs there, and is the day-to-day tool afterwards. You answer a few questions; everything else is derived from the
cluster or generated. It looks and works like the docker-compose installer.

**New here? Open [`guide.html`](guide.html) in a browser.** You say what you have (new or 3.x, your own PostgreSQL, Keycloak or registry,
which apps), and it shows what each team prepares, the settings file, the commands, and what happens. It works offline. This README has
every detail.

```sh
oc login https://api.<cluster>:6443      # copy the command from the web console: your name > Copy login command
./install.sh                             # a menu: Install, Status, Passwords, Add apps, ...
```

| Always there | |
|---|---|
| PostgreSQL 17 | `hub-enterprise-postgres:5432`, one database shared by everything (one schema per app). Or [your own](#your-own-postgresql) |
| Keycloak 26.8 | `hub-enterprise-keycloak`, realm `ol-hub` (clients `hub-spa`, `hub-client`). Or [your own](#your-own-keycloak) |
| OL-Hub 4 | `ol-hub`, with the embedded multi-app gateway (one pod: nginx 8080 → OL-Hub JVM) |

Optional apps: `ol-integration`, `ol-termiq`, `ol-dataiq` (+ `ol-dataiq-batch`), `ol-next`,
`ol-spec` (+ `ol-agent-runtime` for its AI), `ol-code`, `ol-terminal`, `ol-coreiq`, `ol-atomiq`.

Contents: [Requirements](#requirements) · [How to install](#how-to-install) · [Upgrade from 3.x](#upgrade-from-3x) ·
[Your own PostgreSQL](#your-own-postgresql) · [Your own Keycloak](#your-own-keycloak) · [For the cluster administrator](#for-the-cluster-administrator) · [Every day](#every-day) ·
[Configuration](#configuration) · [Apps](#apps) · [What the installer does](#what-the-installer-does) ·
[Keycloak](#keycloak-realm-ol-hub-and-the-hub-spa-redirect-uris) · [Tenant and licence](#tenant-and-master-licence) ·
[Secrets](#secrets) · [Troubleshooting](#troubleshooting)

---

## Requirements

### Workstation (where `install.sh` runs)

| | Requirement |
|---|---|
| OS | Linux, macOS or Windows. On Windows run it in **Git Bash**, which comes with [Git for Windows](https://git-scm.com/downloads/win), or in WSL 2. In PowerShell or the Command Prompt start it with `.\install.cmd` in the place of `./install.sh`: it runs in Git Bash, so Git for Windows is needed there too |
| Shell | **bash 4+**. On macOS the system bash is 3.2: run `brew install bash`. Git Bash has bash 5 |
| Tools | `oc` (OpenShift CLI, matching the cluster's minor version ±1), **`helm` 4+** (tested with 4.3), `jq` 1.6+ (on Windows: `winget install jqlang.jq`), `openssl`, `curl`, `base64` |
| Network | the cluster API (`oc login`), and **HTTPS to OL-Hub and Keycloak Routes**: the installer signs in as the admin user and activates the licence through OL-Hub's public URL |
| Disk | a few MB (`generated/` holds the rendered values and manifests) |
| Files | the master-licence key from OpenLegacy, saved as a file (`*.jwt`). It can also be given later, in OL-Hub |

**In Git Bash**, paths in `install.conf` can be `./license.jwt`, `C:/Users/me/license.jwt` or `/c/Users/me/license.jwt`; put a path with `\`
in quotes. Windows has no Linux file modes: the backup in `generated/` is protected by the rights of the folder, so keep the
installer in your own user folder.

Before it changes anything, the installer checks the tools, the login, your permissions in the namespace, the storage
class, the quotas and security rules of the cluster, that the cluster can get every image, and your own database or Keycloak
when you use one.

### Cluster

| | Requirement |
|---|---|
| Platform | OpenShift 4.x (tested on 4.22), with the default ingress controller. Routes use edge TLS on the cluster's wildcard certificate |
| Permissions | role `edit` or `admin` in one namespace. When it does not exist yet: also the right to create a project. No cluster-admin rights and no special SCC (details: [For the cluster administrator](#for-the-cluster-administrator)): every pod runs under the default `restricted-v2` SCC with an arbitrary UID |
| Storage | a default StorageClass (or `STORAGE_CLASS`) with **ReadWriteOnce** volumes and dynamic provisioning |
| Images | pull access to `public.ecr.aws/openlegacy/hub/*` (Keycloak included) and `public.ecr.aws/docker/library/postgres`. In a disconnected cluster, [copy them to your registry](#cluster-without-internet) |
| DNS | the apps domain (`*.apps.<cluster>`) must resolve for the users' browsers and for the workstation |
| Database | the bundled PostgreSQL 17, or [your own](#your-own-postgresql) |

### Hardware sizing

These figures are what the charts **request** from the scheduler (guaranteed) and the memory **limit** each pod
may grow to. No CPU limits are set (unless a quota of the namespace demands them), because the JVMs need short CPU bursts at start-up. The "idle" column was
measured on a working install with all apps.

| Footprint | CPU request | Memory request | Memory limit | Persistent storage | Idle memory (measured) |
|---|---|---|---|---|---|
| Core only (PostgreSQL + Keycloak + OL-Hub) | 0.55 vCPU | 2.3 GiB | 6.5 GiB | 20 GiB | 1.3 GiB |
| Core + all 11 apps | 1.8 vCPU | 10 GiB | 28 GiB | 50 GiB (6 PVCs) | 5.4 GiB |

**A quota on the namespace** must leave room for one more pod: before OL-Hub starts, a short database job (0.1 vCPU,
0.5 GiB request, 1 GiB limit) runs next to everything else. The installer counts it.

Recommended free capacity on the worker nodes:

| Install | vCPU | Memory | Storage |
|---|---|---|---|
| Core only (evaluation) | 2 | 8 GiB | 20 GiB |
| Core + a few apps | 4 | 16 GiB | 30 GiB |
| Core + all apps | 4–6 | 32 GiB | 50 GiB |

With all apps the largest single pod limit is 3 GiB (OL-Hub, OL-Integration), so any worker with ≥ 4 GiB free can
run any pod. The reference cluster has 4 workers × 3.5 vCPU / 15 GiB allocatable. The database grows with
use. A fresh install needs under 100 MB, and the 20 GiB volume is the starting size, not an estimate.

### Per component

| Component | Image (default tag) | Needs | CPU req | Memory req / limit | Storage | Idle memory | Own Route |
|---|---|---|---|---|---|---|---|
| PostgreSQL | `postgres:17` | – | 100m | 512 Mi / 2 Gi | 20 Gi PVC | 150 Mi | – |
| Keycloak | `openlegacy-keycloak:26.8.2` | PostgreSQL | 200m | 768 Mi / 1.5 Gi | – (in PostgreSQL) | 800 Mi | yes |
| OL-Hub + gateway | `ol-hub:4.0.5-onprem` | PostgreSQL, Keycloak | 250m | 1 Gi / 3 Gi | – | 320 Mi | yes |
| ol-integration | `ol-integration:4.0.5.1-onprem` | – | 250m | 1 Gi / 3 Gi | 10 Gi PVC (tenant artifacts) | 440 Mi | – |
| ol-termiq | `ol-termiq:1.0.6-onprem` | – | 100m | 768 Mi / 2 Gi | – | 310 Mi | – |
| ol-dataiq | `ol-dataiq:1.7.0-onprem` | – | 100m | 1 Gi / 2 Gi | 5 Gi PVC | 460 Mi | – |
| ol-dataiq-batch | `dataiq-batch:1.6.8-onprem.727b16b` | ol-dataiq | 100m | 512 Mi / 1.5 Gi | – | 260 Mi | yes |
| ol-next | `ol-next:1.11.1-onprem` | – | 100m | 768 Mi / 1.5 Gi | – (emptyDir) | 320 Mi | – |
| ol-agent-runtime | none public: set `IMAGE_OL_AGENT_RUNTIME` | – | 100m | 512 Mi / 2 Gi | – (emptyDir) | – | – |
| ol-spec | `olspec:1.0.1-onprem` (not in the public registry on 2026-12-27: ask OpenLegacy first) | ol-agent-runtime for AI runs (optional) | 100m | 768 Mi / 2 Gi | 5 Gi PVC | 390 Mi | – |
| ol-code | `ol-code:3.0.55-onprem` | – | 100m | 768 Mi / 2 Gi | 5 Gi PVC | 280 Mi | yes |
| ol-terminal | `ol-terminal:2.0.34-onprem` | – | 100m | 512 Mi / 2 Gi | 5 Gi PVC | 370 Mi | yes |
| ol-coreiq | `coreiq:1.7.13-onprem` | – | 100m | 512 Mi / 1.5 Gi | – | 600 Mi | – |
| ol-atomiq | `atomiq:4.0.1-onprem` | – | 100m | 512 Mi / 1.5 Gi | – | 360 Mi | – |

Every app stores its data in the shared PostgreSQL database, and a PVC holds only local files (keys, uploads,
workspaces). Only DataIQ batch needs another app: the installer adds DataIQ with it. During install and upgrade a short-lived Job runs
the OL-Hub image in `migrate` mode with OL-Hub's resources.
To change an app's sizing, edit `resources:` in `apps/<app>.yaml` and re-run.

---

## How to install

### 1. Start

```sh
oc login https://api.<cluster>:6443
./install.sh                    # choose "Install OL-Hub"
```

The first time it asks:

1. **Namespace** (created if missing).
2. **Master licence**: the `.jwt` file. Copy it into this folder first and the installer finds it. No file yet? Press Enter
   and give it later, in OL-Hub or with `./install.sh activate-license <file>`.
3. **Apps**: a list to mark, with ↑ ↓ and Space or X. Marking DataIQ batch also marks DataIQ; every other app works alone.
4. **Organization**: your company name.
5. **Your own PostgreSQL or Keycloak?** Enter = no.

The answers go to `install.conf` when all are given. Passwords do not: they go to secrets in the namespace.
Then it shows the plan and asks once before it starts. A first run takes about 10–20 minutes, mostly pulling the images.
While a part starts, the line at the bottom says what it is waiting for (no free memory, an image that cannot be
pulled, …).

### 2. Sign in

At the end it shows OL-Hub's address, the user `ol-hub` and its password, offers to save every password in one encrypted
file (`ol-hub-credentials.enc`), and opens OL-Hub.

### Without questions (scripts, CI)

```sh
cp install.conf.example install.conf    # NAMESPACE, APPS, MASTER_LICENSE_FILE, TENANT_ORGANIZATION; the rest has defaults
./install.sh install --dry-run -y       # writes every manifest to generated/, changes nothing
./install.sh install -y
```

### Cluster without internet

```sh
# in install.conf:  IMAGE_REGISTRY=registry.example.com/openlegacy    (+ IMAGE_PULL_SECRET for a private registry)
podman login registry.example.com       # or docker login; a user that may write there
./install.sh mirror-images              # on a computer that reaches both: copies each image under the same name and tag
./install.sh
```

`mirror-images` copies only what this install needs: PostgreSQL (with your own too: its tools make the checks and the backup), Keycloak
unless it is your own, OL-Hub, and the apps in `install.conf`. With all apps that is about 5 GB. It tries again when
`public.ecr.aws` answers `toomanyrequests`. Before you add an app later:
`./install.sh mirror-images ol-next`. No computer reaches both? `guide.html`, step "Versions", has the commands for copying with
docker or podman, also with files. `./install.sh list-images` gives the plain list ("source target") for your own tools.

---

## Upgrade from 3.x

Run the installer for the namespace OL-Hub 3.x (Helm release `hub-enterprise`) runs in. That one command does
everything:

```sh
./install.sh install -n <namespace of 3.x>
```

It reads the addresses, the database and Keycloak from the 3.x install, checks them, shows the plan, and asks before it
starts. You do not repeat any 3.x setting: your own PostgreSQL or Keycloak is found and used on.

**Try it first, without changing anything:** `./install.sh install -n <namespace of 3.x> --dry-run -y` shows the plan with the
addresses it found, and checks Keycloak.

### What happens to your PostgreSQL and your Keycloak

| In 3.x you use | PostgreSQL | Keycloak |
|---|---|---|
| Everything from 3.x (bundled) | Stays in the 3.x release with its volume. Only OL-Hub's tables are updated | Stays in the 3.x release. The realm is not changed |
| **Your own PostgreSQL** | Same server, database and user. Only OL-Hub's schemas are updated. Other schemas and tables in that database are not touched, not backed up, and not replaced when you go back | (as in the other rows) |
| **Your own Keycloak** | (as in the other rows) | Used on at the same address, with the same realm and secret. It is only read, never changed. The Keycloak that 3.x always installs next to it stays, unused |

Before the old OL-Hub is stopped, the installer checks from inside the cluster:

- **your own PostgreSQL**: it answers, version 14 or newer (tested with 17), the user owns the database (or may create schemas in it and in
  `public`), extension `pg_trgm` is available, and the certificate is trusted when the connection is encrypted;
- **your own Keycloak**: the new pods can reach it, realm `ol-hub` answers under `/auth`, and client `hub-client` signs in with the
  secret the 3.x OL-Hub has;
- **the images**: each new image is pulled once, so a wrong registry, password or tag shows now. It also makes the interruption shorter.

If one of them fails, it says what to correct and stops. The old OL-Hub keeps running.

- **Encrypted database connection.** 3.x encrypts only with `OL_DB_FORCE_SSL=true`, and 4.x keeps the setting. When the server accepts
  only encrypted connections, it is switched on by itself. A certificate from a private CA needs `DB_SSL_CA_FILE=<file.pem>` in
  `install.conf`; the installer says so.
- **Outgoing network rules.** Rules that name only the 3.x pods do not cover the new ones: open the way to your PostgreSQL and Keycloak
  for all pods of the namespace.
- **Views of your own on OL-Hub's tables** (reports) can stop the database update, and would be lost on the way back. The installer
  names them; drop them for the upgrade and create them again afterwards.
- **`KEYCLOAK_MANAGEMENT_CLIENT_SECRET`**: the 3.x OL-Hub starts and signs people in even when this secret is wrong. 4.x needs the right
  one: *Clients > hub-client > Credentials* in your Keycloak, then `read -rs KEYCLOAK_CLIENT_SECRET; export KEYCLOAK_CLIENT_SECRET` (paste it, Enter) and
  `./install.sh install -n <namespace>`.

### The steps

The checks and the download of the images come first, while the old OL-Hub still works. One of them asks the cluster whether its
nodes have room for the new pods: it creates a small pod for each, with the same reservation, and deletes it again. The place of the
old OL-Hub is counted. Without room the upgrade stops here and 3.x keeps running (`CHECK_ROOM=false` skips this check). From step 1 until step 4 OL-Hub does not answer:
about 2 to 5 minutes in our tests with small databases. Plan a window of 15 minutes, plus the time to back up a large database.

| Step | What happens |
|---|---|
| 1 | The old OL-Hub is stopped (scaled to 0, not deleted) |
| 2 | The database is backed up to `generated/backup-3x-<namespace>-<date>.sql.gz` and the backup is checked (`UPGRADE_BACKUP=false`: you have your own) |
| 3 | The files of the old OL-Hub (projects, generated services, uploads) are copied to the volume of OL-Integration, and the database is updated |
| 4 | The 4.x OL-Hub starts at the same address, then OL-Integration and the apps you marked |

**What stays:** OL-Hub's address and its Route with your certificate, the users and their passwords, projects, API keys, the
licence, the encryption keys, PostgreSQL, and **Keycloak: the realm is not changed at all**.

- **OL Integration is always part of the upgrade.** It takes over the projects of 3.x and hands the users' roles over to the new
  OL-Hub. Without it every user, administrators included, would be a plain member. So the installer adds it, also when `APPS` does not name it.
- **New sign-in addresses.** Apps with their own address (OL Code, OL Terminal, DataIQ batch) must be allowed in Keycloak. The
  installer lists what is missing with the exact setting. Add it by hand, or let the installer do it after a clear
  yes: `./install.sh sync-keycloak`. It only adds; existing settings stay.
- **Calls to `http://hub-enterprise`** inside the cluster (API clients, services generated with 3.x) keep working on port 80: the
  Service now leads to the new OL-Hub. Port 1512, the screen port of 3.x, is no longer served: 4.x has nothing listening there.
- **Keep the Helm release `hub-enterprise`.** It still holds the Route, and the bundled PostgreSQL and Keycloak. Do not uninstall it.
- **Your own files in the library folder** (`/usr/app/lib`, volume `hub-enterprise-lib`: JDBC drivers) are not copied; the
  installer says so when there are any.
- **Interrupted?** (Ctrl+C, a closed terminal, a lost SSH session.) Before the database is updated, the installer starts the 3.x OL-Hub again. After that point, run the same
  command again: it continues. `./install.sh status` shows what runs in the meantime.

### Going back to 3.x

```sh
./install.sh rollback-3x generated/backup-3x-<namespace>-<date>.sql.gz
```

It stops the 4.x OL-Hub and the apps, restores the backup, removes 4.x and starts 3.x again. Everything done since the upgrade is lost.
When the backup cannot be loaded, the database stays as it is and 4.x is started again.
Your own Keycloak, and everything in your own PostgreSQL that is not OL-Hub's, is not touched on the way back either.
3.x connects to your own PostgreSQL without encryption: when the database accepts only encrypted connections by then, the installer
says so and stops before it changes anything.
Keys and passwords of 3.x that you changed in the cluster stay as they are now, not as Helm remembers them.
Keep `generated/` until you no longer need the way back.

---

## Your own PostgreSQL

An empty database, owned by the user OL-Hub gets (PostgreSQL 17, with the standard extension `pg_trgm`):

```sql
CREATE USER olhub WITH PASSWORD '...';
CREATE DATABASE olhubdb OWNER olhub;
```

Answer "yes" to "Use your own PostgreSQL?", or set `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER` and `DB_SSL` in `install.conf`
and give the password once: `DB_PASSWORD='...' ./install.sh`. It is kept in the secret `ol-db`.

- The pods connect to it, not your computer: the cluster must reach the host and port. The installer checks the
  connection, the version and the rights from inside the cluster before it installs anything.
- `DB_SSL=true` encrypts every connection. OL-Hub also checks the server's certificate, against Java's list of public
  authorities. When yours is from a private or cloud provider's CA (Amazon RDS, your company), give its CA certificate:
  `DB_SSL_CA_FILE=./db-ca.pem`. The installer checks the certificate before it installs anything, and keeps the CA in the
  ConfigMap `ol-db-ca`. The apps get the same CA; Keycloak encrypts, but does not check the certificate.
- **Self-signed certificate, and no CA file?** Set `DB_SSL_TRUST_SERVER=true` instead of `DB_SSL_CA_FILE`. The installer reads the
  certificate the server shows, prints it, and trusts exactly that one. Compare the fingerprint with your database
  administrator: nothing else checks that it is the right server. When the server gets a new certificate, OL-Hub refuses it
  until you run `./install.sh install` again. The CA file is the better choice when you can get it.
- **New password, or a new CA?** Give it once: `DB_PASSWORD='...' ./install.sh install`. It is checked first, then everything that
  uses it restarts. After an upgrade from 3.x that includes the Keycloak of 3.x when it is still in use.
- The bundled Keycloak uses the same database (schema `keycloak`).
- An existing install cannot be moved to another database by a re-run.

## Your own Keycloak

The installer never gets administrator access to your Keycloak and never changes it. It checks it, and tells you what to set.

1. Your Keycloak must answer under `/auth`: `https://sso.example.com/auth`. OL-Hub always calls it there. A Keycloak at `/`
   needs `KC_HTTP_RELATIVE_PATH=/auth`, or a proxy that publishes it under `/auth`. Tested with Keycloak 26.8.
2. Answer "yes" to "Use your own Keycloak?", or set `KEYCLOAK_URL` in `install.conf`.
3. **No realm `ol-hub` yet:** the installer writes `generated/realm-ol-hub.json`, waits, and checks again. In your Keycloak: *Realm
   drop-down > Create realm*, select the file, *Create*. It holds the clients, the roles and the administrator `ol-hub`, with this
   install's addresses and secrets. Delete the file afterwards.
   **The realm is there:** give the secret of its client `hub-client` (Clients > hub-client > Credentials) when asked, or once as
   `read -rs KEYCLOAK_CLIENT_SECRET; export KEYCLOAK_CLIENT_SECRET`, paste it, Enter, then `./install.sh`.
4. The installer continues when the realm answers and the secret is right. Everything else it lists with the fix.

**What you do by hand, in short:**

| Your case | In Keycloak |
|---|---|
| Keycloak installed by this installer | nothing |
| Upgrade, Keycloak that 3.x installed | before: nothing. After: `./install.sh sync-keycloak` once. It shows what 4.x needs and adds it after your yes. Until then sign-in works, but the Team page and changing a password can fail |
| New install, your own Keycloak | import the realm file, then delete it |
| Upgrade, your own Keycloak | **before** the upgrade: the steps [below](#upgrade-with-your-own-keycloak-step-by-step) |
| Later: an app with its own address added, your own Keycloak | add its redirect URI to `hub-spa` |

#### Upgrade with your own Keycloak, step by step

Do this days before the upgrade. 3.x keeps running, and you use its realm `ol-hub`: do not make a new one.

1. **See what is missing.** `./install.sh check-keycloak -n <namespace of 3.x>` changes nothing and names each missing setting. It looks at
   the apps in `install.conf`. Nothing missing: you are done.
2. **Open your Keycloak's admin console** as an administrator, and choose realm `ol-hub`.
3. **Only if it says "hub-client cannot sign in":** *Clients > hub-client > Credentials*, copy the client secret (do not regenerate it), and
   give it to the check and to the upgrade: `read -rs KEYCLOAK_CLIENT_SECRET; export KEYCLOAK_CLIENT_SECRET`. 3.x signs people in even
   with a wrong secret; 4.x does not start with one.
4. **Only if it says "administration calls (401)":** *Clients > hub-client > Client scopes > Add client scope*, mark
   `kc-admin-api`, *Add > Default*. Without it the Team page and changing a password fail.
5. **Only if it names an address:** *Clients > hub-spa > Settings > Valid redirect URIs*, add it, *Save*. Keep the lines that are there.
   `ol-code`, `ol-terminal` and `ol-dataiq-batch` have their own address.
6. **Run the check again** until it says "Keycloak has everything OL-Hub needs". Then upgrade.

If settings are still missing, the upgrade tells you and asks before it stops 3.x.

#### What the check looks at

Check at any time, also before an upgrade or after adding an app: `./install.sh check-keycloak`. It signs in only as OL-Hub's own client and
changes nothing. If Keycloak does not let that client see a setting, it says "could not check" and where to look yourself. With `KEYCLOAK_URL`, the installer sends secrets only when this computer trusts the certificate there. For a private CA, set `KEYCLOAK_CA=<file.pem>` in `install.conf`. It looks at:

| Setting | Why |
|---|---|
| `hub-client`: secret, service account | OL-Hub reads and manages users with it |
| `hub-client`: scope `kc-admin-api` | Keycloak 26.8 refuses administration calls without it (Team page, change password) |
| `hub-spa`: Valid redirect URIs for OL-Hub and each app with its own address | without it, sign-in ends with "Invalid parameter: redirect_uri" |
| `hub-spa`: mapper for `ol-tenantId` | puts the tenant into the token |
| Unmanaged attributes: Enabled | or Keycloak drops the users' `ol-tenantId` |
| User id `9a780e8b-ba98-4f0c-8424-4e4cc27b1f67` with `ol-tenantId` | the built-in administrator of OL-Hub |

The sign-in page is your Keycloak's own: the OpenLegacy theme is only in the OpenLegacy Keycloak image.

---

## For the cluster administrator

The installer is made for clusters that are locked down. Nobody needs to be cluster administrator to run it.

| What | What OL-Hub needs |
|---|---|
| Rights | Role `edit` (or `admin`) in **one** namespace. The namespace may be created for the user beforehand. Nothing outside it is created or changed: no cluster roles, operators, custom resources or security context constraints |
| Pod security | The default `restricted-v2` constraint. Every pod says so itself: not root, no privilege escalation, all capabilities dropped, seccomp `RuntimeDefault`, no service account token. It fits Pod Security level `restricted` |
| Quotas, limit ranges, admission policies | Before anything is installed, everything is sent to the cluster as a dry run, and the total, with the short database job of OL-Hub, is compared with the quota. A refusal is shown with the plan. When a quota demands CPU limits, each container gets 1 CPU (`CPU_LIMIT`) |
| Network inside the cluster | The parts of OL-Hub talk to each other, and the router reaches them. When the namespace blocks this by default, the installer adds two network policies: `ol-hub-internal` and `ol-hub-from-router`. If the user may not, it writes them to `generated/network-policies.json` for you. `NETWORK_POLICIES=true` always adds them, `false` never |
| Outgoing network | Only what you use: your own PostgreSQL and Keycloak, and the systems behind your APIs. The installer does not open these. Images come from `public.ecr.aws`, or from your registry (`IMAGE_REGISTRY`, `IMAGE_PULL_SECRET`) |
| Computer that runs the installer | Reaches the API of the cluster and the addresses of OL-Hub (HTTPS). `HTTPS_PROXY` and `NO_PROXY` are respected |
| Volumes | `ReadWriteOnce`, from the default storage class or `STORAGE_CLASS` |

Good to know for a security review: the Routes end TLS at the router (`edge`) and use the certificate of the router. The root file
system of the containers is writable. The secrets are normal OpenShift secrets of the namespace.

## Every day

`./install.sh` without a command shows a menu of all of this.

```sh
./install.sh status                         # is everything running and answering? licence, addresses (exit code 1 = something is wrong)
./install.sh credentials                    # passwords and addresses; save them in an encrypted file
./install.sh add ol-next ol-coreiq          # add apps (and the apps they need); OL-Hub, Keycloak and PostgreSQL are not reinstalled
./install.sh remove ol-coreiq               # take an app out; its data is kept (and OL-Hub stops accepting CoreIQ's RBAC key)
./install.sh remove ol-coreiq --purge       # ...and delete its data
./install.sh stop | start                   # stop everything (data kept) / start it again
./install.sh restart [ol-hub]               # everything, or one part
./install.sh logs [ol-hub]                  # watch the logs
./install.sh activate-license new.jwt       # add or replace the master licence
./install.sh install                        # apply changed settings, upgrade the images, repair
./install.sh check-keycloak                 # does Keycloak have every setting OL-Hub needs? changes nothing; also before an upgrade
./install.sh sync-keycloak                  # re-apply the sign-in settings (Keycloak in the namespace)
./install.sh set-secret <app> KEY=VALUE     # set one key of the app's secret, then restart the app
./install.sh uninstall                      # remove OL-Hub and the apps; volumes and secrets are kept (install brings them back)
./install.sh uninstall --purge              # delete ALL data and passwords in the namespace too
./install.sh help                           # every command
```

Options: `-c <file>` other settings file, `-n <namespace>` other namespace, `-y` no questions, `--dry-run` only write the
manifests. `HELM_TIMEOUT=30m ./install.sh install` for slow nodes (default 15m per part).

- **Upgrade:** use a newer version of this installer (or change the lines in `images.conf`), then `./install.sh install`. It
  refuses to put an older OL-Hub or Keycloak on a database that a newer one has used.
- **Re-runs are safe.** Installed apps always stay installed and switched on, whatever `APPS` says (use `remove`).
  `remove` refuses to remove an app another installed app needs. Volumes keep their size and storage class.
- **`add` and `remove` keep the running images.** Only a newly added app comes from `images.conf`.
- **Uninstall touches only what this installer made.** Other Helm releases and volumes in the namespace stay.
- **ol-integration's volume** (`ol-integration-data`, tenant artifacts): on a 4.x install made before it existed, the next
  `./install.sh install` copies the files from the running pod onto the volume (kept in `generated/carry/` until they are there).
- **Back up** the database **together with the secrets** and the `ol-integration-data` volume (tenant artifacts the
  database points to: generated services, projects, exports). The encryption keys in the secrets are needed to read the data.

---

## Configuration

`install.conf` (written by the first run; template: `install.conf.example`). Everything except `NAMESPACE` is optional:

| Variable | Default |
|---|---|
| `NAMESPACE` | asked (`ol-hub`); created if missing |
| `APPS` | asked (a list to mark) |
| `APPS_DOMAIN` | asked from the cluster (a normal user may do that, once the namespace exists) |
| `HUB_HOST`, `KEYCLOAK_HOST` | `ol-hub-<ns>.<domain>`, `keycloak-<ns>.<domain>` |
| `STORAGE_CLASS` | cluster default |
| `MASTER_LICENSE_FILE` | none: the master-licence key (JWT) from OpenLegacy |
| `TENANT_ORGANIZATION`, `TENANT_CONTACT`, `TENANT_ID` | `OpenLegacy`, `ol-hub`, `4a6bfc5d-3bae-45a3-99b9-d1e255875adb` |
| `HUB_ADMIN_EMAIL` | `admin@openlegacy.com`: email of the Keycloak admin user `ol-hub` (set again on every `sync-keycloak`; empty = none) |
| `EXTRA_REDIRECT_URIS` | none |
| `DB_HOST` … `DB_PASSWORD`, `DB_SSL`, `DB_SSL_CA_FILE`, `DB_SSL_TRUST_SERVER` | the PostgreSQL in the namespace; see [Your own PostgreSQL](#your-own-postgresql) |
| `KEYCLOAK_URL`, `KEYCLOAK_CLIENT_SECRET`, `KEYCLOAK_INTERNAL_URL`, `KEYCLOAK_CA` | the Keycloak in the namespace; see [Your own Keycloak](#your-own-keycloak) |
| `KEYCLOAK_MANAGE` | `auto`: the installer changes the realm only in a Keycloak it installed itself. After an upgrade from 3.x it only checks. `true`: add missing settings on every run. `false`: never |
| `UPGRADE_BACKUP` | `true`: back up the database before an upgrade from 3.x |
| `CHECK_ROOM` | `true`: before an upgrade from 3.x stops the old OL-Hub, ask the cluster whether its nodes have room for the new pods |
| `IMAGE_REGISTRY` | none: your registry with a copy of the images |
| `IMAGE_PULL_SECRET` | none: the name of a registry secret in the namespace |
| `CPU_LIMIT` | none; `1` per container when a quota of the namespace demands CPU limits |
| `NETWORK_POLICIES` | `auto`: added where the namespace blocks incoming traffic by default |
| `OL_INTEGRATION_RBAC` | `auto`: who answers RBAC with OL-Integration attached, by OL-Hub version. **OL-Hub 4.0.3 and earlier: `legacy`** (OL-Integration's `data_<tenant>` is the authority). **OL-Hub 4.0.4 and later: `hub`** (OL-Hub is the authority; OL-Integration hands its rows over once, OL-Hub gets `OL_GROUP_EVENTS_ENABLED=true`, and `install.sh` generates `OL_INTEGRATION_RBAC_APP_KEY` and the matching `OL_RBAC_APP_KEYS=ol-integration=<key>` in `ol-hub-secrets`; OL-Integration 4.0.5 and later do not start without the key). `auto` reads the version from the `IMAGE_HUB` tag (a tag without a version counts as `hub`). The installer warns when the OL-Hub and OL-Integration versions do not fit together here. Moving an attached install from 4.0.3 to 4.0.4+ hands RBAC over to OL-Hub for good: back up the database first. It also picks where CoreIQ reads a user's tenant roles: `hub` = OL-Hub's auth-service, `legacy` = `/backend`. At `hub` CoreIQ runs with OL-Hub's platform features, so `install.sh` generates `OL_COREIQ_RBAC_APP_KEY` and binds `coreiq=<key>` in `OL_RBAC_APP_KEYS` too, and CoreIQ registers its own RBAC resource types; its `/api/admin/*` then needs the `coreiq:admin` grant as well as the admin passkey. That needs a CoreIQ build of 2026-12-10 or later: `1.7.13-onprem` (`images.conf`) has it, `1.7.11-onprem` registers nothing. On `auto`, CoreIQ is held back whenever the `IMAGE_HUB` tag carries no `x.y.z` (`latest`, a digest, a build hash): OL-Integration still follows the "counts as current" rule, because an OL-Hub in the wrong posture refuses to start, but a wrong guess for CoreIQ would quietly lock its admin, so it stays standalone until you set `OL_INTEGRATION_RBAC=hub`. CoreIQ's per-tenant AI-settings read from OL-Hub is not wired on this installer (OL-Hub's internal port 9098 is not published); CoreIQ falls back to its own settings. **CoreIQ works with and without OL-Integration.** OL-Hub 4.0.4 and 4.0.5 answer CoreIQ only with OL-Integration installed, so without it CoreIQ runs standalone there: its admin area needs the admin passkey only, and grants made in OL-Hub do not limit who can use its catalogs. From OL-Hub 4.0.6 it uses OL-Hub's grants in both cases: after that upgrade, users see only the catalogs granted to them. `add ol-integration` and `remove ol-integration` switch an installed CoreIQ; after any other change (`OL_INTEGRATION_RBAC`, `IMAGE_HUB`) run `install` |
| `IMAGE_*` | `images.conf` |

**Images and tags:** `images.conf` has one line per component (current tags on public.ecr.aws).
- **Copy them to your registry:** `./install.sh mirror-images`.
- **See them:** `./install.sh list-images` shows what the installer will use, `./install.sh status` what runs now.
- **Change one:** put its line in `install.conf`, which wins over `images.conf`, and run `./install.sh install`:
  `IMAGE_OL_NEXT=public.ecr.aws/openlegacy/hub/ol-next:<tag>`, or by digest: `…/coreiq@sha256:…`. With `IMAGE_REGISTRY` set, keep
  `public.ecr.aws/` in the line: the installer puts your registry there. Copy the new image first (`mirror-images` includes it).
- **Go back to the installer's tag:** delete the line. Do that when you get a newer installer, or the old tag stays.
- An older OL-Hub or Keycloak than the one that runs is refused.

The plan at the start of `./install.sh install` shows the version of OL-Hub, Keycloak and every app: the one that runs now
when it changes, and the installer's own one when `install.conf` sets another.

`IMAGE_PULL_POLICY=Always` by default, because tags are re-pushed under the same name.

**Old names:** `termiq`, `dataiq`, `dataiq-batch`, `coreiq`, `atomiq` and the old `IMAGE_TERMIQ`-style
variables are still accepted. Deployments, pods and Routes are named after the app (`ol-coreiq-…`).
Services keep their old names (`coreiq`, `olspec`, `dataiq-service`…) because the OL-Hub gateway and the
other apps address them. Secrets keep their old names too (`coreiq-secrets`…). An install made before the
rename keeps its Helm release names and its PVCs (`dataiq-data`, `olspec-data`). The next `./install.sh`
scales the old Deployment down and replaces it with the `ol-` one.

---

## Apps

| App | Service → port | Probe | In the OL-Hub shell | Own Route |
|---|---|---|---|---|
| ol-integration | `ol-integration` 80 → 8080, 9095 | `/health` | `/backend`, designer remote | – |
| ol-termiq | `ol-termiq` 80 → 8094 | `/health` | `/remotes/termiq` | – |
| ol-dataiq | `dataiq-service` 80 → 9092 | `/health` | `/remotes/dataiq` | – |
| ol-dataiq-batch | `dataiq-batch` 80 → 8089 | `/actuator/health` | – | yes ("View job" link) |
| ol-next | `ol-next` 80/8080 → 8080 | `/api` | `/remotes/ol-next` | – |
| ol-agent-runtime | `ol-agent-runtime` 3230 → 3230 | `/healthz` | – (in-cluster only) | – |
| ol-spec | `olspec` 80 → 3008 | `/health` | `/remotes/olspec` | – |
| ol-code | `ol-code` 80 → 9091 | `/health` | `/remotes/olcode` | yes (standalone SPA) |
| ol-terminal | `ol-terminal` 80 → 9093 | `/health` | loaded from its own Route | yes |
| ol-coreiq | `coreiq` 80 → 8090 | `/health` | `/remotes/ol-coreiq` | – |
| ol-atomiq | `atomiq` 80 → 8091 | `/health` | `/remotes/ol-atomiq` | – |

Dependencies: every app works alone in OL-Hub, except `ol-dataiq-batch`, which needs `ol-dataiq`: adding it adds DataIQ, and
removing DataIQ removes it. `ol-termiq` and `ol-dataiq` use `ol-integration` when it is installed; the installer sets this up when
you add or remove it. Without it, DataIQ keeps its connections itself and hides modules, projects and assets, and TermIQ cannot create
projects in OL-Integration. **DataIQ has one list of connections at a time:** with `ol-integration` it shows the ones of OL-Integration, and
connections made in DataIQ before are kept, but not shown. Without `ol-dataiq-batch`, DataIQ hides its batch pages. `ol-spec` runs its AI turns on `ol-agent-runtime`: without it OL-Spec starts, but AI runs
fail. The two share the token in `ol-agent-runtime-secrets`. Who answers RBAC with `ol-integration` installed depends on the OL-Hub version: see `OL_INTEGRATION_RBAC` under
[Configuration](#configuration).

Env, volumes and secrets per app are in `apps/<app>.yaml` (comments name the runbook each value comes from).
To add an app, add one values file, one line in `images.conf` and its catalog entry in `lib/common.sh`
(and its OL-Hub switch in `charts/ol-hub/values.yaml` → `integrations`).

---

## What the installer does

1. **Secrets:** created once, never overwritten (a re-run only adds missing keys; see [Secrets](#secrets)). On an upgrade from
   3.x the encryption, signing and client secrets are taken over from the old install.
2. **PostgreSQL 17**, or a check of your own database, then schema `keycloak`.
3. **Keycloak:** imports realm `ol-hub` on first start from `charts/ol-keycloak/files/realm-ol-hub.json`. Your own: checked before
   OL-Hub is installed. From 3.x: left as it is.
4. **OL-Hub:** a pre-install/pre-upgrade Job runs the image's `migrate` mode (OL-Hub schemas), then OL-Hub starts
   (`GET /health` on 8080). Then the tenant row, the sign-in settings (below; or the check) and the master licence.
5. **Apps:** one Helm release per app from the universal chart `charts/ol-app` + `apps/<app>.yaml`. They start
   after the tenant exists, so the apps that migrate a schema per ACTIVE tenant at start do it right away.
6. **OL-Hub again**, with each new app switched on (`<APP>_URL` + `<APP>_HOST/PORT`). An app is switched on the first
   time only once it is Ready. After that it stays on while it is down. The shell still loads with one app down; only that
   app fails to open. (With an OL-Hub 4.0.3 or earlier the licence is activated after this step.)

## Keycloak: realm `ol-hub` and the `hub-spa` redirect URIs

The realm template is the realm a working install runs, stripped of everything install-specific: no signing
keys (each install generates its own), no client secrets, no users, no IDs. It carries a user profile with
unmanaged attributes enabled. Two values are Keycloak placeholders, resolved from the pod env at import time,
so the ConfigMap stores no secret:

- `hub-client` secret = `${KEYCLOAK_MANAGEMENT_CLIENT_SECRET}` (secret `ol-hub-secrets`; OL-Hub uses the same
  value to manage users)
- `hub-spa` first redirect URI = `${HUB_SPA_REDIRECT_URI}` (`https://<hub host>/*`)

This section is about the Keycloak in the namespace that this installer made; for the others the installer only looks
([your own](#your-own-keycloak), [from 3.x](#upgrade-from-3x)).

The import happens only once (an existing realm is never overwritten). On **every** run `install.sh` then
syncs the realm with `kcadm` inside the Keycloak pod (`./install.sh sync-keycloak` does just this step):

| Setting | Value |
|---|---|
| `hub-spa` → Valid redirect URIs | `https://<hub host>/*`, plus `https://<route>/*` of every installed app with its own Route (`ol-code`, `ol-terminal`, `ol-dataiq-batch`), plus `EXTRA_REDIRECT_URIS`. Existing URIs are kept (union). |
| `hub-spa` → Web origins | `+` (= every redirect URI's origin) |
| User profile → Unmanaged attributes | `Enabled`. Otherwise Keycloak silently drops `ol-tenantId`, `ol-company` and `ol-fullname` |
| `hub-client` → Client scopes | `kc-admin-api` added. Keycloak 26.8 refuses Admin REST API calls without it (401), and OL-Hub makes all its user and role reads with `hub-client`, so changing a password fails with "Check your current password". New realms get it from the realm file; this adds it to realms imported before. |
| User `ol-hub` (id `9a780e8b-ba98-4f0c-8424-4e4cc27b1f67`) | **The built-in admin.** OL-Hub (`auth.tenant_user_role`) and OL-Integration (`data_<tenant>.user_role`) seed exactly this id as admin of the default tenant, so the user must have it. It is created by Keycloak partial import, the only admin API that keeps an id. Email `HUB_ADMIN_EMAIL`. `ol-tenantId` = the tenant and `ol-company` = its organization; the `hub-spa` mappers copy them into every token (`https://ol.tenants/tenantId`). The admin role rows are ensured as well. Password: secret `ol-hub-admin-user`. |

To do the same by hand in the admin console, open realm `ol-hub` → Clients → `hub-spa` → Settings. Under
*Valid redirect URIs*, add `https://<host>/*` for the OL-Hub route and every app route a browser opens. Set *Web origins* to `+`.

How login works: the browser signs in at the Keycloak route, so tokens carry
`iss = https://<keycloak host>/auth/realms/ol-hub`. The apps that compare the issuer (OL-Next, OL-Spec) get exactly
that value as `KEYCLOAK_ISSUER`. Every app fetches the signing keys in-cluster from `https://hub-enterprise-keycloak/auth`
(self-signed, trust-all).

## Tenant and master licence

The installer does this the same way as the official on-prem bundle (`ol-hub/ops/onprem/install.sh`) and OL-Hub:

1. **Tenant: always, no input needed.** A fresh OL-Hub creates no tenant and has no route to create one. So,
   right after the OL-Hub migration, and only when the database has no ACTIVE tenant yet, the installer inserts the ACTIVE `operational.tenant` row by SQL, with id
   `4a6bfc5d-3bae-45a3-99b9-d1e255875adb`, the built-in tenant. At boot, OL-Integration seeds that tenant's
   admin (Keycloak user `ol-hub`, id `9a780e8b-…`) in `data_<tenant>` for every ACTIVE tenant, which is why the
   row must exist before any app starts. The realm sync then creates user `ol-hub` and its admin role.
2. **Master licence: activated through OL-Hub**, right after OL-Hub answers (OL-Hub 4.0.3 and earlier: after the apps, once
   the admin role resolves). The installer calls `PUT /backoffice/api/v1/tenants/<id>/license {"license": "<JWT>"}` as `ol-hub`,
   the same call as the shell's licence screen. OL-Hub verifies the OpenLegacy signature, refuses expired and
   non-MASTER licences, and stores the licence itself, with the expiry truncated to the day as every app's licence check expects.

| Input | Setting | Notes |
|---|---|---|
| Master-licence key | `MASTER_LICENSE_FILE` | A JWT signed by OpenLegacy (RS256, `licenseType: MASTER`), saved to a file. Without it the tenant exists but is unlicensed: activate it in OL-Hub, or run `./install.sh activate-license <file>` |
| Organization | `TENANT_ORGANIZATION` | default `OpenLegacy`; also the `company` claim in the admin's token |
| Contact person | `TENANT_CONTACT` | default `ol-hub` |
| Tenant id | `TENANT_ID` | Default `4a6bfc5d-3bae-45a3-99b9-d1e255875adb` (keep it). The licence's own `tenantId` does not have to match, because OL-Hub ties tenant and licence by licence id |

- Re-running is safe. One licence belongs to one tenant: a licence already stored for another tenant is refused.
- Licence rows written by earlier installer versions (expiry not day-truncated) are replaced by OL-Hub's own.
- Keep the licence file out of git; `.gitignore` covers `*.jwt`.

## Secrets

All secrets are in the install namespace, generated by `install.sh`. `./install.sh credentials` shows the ones people need:

| Secret | Keys | Used by |
|---|---|---|
| `ol-db` | `OL_DB_TYPE` `OL_DB_HOST` `OL_DB_PORT` `OL_DB_NAME` `OL_DB_USER` `OL_DB_PASSWORD` | Postgres, Keycloak, OL-Hub and every app (`envFrom`; ol-dataiq-batch maps them to its own names) |
| `ol-hub-secrets` | `OL_HUB_ENCRYPT_SECRET` `OL_HUB_PK_API_KEY_SIGN` `OL_INTERNAL_SERVICE_SECRET` `KEYCLOAK_MANAGEMENT_CLIENT_SECRET` | OL-Hub, OL-Integration, Keycloak (`hub-client`) |
| `ol-keycloak-admin` | `username` `password` | Keycloak master admin (only the Keycloak this installer made; from 3.x: secret `hub-enterprise-keycloak`) |
| `ol-hub-admin-user` | `username` (`ol-hub`) `password` | the built-in admin `ol-hub` |
| `<app>-secrets` | per app: encryption keys, admin passwords, `api-key` (dataiq-batch) | ol-code, ol-terminal, ol-coreiq, ol-atomiq, ol-dataiq, ol-dataiq-batch |
| `ol-agent-runtime-secrets` | `AGENT_RUNTIME_TOKEN` | ol-agent-runtime and ol-spec (bearer token on the AI turns) |

The encryption keys (`OL_HUB_ENCRYPT_SECRET`, `SETTINGS_ENCRYPTION_KEY`, `CREDENTIAL_ENCRYPTION_KEY`,
`db-encryption-secret`) protect data stored in the database. Back them up with the database and never rotate them in place.
To set one key afterwards (this restarts the app), run `./install.sh set-secret <app> KEY=VALUE`.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `'jq' is required` in Git Bash, after you installed it | open a new Git Bash window: an open one does not see new programs |
| `bash 4+ is required` | bash 3 (macOS default): `brew install bash`, then run `install.sh` with the new bash |
| `helm 4 or newer is required` / `This is not an OpenShift cluster` | update Helm; `oc login` to the OpenShift cluster, not a plain Kubernetes context |
| Licence activation fails with HTTP `000` | the workstation cannot reach OL-Hub/Keycloak Route over HTTPS (proxy, VPN, DNS). Fix access and run `./install.sh activate-license` |
| The installer waits: `not scheduled: … Insufficient memory` | not enough free CPU/memory on any worker (see [Hardware sizing](#hardware-sizing)) or no default StorageClass: `oc -n <ns> describe pod <pod>` |
| `no node has room for …` | An upgrade from 3.x stopped before the old OL-Hub was touched: the nodes have too little free CPU or memory for the new pods. Stop something else, add a node, or select fewer apps, then run it again |
| `the upgrade of … from 3.x is not finished` | The upgrade stopped half-way. `./install.sh status` shows what runs, `./install.sh install` continues |
| `the cluster cannot get this image` / `ImagePullBackOff` | the image is not reachable from the cluster, the pull secret is wrong, or that version does not exist. The installer checks this before it changes anything: [copy the images to your registry](#cluster-without-internet) |
| Changing a password fails with "Check your current password" although it is right; the OL-Hub log shows `POST /auth-service/api/v1/users/password/change 401` | `hub-client` lacks the `kc-admin-api` scope (Keycloak 26.8), so Keycloak answers every Admin API call 401: `./install.sh sync-keycloak` |
| App answers 401 with a valid session | Issuer or JWKS: check the app's `KEYCLOAK_*` against the Keycloak section; `./install.sh sync-keycloak` |
| App answers 403 "Tenant not found or inactive" / licence not valid | No tenant (set `MASTER_LICENSE_FILE`, `./install.sh create-tenant`), the user is not linked to it (`./install.sh sync-keycloak`), or the licence is past expiry + grace |
| OL-Hub / OL-Integration show a licence pop-up; OL-Hub log `Could not resolve the tenant role for user=…` (503) | The signed-in user has no admin role in the tenant: sign in as `ol-hub` (the built-in admin), keep `TENANT_ID` at the default, `./install.sh sync-keycloak` |
| `licence … is already stored for tenant …` | That licence was used for another tenant. Set `TENANT_ID` to the id shown to re-run for that tenant. A new tenant needs its own licence |
| Login redirect error "Invalid parameter: redirect_uri" | The page's origin is not in `hub-spa`: `./install.sh check-keycloak` names the address. Then `./install.sh sync-keycloak`, or add it in your own Keycloak. Other addresses: `EXTRA_REDIRECT_URIS` |
| `the rules of the cluster do not allow …` / `the quota of namespace … is too small` | Nothing was installed yet. If the quota fills up later, the installer waits and says so: it goes on by itself once the quota is raised. Give the list to your cluster administrator: [For the cluster administrator](#for-the-cluster-administrator) |
| `the database's certificate is not from a public authority` / OL-Hub APIs answer 500 `SSL handshake failed` | `DB_SSL_CA_FILE` or `DB_SSL_TRUST_SERVER`: [Your own PostgreSQL](#your-own-postgresql) |
| `the cluster cannot use the database …` | The pods cannot reach your PostgreSQL, or it refuses the user: firewall from the cluster's nodes, host name, `pg_hba.conf` |
| `pods in … cannot open https://…` | The way out of the namespace to your Keycloak is closed (network policy, egress firewall, DNS), or pods need another address: `KEYCLOAK_INTERNAL_URL` |
| `client hub-client cannot sign in with the secret OL-Hub has` | Give the secret from your Keycloak (*Clients > hub-client > Credentials*) once: `read -rs KEYCLOAK_CLIENT_SECRET; export KEYCLOAK_CLIENT_SECRET`, paste it, Enter, then `./install.sh install` |
| `these are your own, but use OL-Hub's tables` | Going back to 3.x would remove your own views: see [Upgrade from 3.x](#upgrade-from-3x) |
| `KEYCLOAK_URL: … must be https://<host>/auth` | Your Keycloak answers at `/`. See [Your own Keycloak](#your-own-keycloak) |
| `… would put the older … on the same database` | This installer is older than the installed OL-Hub: use the newer one |
| `/remotes/<app>/` 404 | App not switched on in OL-Hub (it was not Ready at its first install): re-run once it is |
| `/remotes/<app>/` 502 | The app's pod is down: `oc -n <ns> logs deploy/<app>` |
| A release times out | `oc -n <ns> get events --sort-by=.lastTimestamp`; then re-run (idempotent). `HELM_TIMEOUT=30m ./install.sh` for slow nodes |

## Known limits

- **One pod per part**: no high availability. An upgrade or a node drain interrupts OL-Hub for a minute or two.
- **Routes** use the certificate of the cluster's router. For your own host name with your own certificate, set `HUB_HOST` and
  `KEYCLOAK_HOST` and have that name covered by the router's certificate.
- **Your own Keycloak** must be served under `/auth`, and is used at its own address: `https://<hub>/auth` does not lead to it.
- **Keycloak** is pinned once, by `IMAGE_KEYCLOAK` in `images.conf` (`openlegacy-keycloak:26.8.2`). Keycloak does not
  support downgrades: never install an older version over an existing realm database. The release zip from the
  ol-hub repository takes its version from that repository's `ops/onprem/versions.env`; see `VERSION` in the zip.
- OL-Hub image must include the gateway route of every app you install (`ol-hub:4.0.0-onprem` from 2026-10-21 has all of them; an earlier build lacked AtomIQ and CoreIQ). `./install.sh status` lists every `/remotes/...` with its HTTP code.
- AtomIQ `1.5.3-onprem`'s app switcher shows six apps until the image is rebuilt with the enterprise-edition fix
  (atomiq #69). The default is now `4.0.1-onprem`.

## Layout

```
install.sh            entry point: menu, install, status, ... (./install.sh help)
install.cmd           starts install.sh from PowerShell, the Command Prompt or a double-click (Windows)
guide.html            interactive guide: open it in a browser, works offline
install.conf.example  settings template
images.conf           image per component
lib/                  windows.sh (Git Bash), ui.sh (messages, questions), menu.sh, picklist.sh, common.sh (settings, app catalog), cluster.sh (checks),
                      secrets.sh, db.sh, keycloak.sh, tenant.sh (tenant, licence), legacy.sh (upgrade from 3.x), credentials.sh, carry.sh
charts/ol-postgres    PostgreSQL 17
charts/ol-keycloak    Keycloak + realm ol-hub template (files/realm-ol-hub.json)
charts/ol-hub         OL-Hub + embedded gateway + migration hook; per-app OL-Hub switches ("integrations"); Service name of 3.x
charts/ol-app         universal chart for every optional app
apps/<app>.yaml       one values file per app
generated/            rendered values, backups, realm file (never committed)
IMAGE-CONTRACT.md     what each image must provide (for the build pipelines; not shipped in the release zip)
```

Env, probes and ports come from the apps' on-prem runbooks and a working install (as of 2026-10-16).
The ol-hub repository carries this installer as `ops/openshift-installer/`; its release tags publish it as
`ol-hub-installation/<version>/ol-hub-openshift-installer.zip` on the download portal, with `IMAGE_HUB`
and `IMAGE_KEYCLOAK` stamped to that release (see `VERSION` in the zip).
