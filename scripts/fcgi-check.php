<?php
// A minimal FastCGI client: sends one GET for a script to php-fpm and
// prints the response body (headers stripped). Exits 1 on any failure.
// Used by build-php.sh to check a freshly built php-fpm (ADR 0039).
// Usage: php fcgi-check.php <host> <port> <script-path>
[$self, $host, $port, $script] = $argv + [null, null, null, null];
if ($script === null) {
    fwrite(STDERR, "usage: php fcgi-check.php <host> <port> <script-path>\n");
    exit(2);
}
$s = @fsockopen($host, (int) $port, $errno, $errstr, 2);
if (!$s) {
    exit(1);
}
stream_set_timeout($s, 5);

function record(int $type, string $content): string {
    $len = strlen($content);
    $pad = (8 - $len % 8) % 8;
    // version 1, type, request id 1, content length, padding length, reserved
    return pack('CCnnCC', 1, $type, 1, $len, $pad, 0) . $content . str_repeat("\0", $pad);
}
function pair(string $k, string $v): string {
    $len = fn(int $n) => $n < 128 ? chr($n) : pack('N', $n | 0x80000000);
    return $len(strlen($k)) . $len(strlen($v)) . $k . $v;
}
$params = '';
foreach ([
    'SCRIPT_FILENAME' => $script, 'SCRIPT_NAME' => '/' . basename($script), 'REQUEST_METHOD' => 'GET',
    'REQUEST_URI' => '/', 'QUERY_STRING' => '', 'SERVER_PROTOCOL' => 'HTTP/1.1', 'GATEWAY_INTERFACE' => 'CGI/1.1',
    'SERVER_NAME' => 'localhost', 'SERVER_PORT' => '80', 'REMOTE_ADDR' => '127.0.0.1',
] as $k => $v) {
    $params .= pair($k, $v);
}
// BEGIN_REQUEST (role 1 = responder, keep-conn 0), PARAMS, empty PARAMS, empty STDIN
fwrite($s, record(1, pack('nCx5', 1, 0)) . record(4, $params) . record(4, '') . record(5, ''));

$stdout = '';
while (!feof($s)) {
    $h = fread($s, 8);
    if ($h === false || strlen($h) < 8) {
        break;
    }
    $r = unpack('Cversion/Ctype/nid/nlen/Cpad/Creserved', $h);
    $body = $r['len'] + $r['pad'] > 0 ? stream_get_contents($s, $r['len'] + $r['pad']) : '';
    if ($r['type'] === 6) { // STDOUT
        $stdout .= substr($body, 0, $r['len']);
    } elseif ($r['type'] === 3) { // END_REQUEST
        break;
    }
}
fclose($s);
$parts = preg_split("/\r?\n\r?\n/", $stdout, 2);
if (count($parts) !== 2) {
    exit(1);
}
echo $parts[1];
