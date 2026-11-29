<?php
// Remote web shell - /setup.php forwarder (task #121, MVP v3).
//
// The one-time admin setup is not a separate script: it is the FIRST page
// load of the main entry (index.php / server.php) while no user account
// exists yet, and it locks itself forever afterwards. This file exists
// because /setup.php is the URL people try first (the v2 package 404'd on
// it): booting the app here shows the setup form on a fresh install, or the
// ordinary sign-in form once the admin account exists.
require __DIR__ . '/server.php';
