<?php
// Remote web shell - web-hosting entry point (task #121, MVP v3).
//
// The control plane lives in server.php; this one-liner exists so that
// Apache-style web hosts, which resolve "/" against their DirectoryIndex,
// find an entry point and the bare domain serves the app instead of the
// hosting 404 page (the v2 package had no index file at the docroot).
// server.php routes with query strings only (?page=, ?api=), so it runs
// unchanged behind this include - no rewrite rules are required.
require __DIR__ . '/server.php';
