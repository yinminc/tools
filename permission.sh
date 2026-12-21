#!/bin/bash
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
exec python3 -I - "$@" <<'PY'
"""Run from /var/www/<site>. Default check; init for empty site; apply offline.
Back up first. Stop web, PHP and job writers. Use a trusted, dedicated host.
Requires Apache 2.4, mod_authz_core and PHP workers running as apache.
"""
import os, sys, stat, pwd, grp, re, subprocess as sp
from pathlib import Path

def require(ok, msg):
    if not ok: raise SystemExit("STOP: "+msg)
def run(*cmd):
    sp.run(cmd, check=True)
def confirm():
    with open("/dev/tty","r") as f:
        print('Backup verified, all writers stopped, remove apache from sudo? Type YES:',flush=True)
        require(f.readline().strip()=='YES','cancelled')
def entries(base):
    yield base
    if base.is_dir() and not base.is_symlink():
        for item in base.iterdir():
            yield from entries(item)
def inspect(p):
    s=p.lstat()
    require(s.st_dev==root.stat().st_dev and not os.path.ismount(p),'mount: '+str(p))
    require(stat.S_ISDIR(s.st_mode) or (stat.S_ISREG(s.st_mode) and s.st_nlink==1),'link or special file: '+str(p))
    require(not any(k in os.listxattr(p) for k in ('system.posix_acl_access','system.posix_acl_default')),'review ACL: '+str(p))
def plan(src,dst):
    moves=[]
    if src.exists():
        for p in entries(src):
            q=dst/p.relative_to(src)
            if p.is_dir():
                require(not q.exists() or q.is_dir(),'directory conflict: '+str(q))
            else:
                require(not q.exists(),'destination exists: '+str(q))
                moves.append((p,q))
    return moves
def migrate(moves):
    for p,q in moves:
        q.parent.mkdir(parents=True,exist_ok=True)
        os.link(p,q,follow_symlinks=False)
        require(p.samefile(q),'verification failed')
        p.unlink()
def mode(p,uid,gid,bits):
    os.chown(p,uid,gid,follow_symlinks=False)
    p.chmod(bits)
def protect():
    mode(root.parent,0,0,0o755)
    if 'sudo' in sp.check_output(['id','-nG','apache'],text=True).split():
        run('gpasswd','-d','apache','sudo')
    require('sudo' not in sp.check_output(['id','-nG','apache'],text=True).split(),'review sudo group')
def offline():
    for line in sp.check_output(['ps','-eo','user:32,comm'],text=True).splitlines():
        cols=line.split()
        if len(cols)>1:
            require(cols[0]!='apache' and not cols[1].startswith(('apache2','php-fpm')),'stop writers first: '+line)
def rules(root,pub,private):
    return f'''# Generated upload policy. Review vhost and Location overrides separately.
<Directory "{root}/.git">
    AllowOverride None
    Require all denied
</Directory>
<Directory "{root}/var">
    AllowOverride None
    Options None
    Require all denied
</Directory>
<Directory "{private}">
    AllowOverride None
    Options None
    Require all denied
</Directory>
<Directory "{pub}">
    AllowOverride None
    AllowOverrideList None
    Options None
    AcceptPathInfo Off
    SetHandler default-handler
    Require all denied
    <FilesMatch "(?i)^[a-z0-9_-]+[.](jpg|jpeg|png|gif|webp|pdf)$">
        SetHandler default-handler
        Require all granted
    </FilesMatch>
</Directory>
<Directory "{pub}/files">
    AllowOverride None
    Options None
    Require all denied
    <FilesMatch ".*">
        Require all denied
    </FilesMatch>
</Directory>
'''
root=Path.cwd()
require(os.geteuid()==0 and root.parent==Path('/var/www') and re.fullmatch('[a-zA-Z0-9_-]+',root.name),'run as root inside /var/www/<site>')
action=sys.argv[1:] or ['check']
require(action in (['init'],['check'],['apply']),'use check, init or apply')
admin=pwd.getpwnam('admin')
web=pwd.getpwnam('apache')
gid=grp.getgrnam('apache').gr_gid
require(admin.pw_uid!=web.pw_uid and min(admin.pw_uid,web.pw_uid)>0 and web.pw_gid==gid,'check users and groups')
pub=root/'www/assets/upload'
private=root/'var/private_uploads'
src=pub/'files'
dst=private/'files'
print('Site:',root,'Public:',pub,'Private:',private,sep='\n',flush=True)
inspect(root.parent)
inspect(root)
if action==['init']:
    require(not any(root.iterdir()),'init only works on an empty site')
    offline()
    confirm()
    protect()
    mode(root,admin.pw_uid,gid,0o2750)
    print('Ready for admin deployment. Run check and apply after deployment.')
    sys.exit()
for p in entries(root): inspect(p)
require((root/'www/index.php').is_file(),'deploy the site first (init for empty directory)')
for p in (pub,private,src,dst):
    require(not p.exists() or p.is_dir(),'not a directory: '+str(p))
for f in root.glob('.env*'):
    if f.is_file():
        for line in f.read_text(errors='replace').splitlines():
            m=re.match(r'^\s*(?:export\s+)?(STORAGE_PRIVATE_PATH|STORAGE_LOCAL_PATH)\s*=\s*(.*)',line)
            if m:
                expected=private if m[1]=='STORAGE_PRIVATE_PATH' else pub
                require(m[2].strip().strip(chr(34)+chr(39)).rstrip('/') in (str(expected),str(expected.relative_to(root))),'review '+m[1])
moves=plan(src,dst)
print('Regular files to move (including hidden files):',len(moves),flush=True)
conf=Path('/etc/apache2/conf-available')/('uploads-'+root.name+'.conf')
policy=rules(root,pub,private)
require(not conf.is_symlink() and (not conf.exists() or conf.read_text()==policy),'review '+str(conf))
run('apache2ctl','configtest')
if action==['check']:
    print('Preview only. Check DocumentRoot, PHP user, storage overrides and backup before apply.')
    sys.exit()
offline()
confirm()
os.umask(0o077)
if not conf.exists():
    with conf.open('x') as f: f.write(policy)
    conf.chmod(0o644)
run('a2enconf',conf.stem)
run('apache2ctl','configtest')
protect()
src.mkdir(parents=True,exist_ok=True)
dst.mkdir(parents=True,exist_ok=True)
migrate(moves)
for p in entries(root):
    directory=p.is_dir()
    if '.git' in p.relative_to(root).parts:
        mode(p,admin.pw_uid,admin.pw_gid,0o700 if directory or p.stat().st_mode&0o100 else 0o600)
    elif p==pub or pub in p.parents or p==private or private in p.parents:
        mode(p,admin.pw_uid,gid,0o2770 if directory else 0o660)
    else:
        mode(p,admin.pw_uid,gid,0o2750 if directory else (0o740 if p.stat().st_mode&0o100 else 0o640))
require(not any(p.is_file() for p in entries(src)),'old files remain')
for p,q in moves: require(q.is_file() and not p.exists(),'verify '+str(q))
for flag,path in [('-r',root/'www/index.php'),('-w',pub),('-w',dst)]:
    run('runuser','-u','apache','--','test',flag,str(path))
run('runuser','-u','apache','--','test','!','-w',str(root))
run('runuser','-u','admin','--','test','-w',str(root))
print('Offline checks passed. Services remain stopped. Verify HTTP denial and authenticated download after startup.')
PY
