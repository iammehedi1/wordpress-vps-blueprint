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

// Redis: this site's ACL user may use its own prefix and nothing else.
$result['redis'] = ['status' => 'error'];
try {
    $redis = new Redis();
    $redis->connect(getenv('WPB_REDIS_HOST') ?: '127.0.0.1', (int) (getenv('WPB_REDIS_PORT') ?: 6379), 1.0);
    $redis->auth([(string) getenv('WPB_REDIS_USER'), (string) getenv('WPB_REDIS_PASSWORD')]);
    $prefix = (string) getenv('WPB_REDIS_PREFIX');
    $token = bin2hex(random_bytes(8));
    $redis->setex($prefix . 'health', 60, $token);
    $own = $redis->get($prefix . 'health') === $token;
    // phpredis returns false and keeps the error for most replies; some builds throw instead.
    $redis->clearLastError();
    try {
        $redis->get('wpb-isolation-probe');
        $denial = (string) $redis->getLastError();
    } catch (RedisException $e) {
        $denial = $e->getMessage();
    }
    $foreignDenied = str_contains($denial, 'NOPERM');
    $result['redis'] = ['status' => $own && $foreignDenied ? 'ok' : 'error', 'prefix' => $prefix,
        'own_prefix_rw' => $own, 'foreign_key_denied' => $foreignDenied];
} catch (Throwable $e) {
    $result['redis'] = ['status' => 'error', 'class' => get_class($e)];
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

$ok = $result['db']['status'] === 'ok' && $result['fixture']['status'] === 'ok'
    && $result['redis']['status'] === 'ok' && $permsOk;
$result['status'] = $ok ? 'ok' : 'degraded';
http_response_code($ok ? 200 : 503);
echo json_encode($result, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES), "\n";
