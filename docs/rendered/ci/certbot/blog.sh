#!/bin/sh
# Managed by wordpress-vps-blueprint. Issues blog.example.test through the shared ACME webroot.
# Staging CA: the certificate is not browser-trusted. Set wpb_letsencrypt_staging=false for production.
set -eu
exec certbot certonly --webroot -w /var/www/acme -d blog.example.test \
  --non-interactive --agree-tos -m ops@example.test \
  --staging --keep-until-expiring \
  --deploy-hook "systemctl reload nginx"
