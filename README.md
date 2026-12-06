# Webgeeks infra: Vikunja + n8n on Oracle

Code version of the "Webgeeks VPS: Vikunja + n8n secure setup" doc. `setup.sh` does Steps 0B–9 on the server. A few steps stay manual, because they happen in a browser or need a decision.

## Before running (manual, once)

1. **Oracle console (Step 0A):** create the A1 instance (2 OCPU, 12 GB, 200 GB boot volume, Ubuntu 24.04) and allow TCP 80, TCP 443, UDP 443 in the subnet's Security List.
2. **Cloudflare (Step 3):** A records `tasks` and `n8n` → the instance's public IP, DNS only (grey cloud).

## Run

```bash
ssh ubuntu@<public-ip>
git clone git@github.com:webgeeks-pl/infra.git && cd infra   # or scp the folder
cp setup.conf.example setup.conf && nano setup.conf
# put keys/michal.pub and keys/jakub.pub in place
# optional, when rebuilding: decrypt the old .env from team-secrets to ./secrets.env
sudo ./setup.sh
```

The script lists what's left at the end. Then, in a **new** terminal, check you can log in as your own user. The `ubuntu` user is locked out of SSH after the first run.

When DNS points at the server:

```bash
sudo ./setup.sh --only stack --start
```

This starts everything with n8n locked to your current IP (everyone else gets 403). Then:

1. Open n8n from the same network, create the owner (shared Webgeeks email), turn on 2FA.
2. `sudo ./setup.sh --unlock-n8n`
3. Create the Vikunja accounts from the command line (public sign-up is always off). The script prints the exact commands, e.g.
   `cd /opt/stack && docker compose exec vikunja /app/vikunja/vikunja user create -u michal -e <email>`
4. Log in to Vikunja and turn on 2FA for each account.

When rebuilding with a restored n8n database, the owner already exists: run `--unlock-n8n` straight after `--start`.

`secrets.env` is shredded right after it's imported, so a decrypted copy never stays in the repo folder.

## Re-running

Every stage checks before it changes anything, so it's safe to run again: after fixing a TODO, after changing `setup.conf`, or on a new server. Run single stages with `--only`, e.g. `--only keepalive` or `--only backup`.

Stages: `preflight packages users ssh firewall docker keepalive stack backup` (+ `--start`).

## Upgrading Vikunja / n8n

1. `sudo /opt/stack/backup.sh`
2. Bump the version in `setup.conf`, commit.
3. `sudo ./setup.sh --only stack --start`

## Rebuilding on a new server

Fresh instance → `secrets.env` from team-secrets → `setup.sh` → restore the latest restic snapshot (`pg_restore` both dumps, copy back `vikunja-files`) → `--start`.
