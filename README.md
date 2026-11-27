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
| `server.php`      | The web control plane: login page + console + JSON API  |
| `agent.php`       | The terminal agent: polls, runs commands, posts results |
| `config.example.php` | Configuration TEMPLATE (`agent_token` placeholder - not a secret) |
| `config.php`      | Your real configuration - you create it from the example (step 2) |
| `create_user.php` | OPTIONAL CLI helper that creates a web user (hosts with shell access) |
| `data/app.db`     | SQLite database, created on first run                   |

## Requirements

- PHP 8.1+ with the `pdo_sqlite`, `curl` and `openssl` extensions enabled.
- The agent machine needs a POSIX shell (`bash`/`sh`) - commands run through
  it. Windows is out of scope for this baseline.

## Installation

1. Copy this folder to the web host (server) and to the terminal host (the
   machine that runs the commands). They can be the same machine for a test.
2. Copy `config.example.php` to `config.php` and set a fresh, long random
   `agent_token` in it (on a host with shell access,
   `head -c 24 /dev/urandom | base64` generates one; on a shell-less web
   host, paste any long random string from a password generator). The
   shipped example file is a placeholder, NOT a secret.
3. On the web host, start the server (the built-in server is fine for the
   baseline; put it behind TLS-terminating nginx/Apache for anything else):

   ```bash
   php -S 0.0.0.0:8088 server.php
   ```

4. On the web host, create the admin account: open the site in a browser -
   the FIRST page load shows a one-time setup form (admin username +
   password >= 8 characters + confirm). Submit it and the account exists;
   the setup form locks itself from then on and the page shows the ordinary
   sign-in form. No shell access is needed for this step - it works on
   free web hosting where `php create_user.php` could not run. (The CLI
   helper stays available for hosts with shell access, or to create
   further users: `php create_user.php alice "her-password"`.)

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
- Keep `config.php` out of any public directory (the server never serves
  it; only `server.php` is an entry point). The shipped
  `config.example.php` is a template with a placeholder and carries no
  secret.
