<?php
// Remote web shell - the control plane (task #121, MVP).
//
// One PHP file serves the web UI (login + console) and the JSON API the
// terminal agent polls. State lives in a SQLite file next to this script.
// The web user authenticates with username/password (PHP session); the
// agent authenticates with the shared AGENT_TOKEN from config.php.
//
// Run for development:  php -S 0.0.0.0:8088 server.php
declare(strict_types=1);

session_start();
// The configuration ships as config.example.php (a placeholder, no secrets):
// copy it to config.php and set your own agent_token before first use. The
// guard below says exactly that instead of a bare "failed to open stream".
$configFile = __DIR__ . '/config.php';
if (!is_file($configFile)) {
    $hint = 'config.php not found - open install.php in your browser to run the first-run installer (#246), or copy config.example.php to config.php and set a long random agent_token in it (README.md, installation step 2).';
    if (isset($_GET['api'])) {
        header('Content-Type: application/json; charset=utf-8');
        header('Cache-Control: no-store');
        http_response_code(500);
        exit(json_encode(['error' => $hint]));
    }
    http_response_code(500);
    exit('<!doctype html><html><head><meta charset="utf-8"><title>Setup - Remote web shell</title></head><body style="font-family:system-ui,sans-serif;background:#1a1d21;color:#e8eaed;padding:2rem"><h1>Configuration missing</h1><p>' . htmlspecialchars($hint, ENT_QUOTES) . '</p></body></html>');
}
$config = require $configFile;
const OUTPUT_LIMIT = 100000; // chars of command output kept per command

// --- database (SQLite file, created on first run) ---------------------------
// "data_dir" in config.php is OPTIONAL: hosts without .htaccess support
// (nginx style) can move the database outside the web root, because it holds
// password hashes and command output. The default stays next to this script,
// where the shipped data/.htaccess blocks web access on Apache.
$dataDir = (string)($config['data_dir'] ?? '');
if ($dataDir === '') $dataDir = __DIR__ . '/data';
if (!is_dir($dataDir)) mkdir($dataDir, 0770, true);
$pdo = new PDO('sqlite:' . $dataDir . '/app.db');
$pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$pdo->exec('CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL
)');
$pdo->exec('CREATE TABLE IF NOT EXISTS commands (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id INTEGER NOT NULL,
    command TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT "queued",
    kill_requested INTEGER NOT NULL DEFAULT 0,
    output TEXT NOT NULL DEFAULT "",
    exit_code INTEGER,
    agent TEXT,
    created_at INTEGER NOT NULL,
    started_at INTEGER,
    finished_at INTEGER
)');

// --- helpers ----------------------------------------------------------------
function h(string $s): string { return htmlspecialchars($s, ENT_QUOTES); }

function current_user(PDO $pdo): ?array {
    if (empty($_SESSION['uid'])) return null;
    $s = $pdo->prepare('SELECT * FROM users WHERE id=?');
    $s->execute([(int)$_SESSION['uid']]);
    return $s->fetch(PDO::FETCH_ASSOC) ?: null;
}

function agent_auth(): bool {
    $token = (string)($_SERVER['HTTP_AUTHORIZATION'] ?? ($_GET['token'] ?? ''));
    $token = preg_replace('/^Bearer\s+/i', '', $token);
    return hash_equals((string)$GLOBALS['config']['agent_token'], $token);
}

function csrf_field(): string {
    if (empty($_SESSION['csrf'])) $_SESSION['csrf'] = bin2hex(random_bytes(16));
    return '<input type="hidden" name="csrf" value="' . h($_SESSION['csrf']) . '">';
}

function csrf_ok(): bool {
    return isset($_POST['csrf']) && hash_equals($_SESSION['csrf'] ?? '', (string)$_POST['csrf']);
}

// --- JSON API for the terminal agent ----------------------------------------
$api = $_GET['api'] ?? null;
if ($api !== null) {
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store');
    if (!agent_auth()) { http_response_code(401); exit(json_encode(['error' => 'bad token'])); }
    if ($api === 'claim') {
        $cmd = $pdo->query('SELECT id, command FROM commands WHERE status="queued" ORDER BY id LIMIT 1')->fetch(PDO::FETCH_ASSOC);
        if (!$cmd) exit(json_encode(['id' => null]));
        $pdo->prepare('UPDATE commands SET status="running", agent=?, started_at=? WHERE id=?')
            ->execute([(string)($_SERVER['HTTP_X_AGENT_NAME'] ?? 'agent'), time(), (int)$cmd['id']]);
        exit(json_encode(['id' => (int)$cmd['id'], 'command' => $cmd['command']]));
    }
    if ($api === 'killcheck') {
        $s = $pdo->prepare('SELECT kill_requested FROM commands WHERE id=? AND status="running"');
        $s->execute([(int)($_GET['id'] ?? 0)]);
        exit(json_encode(['kill' => (bool)$s->fetchColumn()]));
    }
    if ($api === 'result') {
        $in = json_decode((string)file_get_contents('php://input'), true) ?: [];
        $id = (int)($in['id'] ?? 0);
        $status = in_array($in['status'] ?? '', ['done', 'killed', 'error'], true) ? $in['status'] : 'error';
        $output = (string)($in['output'] ?? '');
        if (strlen($output) > OUTPUT_LIMIT) $output = substr($output, 0, OUTPUT_LIMIT) . "\n... (output truncated at " . intdiv(OUTPUT_LIMIT, 1024) . " KB)";
        $pdo->prepare('UPDATE commands SET status=?, output=?, exit_code=?, finished_at=? WHERE id=?')
            ->execute([$status, $output, isset($in['exit_code']) ? (int)$in['exit_code'] : null, time(), $id]);
        exit(json_encode(['ok' => true]));
    }
    http_response_code(404);
    exit(json_encode(['error' => 'unknown api']));
}

// --- web authentication + one-time admin setup -------------------------------
// #121 round 2: hosts without shell access cannot run create_user.php, so
// the FIRST page load offers a one-time setup form instead: the admin
// account is created right here (CSRF-protected, password >= 8 chars). Once
// any user exists the setup is locked forever and the page shows the
// ordinary sign-in form it always did - the two forms share one template.
$user = current_user($pdo);
if (!$user) {
    $needsSetup = (int)$pdo->query('SELECT COUNT(*) FROM users')->fetchColumn() === 0;
    $error = '';
    $notice = '';
    if (($_SERVER['REQUEST_METHOD'] ?? '') === 'POST' && csrf_ok()) {
        if ($needsSetup) {
            $username = trim((string)($_POST['username'] ?? ''));
            $password = (string)($_POST['password'] ?? '');
            $confirm  = (string)($_POST['password_confirm'] ?? '');
            if ($username === '') {
                $error = 'Username must not be empty.';
            } elseif (strlen($password) < 8) {
                $error = 'The password needs at least 8 characters.';
            } elseif ($password !== $confirm) {
                $error = 'The two passwords do not match.';
            } else {
                try {
                    $pdo->prepare('INSERT INTO users(username,password_hash,created_at) VALUES(?,?,?)')
                        ->execute([$username, password_hash($password, PASSWORD_DEFAULT), time()]);
                    $needsSetup = false; // the one-time setup is done and locked from now on
                    $notice = 'Admin account created - sign in below.';
                } catch (PDOException $e) {
                    $error = 'That username appears to be taken already.';
                }
            }
        } else {
            $s = $pdo->prepare('SELECT * FROM users WHERE username=?');
            $s->execute([trim((string)($_POST['username'] ?? ''))]);
            $u = $s->fetch(PDO::FETCH_ASSOC);
            if ($u && password_verify((string)($_POST['password'] ?? ''), $u['password_hash'])) {
                session_regenerate_id(true);
                $_SESSION['uid'] = (int)$u['id'];
                header('Location: ?page=console');
                exit;
            }
            $error = 'Wrong username or password.';
        }
    }
    ?><!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Sign in - Remote web shell</title><style>
    body{font-family:system-ui,sans-serif;background:#1a1d21;color:#e8eaed;display:flex;min-height:100vh;margin:0;align-items:center;justify-content:center}
    .card{background:#24282d;padding:2rem 2.5rem;border-radius:8px;min-width:min(320px,90vw)}
    input{display:block;width:100%;box-sizing:border-box;margin:.5rem 0 1rem;padding:.5rem;background:#1a1d21;color:#e8eaed;border:1px solid #444;border-radius:4px}
    button{padding:.5rem 1.5rem;background:#2f6feb;color:#fff;border:0;border-radius:4px;cursor:pointer}
    .err{color:#ff8181;margin:0 0 1rem;font-size:.9rem}
    .ok{color:#7ee787;margin:0 0 1rem;font-size:.9rem}
    .note{color:#9aa0a6;margin:0 0 1rem;font-size:.85rem}
    small{color:#9aa0a6}
    </style></head><body><form class="card" method="post"><?=csrf_field()?>
    <h1 class="err" style="color:#e8eaed">Remote web shell</h1>
    <?php if($error): ?><p class="err"><?=h($error)?></p><?php endif; ?>
    <?php if($notice): ?><p class="ok"><?=h($notice)?></p><?php endif; ?>
    <?php if($needsSetup): ?>
    <p class="note">First run: create the admin account. This form locks itself once an account exists.</p>
    <label>Admin username<input name="username" required autofocus></label>
    <label>Password <small>(min 8 characters)</small><input type="password" name="password" required minlength="8"></label>
    <label>Repeat password<input type="password" name="password_confirm" required></label>
    <button>Create admin and continue</button>
    <?php else: ?>
    <label>Username<input name="username" required autofocus></label>
    <label>Password<input type="password" name="password" required></label>
    <button>Sign in</button>
    <?php endif; ?></form></body></html><?php
    exit;
}

if (($_GET['page'] ?? '') === 'logout' && ($_SERVER['REQUEST_METHOD'] ?? '') === 'POST' && csrf_ok()) {
    session_destroy();
    header('Location: ?page=login');
    exit;
}

// --- console actions -----------------------------------------------------------
if (($_SERVER['REQUEST_METHOD'] ?? '') === 'POST' && csrf_ok()) {
    $action = $_POST['action'] ?? '';
    if ($action === 'new_command') {
        $command = trim((string)($_POST['command'] ?? ''));
        if ($command !== '') {
            $pdo->prepare('INSERT INTO commands(user_id,command,created_at) VALUES(?,?,?)')
                ->execute([(int)$user['id'], $command, time()]);
        }
        header('Location: ?page=console');
        exit;
    }
    if ($action === 'kill') {
        $pdo->prepare('UPDATE commands SET kill_requested=1 WHERE id=? AND status="running"')
            ->execute([(int)($_POST['id'] ?? 0)]);
        header('Location: ?page=console');
        exit;
    }
}

$commands = $pdo->prepare('SELECT * FROM commands ORDER BY id DESC LIMIT 50');
$commands->execute();
$rows = $commands->fetchAll(PDO::FETCH_ASSOC);
?>
<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Console - Remote web shell</title><style>
body{font-family:system-ui,sans-serif;background:#1a1d21;color:#e8eaed;margin:0;padding:2rem 1rem}
.wrap{max-width:900px;margin:0 auto}
form.command input[name=command]{flex:1;box-sizing:border-box;padding:.6rem;background:#24282d;color:#e8eaed;border:1px solid #444;border-radius:4px;font-family:monospace}
form.command{display:flex;gap:.5rem;margin:1rem 0 2rem}
button{padding:.5rem 1.2rem;background:#2f6feb;color:#fff;border:0;border-radius:4px;cursor:pointer}
button.kill{background:#b02a37}
table{width:100%;border-collapse:collapse;font-size:.92rem}
th,td{text-align:left;padding:.45rem .6rem;border-bottom:1px solid #333;vertical-align:top}
td.cmd{font-family:monospace;word-break:break-all}
.badge{padding:.1rem .5rem;border-radius:10px;font-size:.75rem}
.queued{background:#444}.running{background:#9a6700}.done{background:#1a7f37}.killed{background:#b02a37}.error{background:#b02a37}
details{margin-top:.4rem}summary{cursor:pointer;color:#8ab4f8}
pre{background:#111;overflow-x:auto;padding:.7rem;border-radius:4px;max-height:400px;overflow-y:auto}
.top{display:flex;justify-content:space-between;align-items:center;gap:1rem;flex-wrap:wrap}
.muted{color:#9aa0a6;font-size:.85rem}
@media (max-width:640px){td,th{padding:.35rem}}
</style></head><body><div class="wrap">
<div class="top"><h1>Console</h1>
<form method="post" action="?page=logout"><?=csrf_field()?><button class="muted" style="background:none;border:1px solid #444">Sign out (<?=h($user['username'])?>)</button></form></div>
<p class="muted">Type a command; the terminal agent picks it up within its poll interval. Killing asks the agent to terminate the running process.</p>
<form class="command" method="post"><?=csrf_field()?><input type="hidden" name="action" value="new_command">
<input name="command" placeholder="e.g. uptime && df -h" required autofocus autocomplete="off"><button>Run</button></form>
<table><tr><th>#</th><th>Command</th><th>Status</th><th>Exit</th><th>When</th><th></th></tr>
<?php foreach ($rows as $r): $mine=(int)$r['user_id']===(int)$user['id']; ?>
<tr><td><?=$r['id']?></td>
<td class="cmd"><details<?=($r['status']==='running'||$r['output']==='')?'':' open'?>><summary><?=h($r['command'])?></summary><?php if($r['output']!==''):?><pre><?=h($r['output'])?></pre><?php elseif($r['status']==='queued'):?><p class="muted">Waiting for the agent to claim it…</p><?php elseif($r['status']==='running'):?><p class="muted">Running on <?=h((string)$r['agent'])?>…</p><?php endif;?></details></td>
<td><span class="badge <?=$r['status']?>"><?=$r['status']?></span><?php if($r['kill_requested'] && $r['status']==='running'):?> <span class="muted">(kill asked)</span><?php endif;?></td>
<td><?=$r['exit_code'] ?? '—'?></td>
<td class="muted"><?=date('H:i:s', (int)$r['created_at'])?></td>
<td><?php if($mine && $r['status']==='running'):?><form method="post"><?=csrf_field()?><input type="hidden" name="action" value="kill"><input type="hidden" name="id" value="<?=$r['id']?>"><button class="kill">Kill</button></form><?php endif;?></td></tr>
<?php endforeach; if(!$rows): ?><tr><td colspan="6" class="muted">No commands yet.</td></tr><?php endif; ?>
</table></div></body></html>
