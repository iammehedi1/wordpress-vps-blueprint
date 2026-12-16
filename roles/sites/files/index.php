<?php
// Placeholder front controller. Swap in WordPress core here; the ownership model stays the same.
// Prints a per-request token so a cache HIT (same token twice) is visible from curl.
declare(strict_types=1);
header('Content-Type: text/plain; charset=utf-8');
printf(
    "wordpress-vps-blueprint site=%s uri=%s generated=%s token=%s\n",
    getenv('WPB_SITE') ?: 'unknown',
    $_SERVER['REQUEST_URI'] ?? '/',
    gmdate('Y-m-d\TH:i:s\Z'),
    bin2hex(random_bytes(8))
);
