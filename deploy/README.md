# Deployment

Pushing to `main` builds the site in GitHub Actions, sends the finished build to the droplet over SSH and restarts it. If the new release doesn't respond, the droplet goes back to the previous one.

## Sharing the droplet with sportdb-mysql

Both projects run on the same Ubuntu 26.04 droplet and deploy independently, even at the same time.

| | This site | sportdb-mysql |
| --- | --- | --- |
| Domain | `solving.football`, `www.`, `assets.` | `api.solving.football` |
| Port (local only) | 3000 | 8000 |
| Service | `sportdb-react` | `sport_api` |
| Runs as | `sportdb-react` | `sportdb` |
| Deploys as | `sportdb-react-deploy` | `sportdb` |
| Files | `/srv/sportdb-react` | `/srv/sportdb` |
| Settings | `/etc/sportdb-react/env` | `.env` in each release |
| Deploy command | `sportdb-react-receive-release` | `sportdb-receive-release` |
| nginx site | `sportdb-react`, `sportdb-react-assets` | `sportdb` |

To keep it that way:

- Server-wide setup (firewall, SSH, MariaDB, nginx itself, system updates) belongs to sportdb-mysql's `deploy/README.md`. Nothing here changes it.
- Each project has its own deploy key. Don't share one between them.
- This site is limited to 512 MB of memory and is the first to be stopped if the droplet runs out, so it can't take the API or database down.
- Images come from sportdb-mysql's `/srv/sportdb/shared/site/public`, served at `assets.solving.football`. Only `.png` and `.jpg` files in `flags`, `kits`, `logos` and `venues` are public; the scraped pages and data files beside them are not. If that folder is ever replaced, run `provision.sh` again so nginx can still reach it.
- The site needs the API. While `sport_api` restarts during its own deploys, pages that show data can briefly return an error. The home page and posts keep working.

## First deploy

You need sportdb-mysql already running on the droplet, and an admin login there with `sudo`. Replace `<you>` and `<ip>` below.

1. **Create a key used only for this site's deploys**, on your machine:

   ```sh
   ssh-keygen -t ed25519 -N '' -C sportdb-react-deploy -f ~/.ssh/sportdb_react_deploy
   ```

2. **Add the site to the droplet**, from the root of this repo:

   ```sh
   ssh <you>@<ip> mkdir -p sportdb-react-setup
   scp deploy/* <you>@<ip>:sportdb-react-setup/
   ssh -t <you>@<ip> "sudo sportdb-react-setup/provision.sh solving.football '$(cat ~/.ssh/sportdb_react_deploy.pub)'"
   ```

   It checks for conflicts first and stops without changing anything if it finds one. Read any `WARNING` about images: it means a folder is missing or unreadable.

3. **Add the API key** on the droplet, with `sudo nano /etc/sportdb-react/env`:

   ```sh
   API_URL=http://127.0.0.1:8000
   API_KEY=...
   ```

   The API is on the same droplet, so the key never crosses the network.

4. **Set the GitHub secrets** on this repo's `production` environment:

   | Secret | Value |
   | --- | --- |
   | `DO_ADDRESS` | Same as in sportdb-mysql |
   | `DO_SSH_KNOWN_HOSTS` | Same as in sportdb-mysql |
   | `DO_SSH_KEY` | `gh secret set DO_SSH_KEY --env production < ~/.ssh/sportdb_react_deploy` |
   | `NEXT_PUBLIC_ASSET_URL` | `https://assets.solving.football/` |

   GitHub won't show you an existing secret. To get `DO_SSH_KNOWN_HOSTS` again, run this in the droplet's web console:

   ```sh
   for f in /etc/ssh/ssh_host_*_key.pub; do echo "<DO_ADDRESS> $(cut -d' ' -f1,2 "$f")"; done
   ```

5. **Deploy**: merge to `main`, or run `gh workflow run deploy.yml --ref main`. Then check `http://solving.football`. Images won't show until HTTPS is on.

6. **Turn on HTTPS**, on the droplet. This creates a separate certificate and leaves the API's alone:

   ```sh
   sudo certbot --nginx --redirect \
     -d solving.football -d www.solving.football -d assets.solving.football
   ```

7. **Check both**: `https://solving.football/teams` shows data and team pages show badges, and `https://api.solving.football/` returns `{"status":"alive"}`.

## GitHub settings

- Protect `main`: require a pull request and the `test_pull_request` check. Anything that reaches `main` goes live.
- In Settings → Environments → `production`, allow deployments from `main` only.
- Turn on Dependabot alerts. Node updates itself on the droplet; the npm packages don't.

## Day to day

| Task | Command on the droplet |
| --- | --- |
| Read the logs | `journalctl -u sportdb-react -f` |
| Apply a changed `env` file | `sudo systemctl restart sportdb-react` |
| Apply changes to this folder | Repeat step 2 |

Running `provision.sh` again keeps the existing `env` file and nginx config.
