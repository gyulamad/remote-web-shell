<?php
// Remote web shell configuration template (task #121, MVP v2).
//
// Copy this file to config.php and replace the placeholder below with a
// fresh, long random token before first use - the shipped placeholder is
// NOT a secret. On a host with shell access, for example:
//   head -c 24 /dev/urandom | base64
// On a shell-less web host, paste any long random string from a password
// generator. config.php is the real configuration; this example file is
// the only one that ships with the package.
return [
    "agent_token" => "CHANGE-ME-to-a-long-random-token",
    // OPTIONAL: only for hosts WITHOUT .htaccess support (nginx style) - move
    // the SQLite database outside the web root (it holds password hashes and
    // command output). On Apache the shipped data/.htaccess already blocks it:
    // "data_dir" => "/home/you/rws-data",
];
