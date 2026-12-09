<?php
// Health check: reads the seeded DB row, hashes the known upload fixture and reports the pool's write access.
declare(strict_types=1);

header('Content-Type: application/json; charset=utf-8');
header('Cache-Control: no-store');

$fixtureRel = 'wp-content/uploads/fixture/seed.txt';
$result = [
    'site' => getenv('WPB_SITE') ?: 'unknown',
    'db' => ['status' => 'error'],
    'fixture' => ['status' => 'missing', 'path' => $fixtureRel],
];

mysqli_report(MYSQLI_REPORT_ERROR | MYSQLI_REPORT_STRICT);
try {
    $db = new mysqli(
        getenv('WPB_DB_HOST') ?: 'localhost',
        (string) getenv('WPB_DB_USER'),
        (string) getenv('WPB_DB_PASSWORD'),
        (string) getenv('WPB_DB_NAME')
    );
    $row = $db->query('SELECT DATABASE() AS db_name, id, label, value FROM health_fixture WHERE id = 1')->fetch_assoc();
    $result['db'] = $row
        ? ['status' => 'ok', 'name' => $row['db_name'], 'record' => ['id' => (int) $row['id'], 'label' => $row['label'], 'value' => $row['value']]]
        : ['status' => 'missing-record'];
} catch (mysqli_sql_exception $e) {
    // Error code only: 1146 = table missing, 1045 = access denied. No messages leak credentials or paths.
    $result['db'] = ['status' => 'error', 'code' => $e->getCode()];
}

$fixture = __DIR__ . '/' . $fixtureRel;
if (is_file($fixture)) {
    $result['fixture'] = ['status' => 'ok', 'path' => $fixtureRel, 'sha256' => hash_file('sha256', $fixture)];
}

// The pool must not be able to change code, and must be able to write uploads and cache.
$result['permissions'] = [
    'code_writable' => is_writable(__DIR__) || is_writable(__FILE__),
    'uploads_writable' => is_writable(__DIR__ . '/wp-content/uploads'),
    'cache_writable' => is_writable(__DIR__ . '/wp-content/cache'),
];
$permsOk = !$result['permissions']['code_writable']
    && $result['permissions']['uploads_writable']
    && $result['permissions']['cache_writable'];

$ok = $result['db']['status'] === 'ok' && $result['fixture']['status'] === 'ok' && $permsOk;
$result['status'] = $ok ? 'ok' : 'degraded';
http_response_code($ok ? 200 : 503);
echo json_encode($result, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES), "\n";
