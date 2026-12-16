# Office OS on the VPS

Office OS runs on the `trader` server (Hostinger, Mumbai) at **https://multifruit.cloud**,
reached through the existing Cloudflare tunnel. No ports are opened on the server.

```
browser ── Cloudflare ── tunnel ── nginx 127.0.0.1:8095
                                     ├─ /              page      /var/www/officeos
                                     ├─ /auth/v1/      Auth      127.0.0.1:3501  (officeos-auth)
                                     ├─ /rest/v1/      data API  127.0.0.1:3502  (officeos-rest)
                                     └─ /functions/v1/ functions 127.0.0.1:3503  (officeos-fn)
                                                 Postgres 16 cluster "officeos", port 5433
```

Secrets live only on the server in `/etc/officeos/secrets.env` (root/officeos, mode 640).

## First-time setup
1. Add `multifruit.cloud` to Cloudflare (same account as the tunnel) and switch its
   nameservers at Hostinger to the two Cloudflare gives you.
2. Copy this folder to the server and run, on the server: `sudo bash install.sh`
3. Add the two DNS records install.sh prints (CNAME `@` and `www` to the tunnel).
4. Copy the data: `sudo bash import-data.sh` (asks for the Supabase connection string).
5. From the PC: `bash vps/deploy.sh`, then test at https://multifruit.cloud

## Switch-over day
1. Tell staff to stop using the old (Google) link.
2. `sudo bash import-data.sh` again for a fresh copy of the latest data.
3. Give staff https://multifruit.cloud. Keep Supabase as it is for a few weeks as a fallback.

## Everyday
- Publish page changes: `bash vps/deploy.sh` (from the PC, Git Bash).
- Change server functions (`vps/fn/server.mjs`): copy the folder up and re-run `sudo bash install.sh`.
- Logs: `journalctl -u officeos-auth -u officeos-rest -u officeos-fn -n 100`
- Backups: nightly at 02:30 to `/var/backups/officeos` (30 days kept). Copy them off the
  server regularly too: a backup on the same disk does not survive losing the server.
- Restore a backup: `sudo -u postgres pg_restore -p 5433 -d officeos --clean <file>.dump`
