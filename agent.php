<?php
// Remote web shell - the terminal agent (task #121, MVP).
//
// Runs on the machine that executes the commands. Polls the server for
// queued commands, runs each one locally (bash), reports the output back
// and honours kill requests between (and during) runs.
//
// Usage:
//   php agent.php --url=http://your-host:8088/server.php --token=SECRET [--interval=3] [--name=my-agent]
declare(strict_types=1);

$opts = ['url' => '', 'token' => '', 'interval' => '3', 'name' => 'agent'];
foreach (array_slice($argv, 1) as $arg) {
    if (preg_match('/^--([a-z]+)=(.*)$/', $arg, $m) && array_key_exists($m[1], $opts)) $opts[$m[1]] = $m[2];
}
if ($opts['url'] === '' || $opts['token'] === '') {
    fwrite(STDERR, "Usage: php agent.php --url=http://host/server.php --token=SECRET [--interval=3] [--name=agent]\n");
    exit(1);
}
$interval = max(1, (int)$opts['interval']);
$base = rtrim($opts['url'], '/');

function api(string $base, string $token, string $path, ?array $body = null, array $headers = []): array {
    $hdr = ['Authorization: Bearer ' . $token, 'Accept: application/json'];
    foreach ($headers as $h) $hdr[] = $h;
    $ch = curl_init($base . $path);
    $opts = [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_TIMEOUT => 20,
        CURLOPT_HTTPHEADER => $hdr,
    ];
    if ($body !== null) {
        $hdr[] = 'Content-Type: application/json';
        $opts[CURLOPT_HTTPHEADER] = $hdr;
        $opts[CURLOPT_POST] = true;
        $opts[CURLOPT_POSTFIELDS] = json_encode($body);
    }
    curl_setopt_array($ch, $opts);
    $res = curl_exec($ch);
    $code = curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    curl_close($ch);
    if ($res === false || $code >= 400) throw new RuntimeException("API call failed (HTTP $code)");
    return json_decode((string)$res, true) ?: [];
}

echo "[agent] polling $base every {$interval}s - Ctrl+C stops it\n";
while (true) {
    try {
        $cmd = api($base, $opts['token'], '/?api=claim', [], ['X-Agent-Name: ' . $opts['name']]);
        if (!isset($cmd['id'])) { sleep($interval); continue; }
        $id = (int)$cmd['id'];
        $command = (string)$cmd['command'];
        echo "[agent] #$id running: $command\n";

        $outFile = tempnam(sys_get_temp_dir(), 'rws-out-');
        $proc = proc_open($command, [1 => ['file', $outFile, 'w'], 2 => ['file', $outFile, 'a']], $pipes);
        if (!is_resource($proc)) throw new RuntimeException('proc_open failed');
        $killed = false;
        // PHP reports the exit code only on the first proc_get_status read
        // after the process exits, so the loop always keeps the fresh status.
        $status = proc_get_status($proc);
        while ($status['running']) {
            usleep(500000);
            $kc = api($base, $opts['token'], '/?api=killcheck&id=' . $id);
            if (!empty($kc['kill'])) { proc_terminate($proc); $killed = true; }
            $status = proc_get_status($proc);
        }
        proc_close($proc);
        usleep(300000); // let the redirected file settle
        $output = (string)file_get_contents($outFile);
        unlink($outFile);

        api($base, $opts['token'], '/?api=result', [
            'id' => $id,
            'status' => $killed ? 'killed' : ($status['exitcode'] === 0 ? 'done' : ($status['exitcode'] < 0 ? 'error' : 'done')),
            'exit_code' => $status['exitcode'],
            'output' => $output,
        ]);
        echo "[agent] #$id " . ($killed ? 'killed' : 'finished') . " (exit {$status['exitcode']})\n";
    } catch (Throwable $e) {
        fwrite(STDERR, '[agent] ' . $e->getMessage() . "\n");
        sleep($interval);
    }
}
