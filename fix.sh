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
for tool in curl php node corepack runuser sha384sum; do
  command -v "$tool" >/dev/null || die "Missing $tool"
done
cd /
node -v
php -r 'echo PHP_VERSION, PHP_EOL;'
corepack --version
fetch(){ curl -q -fsSL --proto '=https' --connect-timeout 12 --max-time 120 --retry 1 "$@"; }
if [[ ${1:-} == check ]]; then
  for url in https://registry.npmjs.org/yarn https://repo.yarnpkg.com/4.0.0/packages/yarnpkg-cli/bin/yarn.js https://getcomposer.org/installer https://composer.github.io/installer.sig https://repo.packagist.org/p2/lyrasoft/cli.json; do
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
echo '1/3 Composer'
if ! command -v composer >/dev/null; then
  tmp=$(mktemp -d)
  trap 'rm -rf -- "$tmp"' EXIT
  cd "$tmp"
  fetch -o setup.php https://getcomposer.org/installer
  sig=$(fetch https://composer.github.io/installer.sig)
  [[ $sig =~ ^[0-9a-fA-F]{96}$ ]] || die 'Invalid installer checksum'
  printf '%s  setup.php\n' "$sig" | sha384sum -c -
  php setup.php --install-dir=/usr/local/bin --filename=composer
  cd /
fi
composer --no-plugins --no-scripts --version
# Only pass the deployment environment, never root's other credentials.
for name in $(compgen -e); do
  case "$name" in
    PATH|http_proxy|https_proxy|no_proxy|HTTP_PROXY|HTTPS_PROXY|NO_PROXY|NODE_USE_ENV_PROXY|LANG|TERM) ;;
    *) export -n "$name" ;;
  esac
done
runuser -u admin -- /bin/bash --noprofile --norc -se <<'ADMIN'
set -euo pipefail
export HOME=/home/admin
cd "$HOME"
umask 027
echo '2/3 Yarn 4'
corepack install -g yarn@4
version=$(corepack yarn --version)
[[ $version == 4.* ]] || { echo "Unexpected Yarn $version"; exit 1; }
echo "Yarn $version (corepack yarn)"
echo '3/3 LYRA CLI'
if ! composer global show lyrasoft/cli --no-interaction >/dev/null 2>&1; then
  composer global require lyrasoft/cli --no-interaction --prefer-dist
fi
bin=$(composer global config bin-dir --absolute --no-interaction)
case "$bin" in
  "$HOME/.config/composer/vendor/bin"|"$HOME/.composer/vendor/bin") ;;
  *) echo "Check Composer bin-dir: $bin"; exit 1;;
esac
"$bin/lyra" --version
line='export PATH="$PATH:'"$bin"'"'
grep -Fqx "$line" .bashrc 2>/dev/null || printf '\n%s\n' "$line" >> .bashrc
echo 'OK: Composer, corepack yarn and LYRA verified. Log in again as admin.'
ADMIN
