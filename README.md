# Remote web shell (MVP, task #121)

Type a command in a web form; a terminal agent running on the target machine
polls the server, executes the command, and posts the output back. Running
commands can be killed from the web. Both sides authenticate: users sign in
to the web console with username/password, the terminal agent authenticates
to the server with a shared token.

This is a development baseline: it works end to end, but it is NOT hardened.
Run it only on trusted, internal networks.

## Layout

| File              | What it is                                              |
| ----------------- | ------------------------------------------------------- |
| `index.php`       | Web-hosting entry point: makes the bare domain serve the app |
| `setup.php`       | Forwards to the first-load admin setup (there is no separate setup script) |
| `server.php`      | The web control plane: login page + console + JSON API  |
| `agent.php`       | The terminal agent: polls, runs commands, posts results |
| `config.example.php` | Configuration TEMPLATE (`agent_token` placeholder - not a secret) |
| `config.php`      | Your real configuration - you create it from the example (step 2) |
| `.htaccess`       | Apache: DirectoryIndex, bearer-token pass-through, hides `config.php` |
| `data/.htaccess`  | Apache: blocks web access to the SQLite database        |
| `data/app.db`     | SQLite database, created on first run                   |
| `create_user.php` | OPTIONAL CLI helper that creates a web user (hosts with shell access) |

## Requirements

- PHP 8.1+ with the `pdo_sqlite`, `curl` and `openssl` extensions enabled.
- The agent machine needs a POSIX shell (`bash`/`sh`) - commands run through
  it. Windows is out of scope for this baseline.
- The WEB HOST needs no shell at all: it only serves PHP pages. A free web
  host without SSH works fine (route A below); the agent runs on your own
  machine, which does need a shell.

## Installation

Two routes - **A. free web hosting without shell/SSH** and **B. a machine
you control with shell access**. Pick the one that matches your host; both
end with the agent running on the terminal host and the console in your
browser.

### A. Free web hosting (no shell, no SSH) - e.g. InfinityFree-style hosts

1. Upload ALL the package files into the web root your hosting gives you
   (`htdocs/`, `public_html/`, `www/`, ...). Keep the file names exactly as
   shipped: `index.php` is what makes the bare domain work - without it you
   get the hosting's 404 page at `/` (this was the v2 install blocker), and
   the shipped `.htaccess` files protect `config.php` and `data/` on Apache.
2. In the hosting file manager, copy `config.example.php` to `config.php`
   and replace the placeholder with a fresh, long random token (paste one
   from a password generator). The example file itself is NOT a secret.
3. Open your domain in a browser - just `https://your-domain/`. The FIRST
   page load shows the one-time setup form (admin username + password
   >= 8 characters + confirm). `https://your-domain/setup.php` also leads
   there: there is no separate setup script, the setup lives on the main
   page and locks itself once an account exists (that page then shows the
   ordinary sign-in form).
4. On YOUR machine (the terminal host), start the agent with the SAME token
   as in step 2:

   ```bash
   php agent.php --url=https://your-domain/ --token=SECRET --interval=3 --name=lab-agent
   ```

5. Open `https://your-domain/?page=console`, sign in as the admin you
   created in step 3, type a command (e.g. `uptime && df -h`) and press Run.
   The agent claims it within its poll interval, runs it and the output
   appears in the row. Use the Kill button while a command runs: the agent
   notices the kill request within a second and terminates the process (the
   row shows `killed`).

### B. With shell access (your own server / VPS / local test)

1. Copy this folder to the web host (server) and to the terminal host (the
   machine that runs the commands). They can be the same machine for a test.
2. Copy `config.example.php` to `config.php` and set a fresh, long random
   `agent_token` in it (`head -c 24 /dev/urandom | base64` generates one).
3. On the web host, start the server (the built-in server is fine for the
   baseline; put it behind TLS-terminating nginx/Apache for anything else):

   ```bash
   php -S 0.0.0.0:8088 server.php
   ```

4. On the web host, create the admin account: open the site in a browser -
   the FIRST page load shows the one-time setup form (admin username +
   password >= 8 characters + confirm). Submit it and the account exists;
   the setup form locks itself from then on and the page shows the ordinary
   sign-in form. No shell access is needed for this step - it works on
   free web hosting too. (The CLI helper stays available for hosts with
   shell access, or to create further users:
   `php create_user.php alice "her-password"`.)

5. On the terminal host, start the agent with the SAME token as in step 2:

   ```bash
   php agent.php --url=http://your-web-host:8088/server.php --token=SECRET --interval=3 --name=lab-agent
   ```

6. Open `http://your-web-host:8088/?page=console`, sign in as the admin
   you created in step 4, type a command (e.g. `uptime && df -h`) and press Run. The agent
   claims it within its poll interval, runs it and the output appears in the
   row. Use the Kill button while a command runs: the agent notices the kill
   request within a second and terminates the process (the row shows
   `killed`).

### Hosting notes (route A)

- **The agent gets `API call failed (HTTP 401)` but the token is correct:**
  the host is stripping the `Authorization` header (CGI/FastCGI setups do
  this). The shipped `.htaccess` re-provides it on Apache hosts; if the host
  still refuses, restart the agent with `--query-token=1`, which sends the
  token as a URL parameter the server also accepts. Trade-off: the token
  then appears in the host's access logs, so use it only when the header
  route genuinely fails.
- **Host without `.htaccess` support (nginx style):** the `data/` directory
  would then be readable over the web - move the database out of it by
  setting `"data_dir" => "/path/outside/webroot"` in `config.php`.
- **A `.htaccess` directive your host rejects (500 error):** delete that
  line - only `DirectoryIndex` and the deny rules are load-bearing.
- The v2 symptom this route fixes, for the record: opening the bare domain
  404'd because the package had no `index.php`, and `/setup.php` 404'd
  because the one-time setup was never a separate script - it is the first
  page load of the main entry.

## Deploying updates (deploy.sh, task #243)

`deploy.sh` uploads a fresh clone of a chosen revision to the web host over
FTP - the shell-free update path for route A installs:

    ./deploy.sh

It ASKS for everything it needs (repo, branch or commit hash, FTP host,
username and password, target directory - each with a default: this project's
GitHub repo, `develop`, `ftpupload.net`, `htdocs`), then clones, resolves the
revision and uploads every TRACKED file. Non-interactive runs can pass flags
or `RWS_DEPLOY_*` environment variables instead (`./deploy.sh --help`).

What it guarantees:

- **FTPS by default** - the control and data channels require explicit TLS
  (`--ssl-reqd`); `--no-tls` downgrades to plaintext FTP only on request,
  `--insecure-tls` accepts self-signed server certificates.
- **Only tracked files travel** - the upload set is `git ls-files` of a fresh
  clone, so `.git/`, untracked junk and build artifacts never ride along, and
  `config.php` (never tracked since the v2 rework) is never clobbered.
- **Nothing else on the server is touched** - no deletion, no rename; files
  not present in the chosen revision simply stay as they are.
- **Credentials never rest** - the password is prompted hidden, never written
  to disk and never printed (logs and dry-run plan are redaction-safe);
  a failed upload keeps the clone and `upload-errors.log` for diagnosis and
  everything is cleaned up on success.
- **Preview first** - `./deploy.sh --dry-run` prints the full upload plan
  (file list, target URLs, TLS mode) without any network I/O.

Exit codes: 0 success, 64 usage, 65 missing tools, 66 clone failed,
67 branch/hash not found, 68 upload failed, 69 aborted by the operator,
70 internal error. The suite in `tests/shell/test_deploy.sh` pins all of it
(dry-run plan, prompt flow, real-FTP and real-FTPS end-to-end runs, negatives).

## How it works

- `commands` table: one row per submitted command
  (`queued -> running -> done|killed|error`, plus `kill_requested`,
  `output`, `exit_code`, `agent`).
- The API the agent uses (all require the bearer token):
  - `GET  /?api=claim`            - claim the oldest queued command
  - `GET  /?api=killcheck&id=N`   - ask whether command N should be killed
  - `POST /?api=result`           - deliver output + exit code
- Authentication: the web console uses PHP sessions after a
  username/password sign-in (CSRF-protected forms); the agent uses the
  shared bearer token from the `agent_token` you set in `config.php`.
- Output is capped at 100 KB per command.

## Security notes (read before exposing anything)

- Everything runs with the permissions of the agent process - anyone with
  console access can execute arbitrary commands on the terminal host. Only
  create accounts for people you trust with that.
- Use HTTPS in front of `server.php` outside localhost; the token and the
  session cookie are otherwise readable on the wire.
- The token is shared by all agents in this baseline; per-agent tokens and
  per-agent allowlists are the obvious next hardening steps.
- Keep `config.php` unreadable by the web server: on Apache the shipped
  `.htaccess` denies it; on other servers move it (and `data/`, or set
  `data_dir`) outside the web root. The shipped `config.example.php` is a
  template with a placeholder and carries no secret. Entry points are
  `index.php` / `setup.php` / `server.php` - everything else must stay
  private.
