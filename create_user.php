<?php
// Remote web shell - creates a web user (task #121, MVP, OPTIONAL).
// The normal path is the one-time setup form on the first page load of
// server.php (works on hosts without shell access). This CLI helper stays
// for hosts where a shell is available, or for creating further users.
// Usage: php create_user.php <username> <password>
declare(strict_types=1);

if ($argc < 3) {
    fwrite(STDERR, "Usage: php create_user.php <username> <password>\n");
    exit(1);
}
$username = trim($argv[1]);
$password = $argv[2];
if ($username === '' || strlen($password) < 8) {
    fwrite(STDERR, "Username must not be empty and the password needs at least 8 characters.\n");
    exit(1);
}
if (!is_dir(__DIR__ . '/data')) mkdir(__DIR__ . '/data', 0770, true);
$pdo = new PDO('sqlite:' . __DIR__ . '/data/app.db');
$pdo->setAttribute(PDO::ATTR_ERRMODE, PDO::ERRMODE_EXCEPTION);
$pdo->exec('CREATE TABLE IF NOT EXISTS users (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    created_at INTEGER NOT NULL
)');
$s = $pdo->prepare('SELECT id FROM users WHERE username=?');
$s->execute([$username]);
if ($s->fetchColumn()) { fwrite(STDERR, "User '$username' already exists.\n"); exit(1); }
$pdo->prepare('INSERT INTO users(username,password_hash,created_at) VALUES(?,?,?)')
    ->execute([$username, password_hash($password, PASSWORD_DEFAULT), time()]);
echo "User '$username' created.\n";
