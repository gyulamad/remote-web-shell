<?php
// Remote web shell - one-file installer (task #249).
//
// The shell-free installation path that replaces the deploy.sh flow: upload
// THIS FILE ALONE into the web root, open it in a browser, and it walks the
// whole install - pick the source (a GitHub branch/commit of this project or
// an uploaded zip), extract the app into the web root, write config.php with
// a freshly generated high-entropy agent_token, create the admin account,
// then disable itself so it only works on the first run. Errors show their
// details and offer the restart link; a successful install deletes the file
// (or, when the host refuses the unlink, drops install.lock and every later
// request refuses through the gate below).
//
// The installer never runs twice: the gate refuses when config.php exists
// AND a user account exists, or when install.lock exists. A PARTIAL install
// (config written, admin not yet created) resumes at the admin step and
// never re-writes config.php.
//
// Requirements: PHP 8.1+ with pdo_sqlite, curl (the GitHub source route) and
// the zip extension (ZipArchive) - the same pdo_sqlite + curl the app needs,
// plus zip for the package extraction.
declare(strict_types=1);

error_reporting(E_ALL);
ini_set('display_errors', '0'); // errors render through the honest error page, never raw

const RWS_INSTALLER_VERSION = '1';
const RWS_REPO = 'gyulamad/remote-web-shell';
const RWS_CODELOAD = 'https://codeload.github.com/' . RWS_REPO . '/zip/';
const RWS_DEFAULT_BRANCH = 'develop';
const RWS_TOKEN_PLACEHOLDER = 'CHANGE-ME-to-a-long-random-token';
const RWS_LOCK = __DIR__ . '/install.lock';

session_name('rws_install');
session_start();

// --- tiny page scaffold ------------------------------------------------------

function page(string $title, string $body, int $status = 200): never {
    http_response_code($status);
    header('Content-Type: text/html; charset=utf-8');
    header('Cache-Control: no-store');
    echo '<!doctype html><html lang="en"><head><meta charset="utf-8">'
        . '<meta name="viewport" content="width=device-width,initial-scale=1">'
        . '<title>' . htmlspecialchars($title, ENT_QUOTES) . ' - Remote web shell installer</title>'
        . '<style>body{font-family:system-ui,sans-serif;background:#1a1d21;color:#e8eaed;margin:0;padding:2rem}'
        . 'main{max-width:640px;margin:0 auto}h1{font-size:1.4rem}code,pre{background:#24282d;padding:.1rem .35rem;border-radius:4px}'
        . 'pre{padding:.75rem;overflow:auto}input,select{background:#24282d;color:#e8eaed;border:1px solid #444;border-radius:4px;padding:.45rem;width:100%;box-sizing:border-box}'
        . 'label{display:block;margin:1rem 0 .25rem}button{background:#2f6fdb;color:#fff;border:0;border-radius:4px;padding:.55rem 1.1rem;margin-top:1rem;cursor:pointer}'
        . 'a{color:#7ab0ff}.warn{background:#3d3320;border:1px solid #a08030;padding:.75rem;border-radius:4px;margin:1rem 0}'
        . '.err{background:#3d2020;border:1px solid #a03030;padding:.75rem;border-radius:4px;margin:1rem 0;white-space:pre-wrap}'
        . '.ok{background:#203d20;border:1px solid #30a030;padding:.75rem;border-radius:4px;margin:1rem 0}</style></head><body><main>'
        . '<h1>' . htmlspecialchars($title, ENT_QUOTES) . '</h1>' . $body . '</main></body></html>';
    exit;
}

/** The CSRF token of the install session; every step form carries it. */
function csrf(): string {
    if (empty($_SESSION['rws_install_csrf'])) {
        $_SESSION['rws_install_csrf'] = bin2hex(random_bytes(16));
    }
    return (string)$_SESSION['rws_install_csrf'];
}

function csrf_ok(): bool {
    return is_string($_POST['csrf'] ?? null)
        && hash_equals((string)($_SESSION['rws_install_csrf'] ?? ''), $_POST['csrf']);
}

function csrf_field(): string {
    return '<input type="hidden" name="csrf" value="' . htmlspecialchars(csrf(), ENT_QUOTES) . '">';
}

/** Whether a users row already exists in the app database (if it exists at all). */
function user_exists(): bool {
    $dbFile = data_dir() . '/app.db';
    if (!is_file($dbFile)) return false;
    try {
        $pdo = new PDO('sqlite:' . $dbFile);
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $s = $pdo->query("SELECT 1 FROM sqlite_master WHERE type='table' AND name='users'");
        if (!$s->fetchColumn()) return false;
        return (bool)$pdo->query('SELECT COUNT(*) FROM users')->fetchColumn();
    } catch (Throwable $e) {
        return false;
    }
}

/** The data dir the installer works with (the app resolves config data_dir the same way). */
function data_dir(): string {
    $custom = '';
    if (is_file(__DIR__ . '/config.php')) {
        $cfg = @include __DIR__ . '/config.php';
        if (is_array($cfg)) $custom = (string)($cfg['data_dir'] ?? '');
    }
    return $custom !== '' ? $custom : __DIR__ . '/data';
}

/** The first-run gate: a completed install, or the lock a failed unlink left behind. */
function already_installed(): bool {
    if (is_file(RWS_LOCK)) return true;
    return is_file(__DIR__ . '/config.php') && user_exists();
}

/** Renders the gate page and exits - the "only works in the first run" contract. */
function refuse_installed(): never {
    $left = is_file(__FILE__) ? '<p>This installer file (install.php) is still on the server - delete it, it can no longer run.</p>' : '';
    page('Already installed',
        '<div class="ok">This app is already installed: the configuration and an admin account exist.</div>'
        . $left
        . '<p>Open the app: <a href="index.php">the main page</a> (you will see the sign-in form). '
        . 'The agent start command with your token is in the README, installation section.</p>');
}

/** The one error exit of every step: the details plus the restart link (the task's error contract). */
function fail(string $stepTitle, string $details): never {
    page($stepTitle . ' - error',
        '<div class="err"><strong>What went wrong:</strong>' . "\n" . htmlspecialchars($details, ENT_QUOTES) . '</div>'
        . '<form method="post">' . csrf_field() . '<input type="hidden" name="step" value="restart">'
        . '<button type="submit">Restart the install process</button></form>');
}

// --- the gate ----------------------------------------------------------------

if (already_installed()) refuse_installed();

// A partial install (config exists, admin not yet) resumes at the admin step;
// the source and config steps refuse to touch an existing config.php.
$configReady = is_file(__DIR__ . '/config.php');

// --- restart: drop the in-progress state, back to step 1 ---------------------

if (($_POST['step'] ?? '') === 'restart') {
    if (!csrf_ok()) fail('Restart', 'The request lost its session (CSRF token mismatch). Reload the installer page and try again.');
    unset($_SESSION['rws_install_token']);
    $_POST = [];
    $_GET = [];
}

// --- step: source (fetch + extract the app package) --------------------------

if (!$configReady && ($_POST['step'] ?? '') === 'source') {
    if (!csrf_ok()) fail('Source', 'The form session expired (CSRF token mismatch). Restart the install process and try again.');

    $mode = $_POST['mode'] ?? '';
    $zipFile = null;
    $owned = false;
    try {
        if ($mode === 'github') {
            $ref = trim((string)($_POST['ref'] ?? ''));
            if ($ref === '') $ref = RWS_DEFAULT_BRANCH;
            if (preg_match('#^[A-Za-z0-9][A-Za-z0-9._/\\-]{0,99}$#', $ref) !== 1 || str_contains($ref, '..')) {
                fail('Source', 'The branch or commit reference contains characters this installer does not accept: "' . $ref . '".');
            }
            $url = RWS_CODELOAD . rawurlencode($ref);
            $zipFile = tempnam(sys_get_temp_dir(), 'rws-install-');
            $owned = true;
            $ch = curl_init($url);
            curl_setopt_array($ch, [
                CURLOPT_RETURNTRANSFER => true,
                CURLOPT_FOLLOWLOCATION => true,
                CURLOPT_TIMEOUT => 120,
                CURLOPT_FAILONERROR => true,
            ]);
            $data = curl_exec($ch);
            $code = (int)curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
            if ($data === false || $code !== 200) {
                $err = curl_error($ch);
                curl_close($ch);
                fail('Source', "Could not download the package from GitHub ($url) - HTTP $code" . ($err !== '' ? " ($err)" : '') . ". The branch or commit reference probably does not exist, or this server has no outbound connectivity. Check the reference and restart.");
            }
            curl_close($ch);
            file_put_contents($zipFile, $data);
        } elseif ($mode === 'upload') {
            if (($_FILES['zip']['error'] ?? UPLOAD_ERR_NO_FILE) !== UPLOAD_ERR_OK) {
                fail('Source', 'The zip upload did not arrive (PHP upload error code ' . (string)($_FILES['zip']['error'] ?? -1) . ') - check the file size against the host upload limits and restart.');
            }
            $uploaded = $_FILES['zip']['tmp_name'];
            if (!is_string($uploaded) || !is_file($uploaded)) fail('Source', 'The uploaded file is missing on the server - restart and try again.');
            $zipFile = $uploaded;
        } else {
            fail('Source', 'Unknown source mode - restart the install process and pick GitHub or zip upload.');
        }

        // Everything below runs inside one try so ANY failure shows details + the restart link.
        try {
            if (!class_exists('ZipArchive')) {
                throw new RuntimeException('The PHP zip extension (ZipArchive) is not enabled on this host - enable it or install through routes A/B of the README.');
            }
            $zip = new ZipArchive();
            $err = $zip->open($zipFile, ZipArchive::CHECKCONS);
            if ($err !== true) {
                throw new RuntimeException('The package is not a readable zip archive (ZipArchive error ' . (string)$err . ').');
            }

            // Zip-slip guard + the skip list: the installer itself, a config
            // that may already exist, and the junk some zip writers carry.
            $tops = [];
            for ($i = 0; $i < $zip->numFiles; $i++) {
                $name = (string)$zip->getNameIndex($i);
                if (preg_match('#^([^/]+)/#', $name, $m)) $tops[$m[1]] = true;
            }
            $strip = count($tops) === 1 && array_key_first($tops) !== '' ? array_key_first($tops) . '/' : '';

            $written = 0;
            $skipped = 0;
            $rootReal = realpath(__DIR__) . DIRECTORY_SEPARATOR;
            for ($i = 0; $i < $zip->numFiles; $i++) {
                $name = (string)$zip->getNameIndex($i);
                if ($strip !== '' && str_starts_with($name, $strip)) $name = substr($name, strlen($strip));
                if ($name === '' || str_ends_with($name, '/')) continue;
                // Junk some zip writers carry; genuine dotfiles (.htaccess, .gitignore)
                // are package content and stay.
                if (str_contains($name, '__MACOSX') || str_contains($name, '.DS_Store') || str_starts_with($name, '.git/')) continue;
                $target = __DIR__ . '/' . $name;
                // The parent directory is created BEFORE the containment check:
                // realpath() answers false for a directory that does not exist
                // yet, and subdirectory entries (data/.htaccess) must not read
                // as an escape just because their directory is new.
                if (!is_dir(dirname($target)) && !@mkdir(dirname($target), 0770, true)) {
                    throw new RuntimeException("Could not create the directory for '$name' - check the host file permissions.");
                }
                $realDir = realpath(dirname($target)) . DIRECTORY_SEPARATOR;
                if ($realDir === false || !str_starts_with($realDir, $rootReal)) {
                    throw new RuntimeException("The archive entry '$name' escapes the web root (zip-slip) - the package is not trusted, install aborted.");
                }
                if (basename($name) === 'install.php' || basename($name) === 'install.lock') { $skipped++; continue; }
                if (basename($name) === 'config.php') { $skipped++; continue; } // never clobbered
                $stream = $zip->getStreamIndex($i);
                if ($stream === false) throw new RuntimeException("Could not read the archive entry '$name'.");
                $out = @fopen($target, 'wb');
                if ($out === false) throw new RuntimeException("Could not write '$name' into the web root - check the host's file permissions.");
                stream_copy_to_stream($stream, $out);
                fclose($out);
                fclose($stream);
                @chmod($target, 0644);
                $written++;
            }
            $zip->close();
            if ($written === 0) throw new RuntimeException('The archive held no extractable files - is this the right package?');

            $_SESSION['rws_install_extracted'] = $written;
            page('Step 2 of 3 - configuration',
                '<div class="ok">Extracted ' . (string)$written . ' file' . ($written === 1 ? '' : 's') . ' into the web root' . ($skipped ? " ($skipped skipped: the installer, config.php, lock files)" : '') . '.</div>'
                . '<form method="post">' . csrf_field() . '<input type="hidden" name="step" value="config">'
                . '<label for="data_dir">Data directory (optional - leave empty for <code>data/</code> next to the app; only needed on hosts WITHOUT .htaccess support, where the SQLite database would be web-readable)</label>'
                . '<input type="text" name="data_dir" id="data_dir" placeholder="/home/you/rws-data" autocomplete="off">'
                . '<button type="submit">Write config.php and continue</button></form>');
        } catch (Throwable $e) {
            fail('Source', $e->getMessage());
        }
    } finally {
        if ($owned && is_string($zipFile) && is_file($zipFile)) @unlink($zipFile);
    }
}

// --- step: config (write config.php with a fresh agent_token) ----------------

if (!$configReady && ($_POST['step'] ?? '') === 'config') {
    if (!csrf_ok()) fail('Configuration', 'The form session expired (CSRF token mismatch). Restart the install process and try again.');
    try {
        if (!is_file(__DIR__ . '/config.example.php')) {
            throw new RuntimeException('config.example.php is missing from the web root - the extraction did not run; restart and pick the source first.');
        }
        $example = (string)file_get_contents(__DIR__ . '/config.example.php');
        if (!str_contains($example, RWS_TOKEN_PLACEHOLDER)) {
            throw new RuntimeException('config.example.php does not carry the expected token placeholder - refusing to guess: write config.php by hand (README, routes A/B) and restart the installer, which then jumps straight to the admin step.');
        }
        $token = trim(base64_encode(random_bytes(24)), '=');
        $dataDir = trim((string)($_POST['data_dir'] ?? ''));
        if ($dataDir !== '') {
            if (str_contains($dataDir, "\0")) throw new RuntimeException('The data directory path contains a NUL byte.');
            if (!is_dir($dataDir) && !@mkdir($dataDir, 0770, true)) {
                throw new RuntimeException("The data directory '$dataDir' does not exist and could not be created - create it first or leave the field empty.");
            }
            $example = preg_replace('#^\s*//\s*"data_dir".*$\n?#m', '', $example) ?? $example;
            $example = str_replace('"agent_token" => "' . RWS_TOKEN_PLACEHOLDER . '",',
                '"agent_token" => "' . $token . '",' . "\n    \"data_dir\" => " . var_export($dataDir, true) . ',', $example);
        } else {
            $example = str_replace(RWS_TOKEN_PLACEHOLDER, $token, $example);
        }
        if (str_contains($example, RWS_TOKEN_PLACEHOLDER)) {
            throw new RuntimeException('Writing the token failed (the placeholder is still in the template) - write config.php by hand (README, routes A/B).');
        }
        if (@file_put_contents(__DIR__ . '/config.php', $example) === false) {
            throw new RuntimeException('Could not write config.php into the web root - check the host file permissions (the web user needs write access for the install).');
        }
        unset($_SESSION['rws_install_extracted']);
        $_SESSION['rws_install_token'] = $token;
        page('Step 3 of 3 - admin account',
            '<div class="ok">config.php written with a freshly generated agent token.</div>'
            . '<div class="warn"><strong>Save this token now - the terminal agent needs exactly this value</strong> (the page shows it once per install; it is also in config.php):<br><code>' . htmlspecialchars($token, ENT_QUOTES) . '</code></div>'
            . '<form method="post">' . csrf_field() . '<input type="hidden" name="step" value="admin">'
            . '<label for="admin_user">Admin username</label>'
            . '<input type="text" name="username" id="admin_user" required maxlength="40" autocomplete="username">'
            . '<label for="admin_pass">Admin password (at least 8 characters)</label>'
            . '<input type="password" name="password" id="admin_pass" required minlength="8" autocomplete="new-password">'
            . '<label for="admin_pass2">Repeat the password</label>'
            . '<input type="password" name="password2" id="admin_pass2" required minlength="8" autocomplete="new-password">'
            . '<button type="submit">Create the admin account</button></form>');
    } catch (Throwable $e) {
        fail('Configuration', $e->getMessage());
    }
}

// --- step: admin (create the account through the app's own schema) -----------

if (($_POST['step'] ?? '') === 'admin') {
    if (!csrf_ok()) fail('Admin account', 'The form session expired (CSRF token mismatch). Restart the install process and try again.');
    try {
        if (!is_file(__DIR__ . '/config.php')) throw new RuntimeException('config.php is missing - the configuration step did not run; restart the install process.');
        $username = trim((string)($_POST['username'] ?? ''));
        $password = (string)($_POST['password'] ?? '');
        $password2 = (string)($_POST['password2'] ?? '');
        if ($username === '' || mb_strlen($username) > 40) throw new RuntimeException('The username must be 1-40 characters.');
        if (strlen($password) < 8) throw new RuntimeException('The password needs at least 8 characters.');
        if ($password !== $password2) throw new RuntimeException('The two passwords do not match.');

        if (user_exists()) throw new RuntimeException('A user account already exists in the database - the admin step is done; reload the installer to see the already-installed page.');

        $dataDir = data_dir();
        if (!is_dir($dataDir) && !@mkdir($dataDir, 0770, true)) throw new RuntimeException("Could not create the data directory '$dataDir'.");
        $pdo = new PDO('sqlite:' . $dataDir . '/app.db');
        $pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
        $pdo->exec('CREATE TABLE IF NOT EXISTS users (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            username TEXT NOT NULL UNIQUE,
            password_hash TEXT NOT NULL,
            created_at INTEGER NOT NULL
        )');
        $s = $pdo->prepare('SELECT id FROM users WHERE username=?');
        $s->execute([$username]);
        if ($s->fetchColumn()) throw new RuntimeException("The username '$username' is already taken.");
        $pdo->prepare('INSERT INTO users(username,password_hash,created_at) VALUES(?,?,?)')
            ->execute([$username, password_hash($password, PASSWORD_DEFAULT), time()]);

        // Success: disable the installer. The unlink is the contract; a host
        // that refuses it gets the lock file, and the gate refuses either way.
        unset($_SESSION['rws_install_token']);
        $selfDeleted = @unlink(__FILE__);
        if (!$selfDeleted) @file_put_contents(RWS_LOCK, 'install completed ' . date('c') . "\n");
        $tokenNote = (string)($_SESSION['rws_install_agent_note'] ?? '');
        $token = '';
        if (is_file(__DIR__ . '/config.php')) {
            $cfg = @include __DIR__ . '/config.php';
            if (is_array($cfg)) $token = (string)($cfg['agent_token'] ?? '');
        }
        page('Install complete',
            '<div class="ok">The app is installed: files extracted, config.php written, admin account <strong>' . htmlspecialchars($username, ENT_QUOTES) . '</strong> created.</div>'
            . '<div class="warn"><strong>The agent needs this token</strong> (the same value config.php holds):<br><code>' . htmlspecialchars($token, ENT_QUOTES) . '</code></div>'
            . '<p>Start the agent on the terminal host:</p>'
            . '<pre>php agent.php --url=https://your-domain/ --token=' . htmlspecialchars($token, ENT_QUOTES) . ' --interval=3 --name=lab-agent</pre>'
            . '<p>Then open <a href="index.php">the app</a> and sign in as the admin you just created.</p>'
            . ($selfDeleted
                ? '<p>This installer (install.php) has deleted itself - it only worked on the first run.</p>'
                : '<p>The host refused the self-deletion, so install.lock was written instead and the installer refuses to run again. Delete install.php from the web root when you can.</p>'));
    } catch (Throwable $e) {
        fail('Admin account', $e->getMessage() . ' - the account was NOT created; fix the input and resubmit, or restart the install process.');
    }
}

// --- step: renders -----------------------------------------------------------

if ($configReady && user_exists()) refuse_installed();

if ($configReady) {
    // Partial install: configuration exists, the admin account does not.
    page('Step 3 of 3 - admin account (resumed)',
        '<div class="ok">config.php already exists - the source and configuration steps are done (config.php is never rewritten).</div>'
        . '<form method="post">' . csrf_field() . '<input type="hidden" name="step" value="admin">'
        . '<label for="admin_user">Admin username</label>'
        . '<input type="text" name="username" id="admin_user" required maxlength="40" autocomplete="username">'
        . '<label for="admin_pass">Admin password (at least 8 characters)</label>'
        . '<input type="password" name="password" id="admin_pass" required minlength="8" autocomplete="new-password">'
        . '<label for="admin_pass2">Repeat the password</label>'
        . '<input type="password" name="password2" id="admin_pass2" required minlength="8" autocomplete="new-password">'
        . '<button type="submit">Create the admin account</button></form>');
}

page('Install Remote web shell - step 1 of 3: source',
    '<p>This one-file installer fetches the app into this web root, writes the configuration and creates the admin account. '
    . 'It only works on the FIRST run and disables itself afterwards.</p>'
    . '<form method="post" enctype="multipart/form-data">' . csrf_field() . '<input type="hidden" name="step" value="source">'
    . '<label><input type="radio" name="mode" value="github" checked> Download a branch or commit of <code>' . RWS_REPO . '</code> from GitHub</label>'
    . '<label for="ref">Branch or commit reference</label>'
    . '<input type="text" name="ref" id="ref" value="' . RWS_DEFAULT_BRANCH . '" autocomplete="off">'
    . '<label><input type="radio" name="mode" value="upload"> Upload a zip of the app (a build of this repository)</label>'
    . '<label for="zip">The zip file</label>'
    . '<input type="file" name="zip" id="zip" accept=".zip,application/zip">'
    . '<button type="submit">Fetch and extract</button></form>');
