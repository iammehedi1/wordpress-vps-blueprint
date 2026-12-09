<?php
// Placeholder front controller. Swap in WordPress core here; the ownership model stays the same.
header('Content-Type: text/plain; charset=utf-8');
echo "wordpress-vps-blueprint site: " . (getenv('WPB_SITE') ?: 'unknown') . "\n";
