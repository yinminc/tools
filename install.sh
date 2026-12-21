#!/bin/bash
# Fresh dedicated Ubuntu server. Keep this file in /root with mode 600.
# Edit the lines below. Literal values only: no quotes, export or spaces around =.
# Leave passwords blank for hidden prompts. NEVER commit the filled-in file.
: <<'SITE_CONFIG'
SITE=
DOMAIN=
WEB_USER=apache
ADMIN_USER=admin
ADMIN_PASSWORD=
DB_NAME=
DB_USER=
DB_PASSWORD=
PROXY=
NO_PROXY=localhost,127.0.0.1,::1
DOCROOT=.
UPLOAD=assets/upload
PRIVATE=
SWAP_GIB=4
LYRA=yes
MIGRATE_FILES=no
SITE_CONFIG
# bash install.sh [check|install|apply|verify]
set -eu
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
exec /usr/bin/python3 -I - "$0" "$@" <<'SITE_PY'
import os, sys, re, stat, pwd, grp, subprocess as sp, tempfile, getpass, shlex
import shutil, fcntl, json, urllib.parse
SUPPORTED=('24.04',)
from pathlib import Path as P

def need(test, message):
    if not test:
        raise SystemExit('STOP: ' + message)

def log(msg):
    print(msg, flush=True)

def run(*cmd, capture=False, data=None, env=None, cwd='/'):
    p = sp.run(cmd, cwd=cwd, env=env, input=data, text=True,
               stdout=sp.PIPE if capture else None)
    need(not p.returncode, f'{cmd[0]} failed ({p.returncode}). See output above.')
    return p.stdout.strip() if capture else None

def out(*cmd, **kw):
    return run(*cmd, capture=True, **kw)

def save(path, text, mode=0o644, uid=0, gid=0):
    path=P(path)
    need(not path.is_symlink(), 'refusing symlink '+str(path))
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(text.encode())
        os.fchown(f.fileno(),uid,gid)
        os.fchmod(f.fileno(),mode)
    os.replace(f.name,path)

def config(path):
    raw=path.read_text().split(": <<'SITE_CONFIG'\n",1)[1].split('\nSITE_CONFIG\n',1)[0]
    c={}
    for line in raw.splitlines():
        k,sep,v=line.partition('=')
        need(sep and k not in c and re.fullmatch('[A-Z_]+',k),'check config lines')
        c[k]=v
    need(set(c)==set('SITE DOMAIN ADMIN_USER WEB_USER ADMIN_PASSWORD DB_NAME DB_USER DB_PASSWORD PROXY NO_PROXY DOCROOT UPLOAD PRIVATE SWAP_GIB LYRA MIGRATE_FILES'.split()),'missing or unknown config field')
    for k in ['WEB_USER','ADMIN_USER','DB_USER']:
        need(re.fullmatch('[a-z][a-z0-9_-]{0,30}',c[k]) and c[k] not in
             ('root','mysql','www-data','ubuntu','daemon','nobody','sudo','adm','staff','users','system','operator'), 'check '+k)
    need(c['WEB_USER']!=c['ADMIN_USER'] and c['WEB_USER']!='admin','use distinct web and deployment accounts; reserve admin for deployment')
    need(re.fullmatch('[A-Za-z0-9_]{1,60}',c['DB_NAME']),'set DB_NAME (letters, numbers, underscore)')
    label=r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
    need(re.fullmatch(label,c['SITE']) and c['SITE']!='html','set SITE (short host name, also site folder)')
    need(len(c['DOMAIN'])<=249 and all(re.fullmatch(label,x) for x in c['DOMAIN'].split('.')),'set DOMAIN without protocol')
    for k in ['DOCROOT','UPLOAD','PRIVATE']:
        if (k=='DOCROOT' and c[k]=='.') or (k=='PRIVATE' and not c[k]): continue
        need(all(re.fullmatch('[A-Za-z0-9_-]+',p) for p in c[k].split('/')), 'unsafe '+k)
    need(c['DOCROOT']=='.' or c['UPLOAD'].startswith(c['DOCROOT']+'/'),'UPLOAD must be inside DOCROOT')
    need(not c['PRIVATE'] or c['PRIVATE']=='var/private_uploads','use PRIVATE=var/private_uploads or leave empty')
    need(c['MIGRATE_FILES']=='no' or c['PRIVATE'],'migration needs PRIVATE')
    need(c['DOCROOT'] in ('.','www','public') and c['UPLOAD'].removeprefix(c['DOCROOT']+'/') in ('upload','assets/upload'),'check document and upload layout')
    need(c['LYRA'] in ('yes','no') and c['MIGRATE_FILES'] in ('yes','no') and re.fullmatch('[0-9]|1[0-6]',c['SWAP_GIB']),'check options')
    if c['PROXY']:
        need(re.fullmatch(r'http://[A-Za-z0-9.-]+:[0-9]{1,5}',c['PROXY']) and int(c['PROXY'].rsplit(':',1)[1]) in range(1,65536),'PROXY needs http://host:port, no username or password')
        u=urllib.parse.urlsplit(c['PROXY'])
        need(u.scheme=='http' and u.hostname and u.port and not u.username and not u.password and re.fullmatch(r'http://[A-Za-z0-9.-]+:[0-9]+',c['PROXY']),'use http://host:port without credentials')
    need(re.fullmatch(r'[a-zA-Z0-9.,:*/_-]*',c['NO_PROXY']),'check NO_PROXY')
    return c

def secret(k):
    s=C[k]
    if not s:
        import warnings
        warnings.simplefilter('error',getpass.GetPassWarning)
        s=getpass.getpass(k+': ')
        need(s==getpass.getpass('Repeat '+k+': '),'password mismatch')
    need(len(s)>=16 and s.isprintable() and s==s.strip() and (k!='ADMIN_PASSWORD' or ':' not in s),'use 16+ printable characters, no outer whitespace or admin colon')
    return s

def proxy():
    p=C['PROXY']
    vals={'NODE_USE_ENV_PROXY':'1','COREPACK_ENABLE_AUTO_PIN':'0','YARN_NODE_LINKER':'node-modules',
          'YARN_NPM_REGISTRY_SERVER':'https://registry.npmjs.org','YARN_NETWORK_CONCURRENCY':'4'}
    if p:
        for k in ('http_proxy','https_proxy','HTTP_PROXY','HTTPS_PROXY','YARN_HTTP_PROXY','YARN_HTTPS_PROXY','npm_config_https_proxy','npm_config_proxy'):
            vals[k]=p
        vals.update(no_proxy=C['NO_PROXY'],NO_PROXY=C['NO_PROXY'])
    return vals

def check_apache(base):
    target=base/'sites-available/site.conf'
    need(not target.exists() and not target.is_symlink(),'would overwrite '+str(target))
    enabled=base/'sites-enabled'
    active=sorted(str(x) for x in enabled.glob('*.conf') if x.name!='000-default.conf')
    need(not active,'other enabled sites: '+', '.join(active))
    if (base/'apache2.conf').exists():
        log('Existing Apache detected. Verify 000-default has no live traffic. Installation backs up /etc/apache2, changes worker identity and disables the default site.')

def backup_apache(base):
    dest=state/'apache2.before'
    if dest.exists() or not base.is_dir(): return
    with tempfile.TemporaryDirectory(dir=state) as d:
        stage=P(d)/'original'
        run('cp','-a',str(base),str(stage))
        stage.rename(dest)
    log('Original Apache configuration: '+str(dest))

def upgrade(src,dst):
    # Carry only literal configuration data into the new, trusted template.
    need(src!=dst and dst.is_file() and not dst.is_symlink(),'download the new version separately and keep the original install.sh')
    for f in (src,dst):
        need(f.stat().st_uid==0 and not f.stat().st_mode&0o077,'use root-owned mode 600 files')
    config(dst)
    def split(f):
        before,sep,tail=f.read_text().partition(": <<'SITE_CONFIG'\n")
        block,end,after=tail.partition('\nSITE_CONFIG\n')
        need(sep and end,'invalid configuration markers')
        return before+sep,block,end+after
    head,_,body=split(src)
    oldhead,block,oldbody=split(dst)
    need(oldhead==head and oldbody.startswith('\nSITE_CONFIG\n# bash install.sh'),'custom header: update manually')
    backup=dst.with_name('install.sh.before')
    n=1
    while backup.exists() or backup.is_symlink():
        n+=1
        backup=dst.with_name('install.sh.before.'+str(n))
    save(backup,dst.read_text(),0o600)
    save(dst,head+block+body,0o600)
    log(f'Updated install.sh. Private backup: {backup}. Run bash install.sh.')

def preflight():
    need(os.geteuid()==0 and sys.platform=='linux','use root on Ubuntu')
    need(script.parent==P('/root') and script.stat().st_uid==0 and not script.stat().st_mode&0o077,'save in /root and chmod 600 before editing')
    release=dict(s.split('=',1) for s in P('/etc/os-release').read_text().splitlines() if '=' in s)
    need(release.get('ID')=='ubuntu' and release['VERSION_ID'].strip('"') in SUPPORTED and P('/run/systemd/system').is_dir(),'unsupported Ubuntu or no systemd')
    need(out('dpkg','--print-architecture') in ('amd64','arm64'),'unsupported architecture')
    for path in [P('/var/www'),root]:
        need(not path.is_symlink() and (not path.exists() or path.is_dir()),'unsafe '+str(path))
    if not marker.exists():
        check_apache(P('/etc/apache2'))
        # Do not infer site ownership from package files or system database directories.
        # APT can install missing packages on top of the customer's stock image.
        need(not state.is_symlink(),'unsafe bootstrap state')
        for account in (admin,web):
            need(not exists(account),'existing login: '+account+'; choose another account name')
    else:
        old=json.loads(marker.read_text())
        new=json.loads(identity)
        if not (state/'ready').exists():
            for k in ['LYRA','PROXY','NO_PROXY']:
                old[k]=new[k]
        need(old==new,'configuration changed; review state before continuing')
    log(f'{site} / {domain} / {admin} + {web} / {doc} / {pub}')
    if C['PRIVATE']: log('Private storage: '+str(private))
    log('Proxy: '+('configured' if C['PROXY'] else 'direct')+' | DB: '+db+' | migrate files: '+C['MIGRATE_FILES'])

def confirm(message):
    with open('/dev/tty') as t:
        log(message+' Type YES to continue.')
        need(t.readline().strip()=='YES','cancelled')

def fetch(url,dest):
    run('curl','-q','--proto','=https','-fsSL','--retry','2','--connect-timeout','15','--max-time','180',url,'-o',str(dest))

def apt_cmd():
    apt=['apt-get','-o','APT::Update::Error-Mode=any']
    if C['PROXY']:
        for proto in ['http','https']:
            apt+=['-o','Acquire::'+proto+'::Proxy='+C['PROXY']]
    return apt

def packages():
    log('Installing Ubuntu LAMP packages')
    apt=apt_cmd()
    run(*apt,'update')
    # Follow development-tools: LAMP task first, then PHP extensions.
    # On cloud/minimal images without Ubuntu task metadata use the equivalent packages.
    stack=['apache2','mysql-server','libapache2-mod-php','php-mysql']
    trial=sp.run([*apt,'install','--simulate','--no-remove','lamp-server^'],capture_output=True,text=True)
    if trial.returncode==0 and 'lamp-server^' not in trial.stderr:
        run(*apt,'install','--no-remove','-y','lamp-server^')
    run(*apt,'install','--no-remove','-y',*stack,*('sudo software-properties-common php-cli php-xml php-curl php-bcmath php-gd php-mbstring php-zip php-intl php-dev php-pear php-soap php-sqlite3 git openssh-client netcat-openbsd acl ca-certificates curl wget gnupg unzip zip htop build-essential').split())
    run('systemctl','stop','apache2')
    run('systemctl','disable','apache2')
    run('systemctl','enable','--now','mysql')

def node_runtime():
    apt=apt_cmd()
    log('Installing Node.js 24')
    key=P('/usr/share/keyrings/site-node.gpg')
    if not shutil.which('node') or not out('node','-v').startswith('v24.'):
        sources=P('/etc/apt/sources.list.d')
        if not any('deb.nodesource.com/node_24.x' in f.read_text(errors='replace') for f in [*sources.glob('*.list'),*sources.glob('*.sources')]):
            with tempfile.TemporaryDirectory() as d:
                f=P(d)/'node.asc'
                fetch('https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key',f)
                run('gpg','--batch','--dearmor','-o',str(f)+'.gpg',str(f))
                run('install','-m','644',str(f)+'.gpg',str(key))
            save('/etc/apt/sources.list.d/site-node.list',f'deb [signed-by={key}] https://deb.nodesource.com/node_24.x nodistro main\n')
            run(*apt,'update')
        run(*apt,'install','-y','nodejs')
    need(out('node','-v').startswith('v24.'),'expected Node 24')
    if not shutil.which('corepack'):
        run('npm','install','-g','corepack','--registry=https://registry.npmjs.org')
    run('corepack','enable','yarn')

def exists(user):
    try: return pwd.getpwnam(user)
    except KeyError: return None

def sudo_guard():
    # Ubuntu may still grant sudo to %admin. Restrict just this deployment login.
    if admin!='admin': return
    path=P('/etc/sudoers.d/zz-site-admin-no-sudo')
    rule=f'{admin} ALL=(ALL:ALL) !ALL\n'
    need(not path.is_symlink() and (not path.exists() or path.read_text()==rule),'review '+str(path))
    if not path.exists():
        with tempfile.TemporaryDirectory(dir=state) as d:
            candidate=P(d)/'rule'
            save(candidate,rule,0o440)
            run('visudo','-cf',str(candidate))
            save(path,rule,0o440)
    run('visudo','-c','-q')

def check_no_sudo(name):
    rules=[x.strip() for x in out_sudo(name).splitlines() if x.lstrip().startswith('(')]
    if not rules: return
    need(name==admin and re.fullmatch(r'\(ALL\s*:\s*ALL\)\s+!ALL',rules[-1]),'review sudo grants: '+name)
    probe=sp.run(['sudo','-n','-l','-U',name,'--','/usr/bin/id'],capture_output=True)
    need(probe.returncode==1,'unexpected sudo permission: '+name)

def deploy_account():
    u=exists(admin)
    groups={g.gr_name:g for g in grp.getgrall()}
    target=groups.get(admin)
    if target: need(target.gr_gid>0,'unsafe deployment group')
    if u:
        need(u.pw_uid>0 and u.pw_dir==str(home),'unexpected deployment account')
        if target and u.pw_gid==target.gr_gid:
            sudo_guard()
            return
        legacy=groups.get('site-deploy')
        need(legacy and u.pw_gid==legacy.gr_gid,'unexpected deployment group')
        offline_deploy()
        sudo_guard()
        if not target and not legacy.gr_mem and not any(x.pw_gid==legacy.gr_gid and x.pw_uid!=u.pw_uid for x in pwd.getpwall()):
            # Preserve numeric GID and file ownership on upgrades.
            run('groupmod','-n',admin,'site-deploy')
        else:
            if not target: run('groupadd',admin)
            run('usermod','-g',admin,admin)
            for folder in (home,root):
                if folder.is_dir() and not folder.is_symlink():
                    run('find',str(folder),'-xdev','-user',admin,'-group','site-deploy','-exec','chgrp','-h',admin,'{}','+')
    else:
        sudo_guard()
        if not target: run('groupadd',admin)
        run('useradd','-m','-g',admin,'-s','/bin/bash',admin)

def update_group():
    need(marker.exists() and exists(admin),'run install first')
    deploy_account()
    access_checks()
    run('id',admin)
    log('Primary group updated. Site files keep their web group.')

def access_checks():
    for name,group in [(admin,admin),(web,web)]:
        u=pwd.getpwnam(name)
        need(u.pw_uid>0 and u.pw_gid==grp.getgrnam(group).gr_gid and out('id','-nG',name).split()==[group],'unexpected groups: '+name)
        check_no_sudo(name)
    need(pwd.getpwnam(web).pw_shell=='/usr/sbin/nologin' and out('passwd','-S',web).split()[1]=='L','check web login lock')
    need(pwd.getpwnam(admin).pw_dir==str(home),'check admin home')

def out_sudo(name):
    p=sp.run(['sudo','-n','-l','-U',name],capture_output=True,text=True)
    need(p.returncode in (0,1) and (p.returncode==0 or 'not allowed' in p.stdout+p.stderr),'sudo policy check failed')
    return p.stdout+p.stderr

def accounts(password):
    log('Creating least-privilege accounts')
    if not exists(web):
        run('useradd','-r',*(['-g',web] if web in [g.gr_name for g in grp.getgrall()] else ['-U']),'-d','/nonexistent','-s','/usr/sbin/nologin',web)
    deploy_account()
    access_checks()
    if not (state/'password-set').exists():
        run('chpasswd',data=admin+':'+password+'\n')
        save(state/'password-set','done\n',0o600)
    need(not home.is_symlink() and home.stat().st_uid==pwd.getpwnam(admin).pw_uid,'check home owner')
    run('chmod','700',str(home))
    run('install','-d','-m','0755','-o','root','-g','root','/var/www')
    run('install','-d','-m','2750','-o',admin,'-g',web,str(root))
    # root never sources files owned by the deploy user
    lines=['if [ "$(id -un)" = '+admin+' ]; then','  umask 027']
    lines += ['  export '+k+'='+shlex.quote(v) for k,v in proxy().items()]
    lines+=['  export PATH="$HOME/.local/bin:$PATH:$HOME/.config/composer/vendor/bin:$HOME/.composer/vendor/bin"','fi','']
    save('/etc/profile.d/site-deploy.sh','\n'.join(lines))
    if not (state/'hostname-set').exists():
        h=P('/etc/hosts')
        original=h.read_text()
        if not any(site in x.split('#')[0].split()[1:] for x in original.splitlines()):
            save(h,original.rstrip()+'\n127.0.1.1 '+site+'\n')
        run('hostnamectl','set-hostname',site)
        save(state/'hostname-set','done\n',0o600)

def mysql_client(user, password=None):
    # Short-lived mode 600 client config on /run. Never pass passwords in argv or environment variables.
    import contextlib
    @contextlib.contextmanager
    def session():
        options=['--no-defaults']
        with tempfile.TemporaryDirectory(dir='/run') as folder:
            if password is not None:
                file=P(folder)/'client.cnf'
                escaped=password.replace('\\','\\\\').replace('"','\\"')
                save(file,'[client]\npassword="'+escaped+'"\n',0o600)
                options=['--defaults-file='+str(file)]
            yield ['mysql',*options,'--protocol=socket','-u'+user,'--batch','--skip-column-names']
    return session()

def sql_call(cli,query):
    return sp.run(cli,input=query+'\n',text=True,capture_output=True)

def provision_database(cli,password):
    # The system schema is normal, even on a new server. Only touch the selected site.
    probe=sql_call(cli,"SELECT @@partial_revokes;")
    pattern=db if probe.returncode==0 and probe.stdout.strip()=='1' else db.replace('_','\\_')
    quoted=password.replace("'","''")
    result=sql_call(cli,f"""SET SESSION sql_mode='NO_BACKSLASH_ESCAPES';
CREATE USER IF NOT EXISTS '{dbuser}'@'localhost' IDENTIFIED BY '{quoted}';""")
    need(result.returncode==0,'cannot create site user; check password policy and MySQL privileges')
    with mysql_client(dbuser,password) as app:
        need(sql_call(app,'SELECT 1;').returncode==0,'DB_USER already has a different password or cannot log in; supply its current password or choose another DB_USER')
        result=sql_call(cli,f"""CREATE DATABASE IF NOT EXISTS `{db}` CHARACTER SET utf8mb4;
GRANT ALL PRIVILEGES ON `{pattern}`.* TO '{dbuser}'@'localhost';""")
        need(result.returncode==0,'cannot create database or grant site privileges')
        need(sql_call(app,f'USE `{db}`; SELECT 1;').returncode==0,'site database login failed')

def mysql(password):
    if (state/'db-ready').exists():
        log('Database already provisioned; keeping current credentials')
        return
    with mysql_client('root') as cli:
        result=sql_call(cli,'SELECT 1;')
        if result.returncode==0:
            provision_database(cli,password)
        else:
            need('Access denied' in result.stderr,'local MySQL socket unavailable; check systemctl status mysql')
            import warnings
            warnings.simplefilter('error',getpass.GetPassWarning)
            existing=getpass.getpass('Existing MySQL root password (unchanged): ')
            with mysql_client('root',existing) as auth:
                need(sql_call(auth,'SELECT 1;').returncode==0,'MySQL root login failed; credentials unchanged')
                provision_database(auth,password)
    save(state/'db-ready','done\n',0o600)

def swap():
    gib=int(C['SWAP_GIB'])
    active=out('swapon','--noheadings','--show=NAME').splitlines()
    if not gib or (active and '/site.swap' not in active):
        log('Keeping existing swap policy')
        return
    path=P('/site.swap')
    fstab=P('/etc/fstab')
    lines=fstab.read_text()
    if not path.exists():
        if any(len(x.split())>=3 and x.split()[2]=='swap' for x in lines.splitlines() if not x.lstrip().startswith('#')):
            log('Existing fstab swap entry, skipping')
            return
        need(shutil.disk_usage('/').free>(gib+2)*1024**3,'not enough free disk for swap')
        with tempfile.NamedTemporaryFile(dir='/',delete=False) as f:
            temp=f.name
        try:
            run('dd','if=/dev/zero','of='+temp,'bs=1M','count='+str(1024*gib),'status=none')
            run('mkswap',temp)
            os.rename(temp,path)
        finally:
            P(temp).unlink(missing_ok=True)
    need(not path.is_symlink() and path.stat().st_uid==0 and path.stat().st_mode&0o777==0o600,'check swap file')
    if str(path) not in active: run('swapon',str(path))
    if not any(x.split()[:1]==[str(path)] for x in lines.splitlines()):
        save(fstab,lines.rstrip()+'\n/site.swap none swap sw 0 0\n')
        run('systemctl','daemon-reload')

def tools():
    # Use only the configured deployment user for Yarn, Composer and LYRA.
    # Pass a minimal environment after sudo so sudo's env_reset cannot lose the proxy.
    env=dict(proxy(),HOME=str(home),USER=admin,LOGNAME=admin,DEPLOY_USER=admin,
             INSTALL_LYRA=C['LYRA'],PATH='/usr/local/bin:/usr/bin:/bin',LANG='C.UTF-8')
    run('sudo','-n','-u',admin,'-H','--','/usr/bin/env','-i',
        *(k+'='+v for k,v in env.items()),'/bin/bash','--noprofile','--norc','-c',DEPLOY_SCRIPT)

DEPLOY_SCRIPT=r"""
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
"""

def apache_conf():
    old=pub/'files'
    deny_old='' if C['MIGRATE_FILES']=='no' else f'''
    <Directory "{old}">
        Options None
        AllowOverride None
        Require all denied
        <FilesMatch ".*">
            Require all denied
        </FilesMatch>
    </Directory>
    <LocationMatch "(?i)^/{pub.relative_to(doc)}/files(/|$)">
        Require all denied
    </LocationMatch>'''

    return f"""<VirtualHost *:80>
    ServerName {domain}
    ServerAlias www.{domain}
    DocumentRoot "{doc}"
    ErrorLog ${{APACHE_LOG_DIR}}/site-error.log
    CustomLog ${{APACHE_LOG_DIR}}/site-access.log combined
    DirectoryIndex index.php index.html
    <Directory "{root}">
        AllowOverride None
        Options None
        Require all denied
    </Directory>
    <Directory "{doc}">
        AllowOverride All
        Options +FollowSymLinks -Indexes
        Require all granted
    </Directory>
    <Directory "{private}">
        AllowOverride None
        Options None
        Require all denied
    </Directory>
    <Directory "{pub}">
        Options None
        AllowOverride None
        AllowOverrideList None
        AcceptPathInfo Off
        php_admin_flag engine Off
        SetHandler default-handler
        Header always set X-Content-Type-Options "nosniff"
        Require all denied
        <FilesMatch "(?i)^[a-z0-9_-]+[.](jpe?g|png|gif|webp|pdf)$">
            SetHandler default-handler
            Require all granted
        </FilesMatch>
    </Directory>
    {deny_old}
    <DirectoryMatch "(?i)^{root}/(?:[.]git|[.]ssh|[.]yarn|var|vendor|node_modules|logs|cache|tmp|etc|src|config|resources|routes|storage)(/|$)">
        Require all denied
    </DirectoryMatch>
    <LocationMatch "(?i)^/(?:[.]git|[.]ssh|[.]yarn|var|vendor|node_modules|logs|cache|tmp|etc|src|config|resources|routes|storage)(/|$)">
        Require all denied
    </LocationMatch>
    <FilesMatch "(?i)^([.]|dev[.]php$|auth[.]json$|package(-lock)?[.]json$|yarn[.]lock$|.*[.](sql|bak|ini|log|sh|ya?ml)$|composer[.](json|lock)$|web[.]config$)">
        Require all denied
    </FilesMatch>
    <LocationMatch "(?i)(^|/)[.](git|env)(/|$|[.])">
        Require all denied
    </LocationMatch>
</VirtualHost>
"""

def config_server():
    php=out('php','-r',"echo PHP_MAJOR_VERSION.'.'.PHP_MINOR_VERSION;")
    ini=P('/etc/php')/php/'apache2/conf.d'
    need(ini.is_dir(),'mod_php not installed')
    save(ini/'99-site.ini','max_execution_time=60\nmemory_limit=512M\nupload_max_filesize=50M\npost_max_size=55M\nexpose_php=Off\ndisplay_errors=Off\n')
    e=P('/etc/apache2/envvars')
    content=e.read_text()
    for key in ['USER','GROUP']:
        content,n=re.subn('(?m)^export APACHE_RUN_'+key+'=.*$', 'export APACHE_RUN_'+key+'='+web,content)
        need(n==1,'unexpected apache envvars')
    save(e,content)
    if P('/etc/apache2/mods-enabled/mpm_event.load').exists():
        run('a2dismod','mpm_event')
        run('a2enmod','mpm_prefork')
    run('a2enmod','rewrite','headers','ssl','php'+php)
    if P('/etc/apache2/sites-enabled/000-default.conf').exists():
        run('a2dissite','000-default')
    save('/etc/apache2/sites-available/site.conf',apache_conf())
    run('a2ensite','site')
    # Keep the server fail-closed until first apply.
    run('apache2ctl','configtest')

def within(p,base):
    return p==base or base in p.parents

def writable(p):
    return within(p,pub) or bool(C['PRIVATE'] and within(p,private))

def validate_file(p):
    s=p.lstat()
    if stat.S_ISLNK(s.st_mode):
        # Allow internal dependency links only, never follow them for chown/chmod.
        need(p.relative_to(root).parts[0] in ('vendor','node_modules') and
             within(p.resolve(),root) and not writable(p.resolve()),'review symlink: '+str(p))
        return
    need(s.st_dev==root.stat().st_dev and (stat.S_ISDIR(s.st_mode) or
         (stat.S_ISREG(s.st_mode) and s.st_nlink==1)),'mount, hardlink or special file: '+str(p))
    need(not any(x in os.listxattr(p) for x in ('system.posix_acl_access','system.posix_acl_default')) or writable(p),'review existing ACL: '+str(p))

def walk(p):
    yield p
    if not p.is_symlink() and p.is_dir():
        for child in p.iterdir():
            yield from walk(child)

def pending():
    jobs=[]
    old=pub/'files'
    if C['MIGRATE_FILES']=='yes' and old.exists():
        need(old.is_dir(),'old files path is not a directory')
        for p in walk(old):
            dest=private/p.relative_to(pub)
            if p.is_dir():
                need(not dest.exists() or dest.is_dir(),'directory conflict: '+str(dest))
            else:
                need(not dest.exists(),'attachment conflict: '+str(dest))
                jobs.append((p,dest))
    return jobs

def move_files(jobs):
    for p,q in jobs:
        q.parent.mkdir(exist_ok=True,parents=True)
        os.link(p,q,follow_symlinks=False)
        need(q.samefile(p),'move verification failed')
        p.unlink()

def permissions():
    uid=pwd.getpwnam(admin).pw_uid
    group=grp.getgrnam(web).gr_gid
    own=pwd.getpwnam(admin).pw_gid
    for p in walk(root):
        if p.is_symlink(): continue
        d=p.is_dir()
        exe=p.stat().st_mode & 0o100
        if writable(p):
            os.chown(p,uid,group,follow_symlinks=False)
            p.chmod(0o2770 if d else 0o660)
            if d:
                run('setfacl','-b','-k',str(p))
                p.chmod(0o2770)
                run('setfacl','-m',f'd:u::rwx,d:u:{admin}:rwx,d:g::rwx,d:m::rwx,d:o::---',str(p))
        elif any(x in ('.git','.ssh','.yarn','.npmrc','.yarnrc.yml','.netrc','auth.json') or x.startswith('.yarnrc.') for x in p.relative_to(root).parts):
            os.chown(p,uid,own,follow_symlinks=False)
            p.chmod(0o700 if d or exe else 0o600)
        else:
            os.chown(p,uid,group,follow_symlinks=False)
            p.chmod(0o2750 if d else (0o740 if exe else 0o640))

def verify_files():
    access_checks()
    def test(user,*args):
        run('runuser','-u',user,'--','test',*map(str,args))
    test(admin,'-w',root)
    test(web,'-r',doc/'index.php')
    test(web,'!','-w',root.parent)
    test(web,'-w',pub)
    if C['PRIVATE']: test(web,'-w',private)
    if (root/'.git').exists(): test(web,'!','-r',root/'.git')
    owner=pwd.getpwnam(admin).pw_uid
    for p in walk(root):
        validate_file(p)
        if p.is_symlink(): continue
        s=p.stat()
        if not writable(p):
            need(s.st_uid==owner and not s.st_mode&0o022,'unexpected write access: '+str(p))
        elif not p.is_dir(): need(not s.st_mode&0o111,'executable in upload: '+str(p))
    run('apache2ctl','configtest')
    run('systemctl','is-active','mysql')

def offline_deploy():
    for line in out('ps','-eo','uid,comm').splitlines()[1:]:
        uid,name=line.split(None,1)
        need(int(uid)!=pwd.getpwnam(admin).pw_uid,'exit deploy user before applying: '+name)
def offline():
    for line in out('ps','-eo','uid,comm').splitlines()[1:]:
        uid,name=line.split(None,1)
        need(int(uid)!=pwd.getpwnam(web).pw_uid and not name.startswith(('apache2','php-fpm')),'stop web processes: '+name)

def verify_live():
    run('systemctl','is-active','apache2')
    need(any(line.split()==[web,'apache2'] for line in out('ps','-eo','user:40,comm').splitlines()),'check Apache worker user')
    for path in ['/.git/config','/var/private_uploads/probe.txt','/'+str(pub.relative_to(doc))+'/blocked.php']:
        code=out('curl','-q','--noproxy','*','-sS','--max-time','8','-o','/dev/null','-w','%{http_code}','-H','Host: '+domain,'http://127.0.0.1'+path)
        need(code in ('403','404'),'unexpected HTTP '+code+' for '+path+'; review rewrites')
    log('Local checks passed. Test the real site, login, upload and HTTPS separately.')

def apply():
    need((doc/'index.php').is_file(),'deploy index.php first')
    need((root/'.git').is_dir() or not (root/'.git').exists(),'unsupported git worktree')
    confirm('Verified backup? This stops Apache, resets site permissions and starts HTTP. Stop all other writers first.')
    offline_deploy()
    run('systemctl','disable','--now','apache2')
    log('Apache stopped. On failure leave offline until corrected.')
    offline()
    for p in walk(root): validate_file(p)
    for path in [pub,private]:
        need(not path.exists() or path.is_dir(),'check '+str(path))
    for envfile in root.glob('.env*'):
        if not envfile.is_file(): continue
        for line in envfile.read_text(errors='replace').splitlines():
            m=re.match(r'^\s*(?:export\s+)?(STORAGE_PRIVATE_PATH|STORAGE_LOCAL_PATH)\s*=\s*(.*)',line)
            if m and (m[1]=='STORAGE_LOCAL_PATH' or C['PRIVATE']):
                expected=pub if m[1]=='STORAGE_LOCAL_PATH' else private
                need(m[2].strip().strip(chr(34)+chr(39)).rstrip('/') in (str(expected),str(expected.relative_to(root)),''),'review '+m[1]+' in '+str(envfile))
    jobs=pending()
    if jobs:
        confirm(f'Move {len(jobs)} attachments into private storage?')
    pub.mkdir(exist_ok=True,parents=True)
    if C['PRIVATE']: private.mkdir(exist_ok=True,parents=True)
    move_files(jobs)
    permissions()
    verify_files()
    try:
        run('systemctl','start','apache2')
        import time
        time.sleep(1)
        verify_live()
        run('systemctl','enable','apache2')
    except BaseException:
        sp.run(['systemctl','stop','apache2'])
        raise
    log('Applied. No TLS certificate or DNS changes were made.')

def install():
    if (state/'ready').exists():
        update_group()
        log('Host already installed. Deploy as '+admin+' then use apply.')
        return
    log('Using site folder: '+str(root))
    confirm('Dedicated NEW host only: set hostname, create users, install packages and leave Apache stopped until apply.')
    pw='' if (state/'password-set').exists() else secret('ADMIN_PASSWORD')
    dbpw='' if (state/'db-ready').exists() else secret('DB_PASSWORD')
    need(not pw or pw!=dbpw,'use different passwords')
    state.mkdir(mode=0o700,exist_ok=True)
    save(marker,identity,0o600)
    backup_apache(P('/etc/apache2'))
    packages()
    accounts(pw)
    mysql(dbpw)
    config_server()
    node_runtime()
    swap()
    tools()
    save(state/'ready','done\n',0o600)
    log(f'Ready. Apache is offline. su - {admin} ; cd {root} ; deploy, exit, then bash /root/install.sh apply')

def main():
    global C,script,admin,web,home,root,private,pub,doc,site,domain,state,marker,identity,db,dbuser
    action=sys.argv[2:] or ['install']
    script=P(sys.argv[1]).resolve()
    if action==['upgrade']:
        need(os.geteuid()==0 and script.parent==P('/root'),'run from /root')
        upgrade(script,P('/root/install.sh'))
        return
    need(action in (['check'],['install'],['apply'],['verify'],['tools'],['group']),'use check, install, tools, group, apply or verify')
    C=config(script)
    site,domain,admin,web,db,dbuser=[C[k] for k in ('SITE','DOMAIN','ADMIN_USER','WEB_USER','DB_NAME','DB_USER')]
    root=P('/var/www')/site
    home=P('/home')/admin
    doc=root/C['DOCROOT']
    pub=root/C['UPLOAD']
    private=root/'var/private_uploads'
    state=P('/var/lib/site-bootstrap')
    marker=state/'settings'
    identity=json.dumps({k:v for k,v in C.items() if not k.endswith('PASSWORD')},sort_keys=True)
    os.chdir('/')
    os.environ.clear()
    os.environ.update(PATH='/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin',HOME='/root',LANG='C.UTF-8',LC_ALL='C.UTF-8',DEBIAN_FRONTEND='noninteractive',NEEDRESTART_MODE='l')
    os.environ.update(proxy())
    os.umask(0o022)
    preflight()
    if action==['check']:
        log('Read-only preflight passed; no downloads or password tests performed.')
        return
    with open('/run/site-bootstrap.lock','w') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        if action==['install']: install()
        elif action==['group']: update_group()
        elif action==['tools']:
            need(marker.exists() and exists(admin),'finish account creation first')
            tools()
        else:
            need((state/'ready').exists(),'finish install first')
            if action==['apply']: apply()
            else:
                verify_files()
                verify_live()

if __name__=='__main__':
    main()
SITE_PY
