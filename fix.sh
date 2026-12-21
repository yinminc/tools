#!/bin/bash
set -euo pipefail
set +x
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
die(){ echo "STOP: $*" >&2; exit 1; }
[[ $EUID == 0 && $(uname -s) == Linux ]] || die 'Run as root on Ubuntu'
[[ ${1:-} == "" || ${1:-} == check ]] || die 'Usage: bash fix.sh [check]'
export https_proxy="${https_proxy:-${HTTPS_PROXY:-}}"
[[ -n $https_proxy ]] || die 'Set https_proxy in this root shell first. Do not use sudo.'
export http_proxy="${http_proxy:-${HTTP_PROXY:-$https_proxy}}"
export no_proxy="${no_proxy:-${NO_PROXY:-localhost,127.0.0.1,::1}}"
export HTTPS_PROXY="$https_proxy" HTTP_PROXY="$http_proxy" NO_PROXY="$no_proxy"
export NODE_USE_ENV_PROXY=1
for tool in curl wget php node corepack sudo sha384sum; do
  command -v "$tool" >/dev/null || die "Missing $tool"
done
cd /
fetch(){ curl -q -fsSL --proto '=https' --connect-timeout 12 --max-time 120 --retry 1 "$@"; }
if [[ ${1:-} == check ]]; then
  for url in https://registry.npmjs.org/yarn https://repo.yarnpkg.com/4.0.0/packages/yarnpkg-cli/bin/yarn.js https://repo.packagist.org/p2/lyrasoft/cli.json; do
    echo "$url"
    fetch -o /dev/null -w 'HTTP %{http_code}\n' "$url"
  done
  echo 'Root HTTP checks passed. Package installation has not been tested.'
  exit 0
fi
if ! getent passwd admin >/dev/null; then
  read -rp 'Create local admin with disabled password and no sudo? [y/N] ' answer
  [[ $answer == y ]] || die 'No admin account'
  adduser --disabled-password --gecos '' admin
fi
home=$(getent passwd admin | cut -d: -f6)
[[ $(id -u admin) != 0 && $home == /home/admin && -d $home ]] || die 'Check admin UID and home'
export YARN_HTTP_PROXY="$http_proxy" YARN_HTTPS_PROXY="$https_proxy"
sudo -n -u admin -H --preserve-env=http_proxy,https_proxy,no_proxy,HTTP_PROXY,HTTPS_PROXY,NO_PROXY,YARN_HTTP_PROXY,YARN_HTTPS_PROXY,NODE_USE_ENV_PROXY \
  -- /bin/bash --noprofile --norc -se <<'ADMIN'
export DEPLOY_USER=admin INSTALL_LYRA=yes PATH=/usr/local/bin:/usr/bin:/bin
set -euo pipefail
umask 027
[[ $EUID != 0 && $(id -un) == "$DEPLOY_USER" && $HOME == "/home/$DEPLOY_USER" ]] || {
  echo "STOP: wrong deployment identity or HOME" >&2
  exit 1
}
cd "$HOME"
export PATH="$HOME/.local/bin:$PATH:$HOME/.config/composer/vendor/bin:$HOME/.composer/vendor/bin"
export COMPOSER_NO_INTERACTION=1 COREPACK_ENABLE_AUTO_PIN=0
echo "Installing Yarn, Composer and optional LYRA CLI as $(id -un) (HOME=$HOME)"
corepack install yarn@4 -g
corepack yarn --version
if [[ ! -e .yarnrc.yml ]]; then
  printf '%s\n' 'enableMessageNames: false' 'nodeLinker: node-modules' > .yarnrc.yml
fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
if ! command -v composer >/dev/null; then
  mkdir -p "$HOME/.local/bin"
  wget -q --timeout=30 --tries=3 https://raw.githubusercontent.com/composer/getcomposer.org/76a7060ccb93902cd7576b67264ad91c8a2700e2/web/installer -O "$tmp/setup.php" || {
    echo 'Composer installer download failed; check proxy access to raw.githubusercontent.com' >&2
    exit 1
  }
  printf '%s  %s\n' '48e3236262b34d30969dca3c37281b3b4bbe3221bda826ac6a9a62d6444cdb0dcd0615698a5cbe587c3f0fe57a54d8f5' "$tmp/setup.php" | sha384sum -c -
  php "$tmp/setup.php" --quiet --install-dir="$HOME/.local/bin" --filename=composer </dev/null
fi
composer --no-plugins --no-scripts --version
if [[ $INSTALL_LYRA == yes ]]; then
  if ! command -v lyra >/dev/null; then
    curl -qfsSL --proto '=https' --retry 2 --max-time 120 https://raw.githubusercontent.com/lyrasoft/lyra-cli/master/resources/installer/lyra-cli-installer.php -o "$tmp/lyra.php"
    php "$tmp/lyra.php" </dev/null
  fi
  bin=$(composer global config bin-dir --absolute --no-interaction)
  "$bin/lyra" --version
fi
line='export PATH="$HOME/.local/bin:$PATH:$HOME/.config/composer/vendor/bin:$HOME/.composer/vendor/bin"'
grep -Fqx "$line" .bashrc 2>/dev/null || printf '\n%s\n' "$line" >> .bashrc
echo "Deployment tools verified as $DEPLOY_USER"
ADMIN
