#!/usr/bin/env bash
# Renders every config for the CI and example inventories with fake secrets and compares the
# result with docs/rendered/. A template change must ship with the matching docs/rendered diff.
#   tests/check-rendered.sh            # compare (CI)
#   tests/check-rendered.sh --update   # rewrite docs/rendered/ after a deliberate change
set -euo pipefail
cd "$(dirname "$0")/.."
export ANSIBLE_CONFIG=$PWD/ansible.cfg ANSIBLE_NOCOLOR=1 ANSIBLE_DEPRECATION_WARNINGS=0
rm -rf .tmp/render
ansible-playbook -i inventory/ci playbooks/render.yml -e "wpb_secret_dir=$PWD/tests/fixtures/render-secrets" > /dev/null
ansible-playbook -i inventory/example playbooks/render.yml -e @tests/fixtures/example-vault.yml -e wpb_memory_mb=4096 > /dev/null
if [[ ${1:-} == --update ]]; then
  rm -rf docs/rendered
  mkdir -p docs/rendered
  cp -R .tmp/render/. docs/rendered/
  echo "docs/rendered updated"
else
  diff -ru docs/rendered .tmp/render && echo "rendered configs match docs/rendered"
fi
