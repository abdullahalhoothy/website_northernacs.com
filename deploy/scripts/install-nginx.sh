#!/usr/bin/env bash
set -euo pipefail

require_env() {
  local name
  for name in "$@"; do
    if [[ -z "${!name:-}" ]]; then
      echo "Required environment variable ${name} is not set." >&2
      exit 1
    fi
  done
}

require_env SITE_NAME VPS_HOST CERTBOT_WEBROOT CERTBOT_EMAIL

CERT_DOMAINS="${CERT_DOMAINS:-${SITE_NAME}}"
CERT_PATH="/etc/letsencrypt/live/${SITE_NAME}/fullchain.pem"
REMOTE_TMP="/tmp/${SITE_NAME}.conf.new"
HTTP_CONF="deploy/nginx/${SITE_NAME}.http.conf"
FULL_CONF="deploy/nginx/${SITE_NAME}.conf"
DEFAULT_REJECT_NAME="00-default-reject"
REJECT_CONF="deploy/nginx/${DEFAULT_REJECT_NAME}.conf"

SSH_OPTS=(-o IdentitiesOnly=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4)

ssh_vps() {
  ssh "${SSH_OPTS[@]}" "${VPS_HOST}" "$@"
}

rsync_to_vps() {
  local src="$1"
  local dest="$2"
  rsync -e "ssh ${SSH_OPTS[*]}" -az "${src}" "${VPS_HOST}:${dest}"
}

# Safety net for the shared server: the whole nginx config is archived first, so any
# change this deploy makes (or that another site's later deploy makes) can be undone with
# one tar command. Prints the archive path.
backup_nginx_config() {
  ssh_vps 'set -euo pipefail; mkdir -p /root/nginx-backups; archive="/root/nginx-backups/nginx-$(date +%F-%H%M%S).tgz"; tar czf "$archive" -C /etc nginx; echo "nginx config archived to $archive"; ls -1t /root/nginx-backups | tail -n +11 | while read -r old; do rm -f "/root/nginx-backups/$old"; done'
}

# An older northernacs config in some other file declares the same server_name. nginx only
# warns about that and keeps whichever file it loads first, so the new HTTPS block could be
# silently ignored. Files that declare only northernacs names are moved aside; a file that
# also names an S-Locator host is never touched and stops the deploy instead.
retire_conflicting_northernacs_files() {
  ssh_vps bash -s <<REMOTE
set -euo pipefail
own_a="/etc/nginx/sites-available/${SITE_NAME}"
own_b="/etc/nginx/sites-enabled/${SITE_NAME}"
retired_dir="/etc/nginx/retired-by-northernacs-deploy"
nginx -T 2>/dev/null | awk '/^# configuration file /{file=\$4; sub(/:\$/,"",file)} /server_name/ && /northernacs\.com/ {print file}' | sort -u | while read -r conflicting; do
  if [[ "\$conflicting" == "\$own_a" || "\$conflicting" == "\$own_b" ]]; then continue; fi
  case "\$conflicting" in
    /etc/nginx/conf.d/*|/etc/nginx/sites-enabled/*|/etc/nginx/sites-available/*) ;;
    *) echo "\$conflicting declares northernacs.com but is not a site file; refusing to move it." >&2; exit 1 ;;
  esac
  if grep -q "s-locator" "\$conflicting"; then
    echo "\$conflicting names both northernacs.com and an S-Locator host; refusing to touch it. Split it by hand." >&2
    exit 1
  fi
  mkdir -p "\$retired_dir"
  echo "Moving old northernacs config \$conflicting to \$retired_dir"
  mv "\$conflicting" "\$retired_dir/\$(basename "\$conflicting").\$(date +%s)"
done
REMOTE
}

# Installs REMOTE_TMP as one nginx site file. Only the named file is touched, so
# another site's config on the same server (for example S-Locator in conf.d) is
# never overwritten. nginx -t must pass before reload; otherwise the previous file
# is restored and nothing is reloaded.
install_site_from_tmp() {
  local site_file_name="$1"
  ssh_vps bash -s <<REMOTE
set -euo pipefail
SITE_AVAILABLE="/etc/nginx/sites-available/${site_file_name}"
SITE_ENABLED="/etc/nginx/sites-enabled/${site_file_name}"
REMOTE_TMP="${REMOTE_TMP}"
BAK="\${SITE_AVAILABLE}.bak"

mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled /var/www/certbot

if [[ -f "\${SITE_AVAILABLE}" ]]; then
  cp -a "\${SITE_AVAILABLE}" "\${BAK}"
fi

cp "\${REMOTE_TMP}" "\${SITE_AVAILABLE}"
ln -sfn "\${SITE_AVAILABLE}" "\${SITE_ENABLED}"

if ! nginx -t; then
  if [[ -f "\${BAK}" ]]; then
    mv "\${BAK}" "\${SITE_AVAILABLE}"
  else
    rm -f "\${SITE_ENABLED}" "\${SITE_AVAILABLE}"
  fi
  nginx -t || true
  exit 1
fi

systemctl reload nginx
rm -f "\${BAK}" "\${REMOTE_TMP}"
REMOTE
}

cert_exists() {
  ssh_vps "test -f '${CERT_PATH}'"
}

install_http_bootstrap() {
  if [[ ! -f "${HTTP_CONF}" ]]; then
    echo "Missing local nginx bootstrap config: ${HTTP_CONF}" >&2
    exit 1
  fi
  rsync_to_vps "${HTTP_CONF}" "${REMOTE_TMP}"
  install_site_from_tmp "${SITE_NAME}"
}

run_certbot() {
  # shellcheck disable=SC2029
  ssh_vps \
    "certbot certonly --webroot -w '${CERTBOT_WEBROOT}' \
      --cert-name '${SITE_NAME}' -d '${CERT_DOMAINS}' \
      --non-interactive --agree-tos \
      --email '${CERTBOT_EMAIL}' \
      --keep-until-expiring --expand \
      --deploy-hook 'systemctl reload nginx'"
}

install_full_ssl() {
  if [[ ! -f "${FULL_CONF}" ]]; then
    echo "Missing local nginx config: ${FULL_CONF}" >&2
    exit 1
  fi
  rsync_to_vps "${FULL_CONF}" "${REMOTE_TMP}"
  install_site_from_tmp "${SITE_NAME}"
}

# Without an explicit default, nginx answers an unknown HTTPS host with the first
# certificate it loaded, which is how northernacs.com once showed another site's
# certificate. This refuses the handshake instead. It is a safety net, so if another
# config already declares a default server (nginx -t rejects the duplicate), the
# file is removed again and the deploy continues.
install_default_reject() {
  rsync_to_vps "${REJECT_CONF}" "${REMOTE_TMP}"
  if ! install_site_from_tmp "${DEFAULT_REJECT_NAME}"; then
    echo "Another config already declares a default HTTPS server; not installing ${DEFAULT_REJECT_NAME}." >&2
    ssh_vps "rm -f '/etc/nginx/sites-enabled/${DEFAULT_REJECT_NAME}' '/etc/nginx/sites-available/${DEFAULT_REJECT_NAME}'"
  fi
}

main() {
  local script_dir repo_root
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  repo_root="$(cd "${script_dir}/../.." && pwd)"
  cd "${repo_root}"

  # The HTTPS config cannot load without a certificate, so the first run serves
  # the HTTP-only config until certbot has issued one.
  backup_nginx_config
  retire_conflicting_northernacs_files

  if ! cert_exists; then
    install_http_bootstrap
  fi
  # Does nothing while the certificate is valid and covers every name.
  run_certbot

  install_full_ssl
  install_default_reject
  echo "nginx site for ${SITE_NAME} installed"
}

main "$@"
