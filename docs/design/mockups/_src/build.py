#!/usr/bin/env python3
"""Generates the self-contained HTML mockups in docs/design/mockups/. Design artefact, not production code.
Usage: python3 docs/design/mockups/_src/build.py"""
import os, sys
sys.path.insert(0, os.path.dirname(__file__))
from lib import *

OUT = os.path.normpath(os.path.join(os.path.dirname(__file__), '..'))
ring = lambda p: f'<i class="ring" style="--p:{p}%"></i>'
gap = lambda h=26: f'<div style="height:{h}px"></div>'

LOCAL = [("Assets", "folder", "Today, 14:02", "—"), ("Invoices 2026", "folder", "Yesterday, 09:41", "—"), ("Photos", "folder", "12 Dec 2026, 18:20", "—"),
         ("Site", "folder", "Today, 13:48", "—"), ("brand-guidelines.pdf", "doc", "3 Dec 2026, 10:12", "4.8 MB"), ("deploy.sh", "code", "Today, 11:30", "2 KB"),
         ("hero.jpg", "image", "Today, 13:55", "3.2 MB"), ("index.html", "code", "Today, 13:57", "14 KB"), ("notes.md", "doc", "21 Dec 2026, 16:04", "6 KB"),
         ("site-backup.zip", "zip", "24 Dec 2026, 11:05", "182.4 MB"), ("styles.css", "code", "Today, 13:57", "38 KB"), ("team.jpg", "image", "18 Dec 2026, 08:15", "2.7 MB")]
REMOTE = [("assets", "folder", "Today, 13:20", "—"), ("config", "folder", "19 Dec 2026, 22:10", "—"), ("logs", "folder", "Today, 14:01", "—"),
          (".htaccess", "doc", "2 Nov 2026, 09:00", "1 KB"), ("hero.jpg", "image", "Today, 14:02", "3.2 MB", ring(62) + "62%"), ("index.html", "code", "Today, 13:58", "14 KB"),
          ("nginx.conf", "code", "Today, 13:41", "3 KB", ico("pencil", 12) + "Editing"), ("robots.txt", "doc", "2 Nov 2026, 09:00", "1 KB"),
          ("sitemap.xml", "code", "20 Dec 2026, 07:30", "22 KB"), ("styles.css", "code", "Yesterday, 17:12", "37 KB")]
P_LOCAL = [("house", "crc"), ("folder", "Documents")]
P_REMOTE = [("server", "web01"), (None, "var"), (None, "www"), ("folder", "example.com")]
T_LOCAL = [("Documents", "folder", True), ("Downloads", "folder", False)]
T_REMOTE = [("example.com", "server", True), ("media-archive", "cloud", False)]
ST_LOCAL = "12 items, 3 selected (55 KB + 3.2 MB) · 412.6 GB available"
ST_REMOTE = "10 items · web01.example.com"


def left(active=True, sel=(6, 7, 10), **kw):
    return pane(listview(LOCAL, sel=sel, **{k: v for k, v in kw.items() if k in ('drop', 'focus', 'dim', 'h')}), P_LOCAL, active=active,
                tabs=kw.get('tabs', T_LOCAL), status=kw.get('status', ST_LOCAL), banner=kw.get('banner', ''), cls=kw.get('cls', ''))


def right(active=False, sel=(), rows=None, **kw):
    return pane(listview(rows or REMOTE, sel=sel, **{k: v for k, v in kw.items() if k in ('drop', 'focus', 'dim', 'h')}), P_REMOTE, active=active,
                tabs=kw.get('tabs', T_REMOTE), status=kw.get('status', ST_REMOTE), badge=kw.get('badge', badge('SFTP', 'ok')), banner=kw.get('banner', ''), cls=kw.get('cls', ''))


def base(h=520, overlay='', **kw):
    return mainwin(left(tabs=None, status=''), right(tabs=None, status=''), title='Documents', subtitle='Macintosh HD', h=h, overlay=overlay, **kw)


# 01 ---------------------------------------------------------------- main window
def s01():
    return mainwin(left(), right(), title='Documents', subtitle='Macintosh HD — 412.6 GB available', transfers=62)


# 02 ---------------------------------------------------------------- column + icon views, inspector
def s02():
    def col(rows, sel=None):
        return '<div class="col">' + ''.join(f'<div class="row {"sel" if i == sel else ""}"><div class="n">{ico(k, 16, "" if k == "folder" else "c2")}{n}</div>{ico("chev-r", 10, "c3") if k == "folder" else "<span></span>"}</div>' for i, (n, k) in enumerate(rows)) + '</div>'
    c1 = col([(r[0], r[1]) for r in LOCAL[:9]], 2)
    c2 = col([("2026-12 Launch", "folder"), ("Team", "folder"), ("hero-alt.jpg", "image"), ("hero.jpg", "image"), ("office-01.jpg", "image"), ("office-02.jpg", "image")], 3)
    prev = f'<div class="col prev"><div class="thumb" style="width:150px;height:100px"></div><b>hero.jpg</b><span class="hint">JPEG image · 3.2 MB</span><span class="hint">4032 × 2268<br>Modified today, 13:55</span></div>'
    lp = pane(f'<div class="cols">{c1}{c2}{prev}</div>', P_LOCAL + [("folder", "Photos")], active=True, tabs=T_LOCAL, status="1 of 6 selected · 412.6 GB available")
    items = [("assets", "folder"), ("config", "folder"), ("logs", "folder"), (".htaccess", "doc"), ("hero.jpg", "image"), ("index.html", "code"), ("nginx.conf", "code"), ("robots.txt", "doc"), ("sitemap.xml", "code"), ("styles.css", "code")]
    def art(k):
        return '<div class="thumb" style="width:60px;height:42px"></div>' if k == 'image' else ico(k, 48, "" if k == "folder" else "c2")
    grid = '<div class="icons">' + ''.join(f'<div class="ig {"sel" if i == 5 else ""}"><div class="art">{art(k)}</div><span>{n}</span></div>' for i, (n, k) in enumerate(items)) + '</div>'
    rp = pane(grid, P_REMOTE, tabs=T_REMOTE, status=ST_REMOTE, badge=badge('SFTP', 'ok'))
    a = mainwin(lp, rp, title='Photos', subtitle='Macintosh HD', view=2, h=600)
    insp = f'''<div class="flexc" style="align-items:center;gap:8px;padding-top:6px"><div class="thumb" style="width:200px;height:120px"></div><b style="font-size:14px">hero.jpg</b><span class="hint">JPEG image · 3.2 MB</span></div>
<div class="ih">General</div><div class="kv"><span>Kind</span><span>JPEG image</span><span>Size</span><span class="num">3,214,882 bytes</span><span>Where</span><span>~/Documents</span><span>Created</span><span>12 Dec 2026, 18:20</span><span>Modified</span><span>Today, 13:55</span><span>Tags</span><span>{ico("tag", 10, "c-green")} Client</span></div>
<div class="ih">Permissions</div><div class="kv"><span>Owner</span><span>crc · Read &amp; Write</span><span>Group</span><span>staff · Read only</span><span>Everyone</span><span>Read only</span><span>Octal</span><span class="mono">644</span></div>
<div class="ih">Remote counterpart</div><div class="kv"><span>Server</span><span>web01 · SFTP</span><span>State</span><span>Uploading, 62%</span></div>'''
    b = mainwin(left(sel=(6,)), right(), title='Documents', subtitle='Macintosh HD', inspector=insp, h=600, transfers=62)
    return a + gap() + b


# 03 ---------------------------------------------------------------- pane states
def s03():
    def empty(icon, title, text, action='', spinner=False):
        ic = '<i class="spin"></i>' if spinner else f'<span class="big">{ico(icon, 44)}</span>'
        return f'<div class="empty">{ic}<b>{title}</b><p>{text}</p>{action}</div>'
    sk = '<div class="lh c3col"><div>Name</div><div>Date Modified</div><div>Size</div></div><div class="rows" style="padding:8px 14px">' + ''.join(f'<div style="display:flex;gap:10px;height:24px;align-items:center"><div class="skel" style="width:16px;height:14px"></div><div class="skel" style="width:{w}px"></div><span class="sp"></span><div class="skel" style="width:90px"></div><div class="skel" style="width:40px"></div></div>' for w in (120, 180, 90, 150, 200, 110, 140)) + '</div>'
    p_empty = pane(empty('folder', 'Folder Is Empty', 'Drop files here, or press ⇧⌘N to create a folder.'), P_LOCAL + [("folder", "Drafts")], active=True, status='0 items · 412.6 GB available')
    p_load = pane(sk, P_REMOTE, status=f'<i class="spin" style="width:11px;height:11px"></i> Loading… 1,240 items so far', badge=badge('SFTP', 'ok'))
    p_err = pane(empty('warn', 'Can’t Open “config”', 'Permission denied. Your account, deploy, can’t read this folder.', f'<div class="flexr" style="margin-top:6px">{btn("Go Back")}{btn("Try Again")}</div>'), P_REMOTE + [("folder", "config")], active=True, status='Permission denied (SFTP status 3)', badge=badge('SFTP', 'ok'))
    ban = f'<div class="banner warn">{ico("offline", 14, "c-orange")}<span><b>Reconnecting to web01…</b> Attempt 2 of 5, next try in 4 s. Listing shown may be out of date.</span><span class="r"><span class="lnk">Retry Now</span><span class="lnk">Disconnect</span></span></div>'
    p_off = pane(listview(REMOTE, dim=range(10)), P_REMOTE, banner=ban, status='10 items (cached 14:02) · Reconnecting', badge=badge('SFTP', 'warn', 'Reconnecting'))
    p_nc = pane(empty('server', 'Not Connected', 'web01.example.com disconnected after 10 minutes idle.', f'<div class="flexr" style="margin-top:6px">{btn("Connect", "pri")}</div><span class="hint">or press ⌘K to choose another server</span>'), P_REMOTE, active=True, status='Disconnected', badge=badge('SFTP', 'off', 'Disconnected'))
    ban2 = f'<div class="banner err">{ico("warn", 14, "c-red")}<span><b>Connection lost.</b> web01.example.com is unreachable (timed out after 5 attempts). 2 transfers paused.</span><span class="r"><span class="lnk">Reconnect</span><span class="lnk">Show Transfers</span></span></div>'
    p_lost = pane(listview(REMOTE, dim=range(10)), P_REMOTE, banner=ban2, status='Offline · showing cached listing from 14:02', badge=badge('SFTP', 'err', 'Offline'))
    p_search = pane(empty('search', 'No Results for “invoice-2025”', 'Searched Documents and its subfolders.', f'<span class="lnk">Search This Mac</span>'), P_LOCAL, status='0 results')
    p_acc = pane(empty('lock', 'Cleaner Needs Access to “Desktop”', 'macOS protects this folder. Allow access once in System Settings › Privacy &amp; Security › Files &amp; Folders.', btn("Open System Settings", "pri")), [("house", "crc"), ("desktop", "Desktop")], active=True, status='Access not granted')
    w = lambda a, b: mainwin(a, b, title='Documents', subtitle='Macintosh HD', h=430)
    return w(p_empty, p_load) + gap() + w(p_err, p_off) + gap() + w(p_nc, p_lost) + gap() + w(p_acc, p_search)


# 04 ---------------------------------------------------------------- connection manager + editor
def s04():
    def item(icon, name, sub, on=False, st='off'):
        return f'<div class="sb-i {"on" if on else ""}" style="height:40px">{ico(icon, 18, "c-acc")}<div class="flexc" style="line-height:1.2"><span>{name}</span><span class="hint">{sub}</span></div><span class="r"><i class="dot {st}"></i></span></div>'
    lst = f'''<div style="width:250px;flex:none;border-right:.5px solid var(--sep);padding:10px 8px;background:var(--chrome)">
<div class="field ph" style="margin:0 2px 8px">{ico("search", 13)}Search connections</div>
<div class="sb-h">Production</div>{item("server", "web01.example.com", "SFTP · deploy", True, "ok")}{item("cloud", "media-archive", "S3 · eu-north-1")}
<div class="sb-h">Staging</div>{item("server", "staging", "SFTP · deploy")}{item("globe", "files.example.org", "WebDAV · HTTPS")}
<div class="sb-h">Ungrouped</div>{item("server", "legacy-ftp", "FTPS (explicit) · web")}{item("server", "build-box", "SCP · ci")}
<div style="position:absolute;bottom:10px;left:12px" class="flexr"><span class="btn sm">{ico("plus", 12)}</span><span class="btn sm">{ico("ellipsis", 12)}</span></div></div>'''
    form = f'''<div style="flex:1;padding:18px 26px;background:var(--content);overflow:hidden"><div class="form">
<label>Name</label>{field("web01.example.com")}
<label>Protocol</label><div class="flexr">{popup("SFTP (SSH File Transfer)", 230)}<span class="hint">Encrypted</span>{ico("lock", 12, "c-green")}</div>
<label>Server</label><div class="flexr">{field("web01.example.com", "foc", 270)}<span class="c2">Port</span>{field("22", w=56)}</div>
<label>User</label>{field("deploy", w=270)}
<label>Authentication</label>{seg(["Password", "SSH Key", "Agent", "Ask Each Time"], 1)}
<label>Private Key</label><div class="flexr">{field(ico("key", 13, "c2") + "~/.ssh/id_ed25519", w=270)}{btn("Choose…", "sm")}</div>
<label>Passphrase</label><div class="flexr">{field("••••••••••••", w=270)}<span class="hint">{ico("lock", 11)} Stored in Keychain</span></div>
<label>Initial Folder</label>{field("/var/www/example.com", w=270, mono=True)}
<label>Local Folder</label>{field("~/Documents/Site", w=270, mono=True)}
<label>Group</label>{popup("Production", 160)}
<label></label><div class="flexc" style="gap:7px">{chk("Open built-in terminal in the same folder", True)}{chk("Reconnect automatically", True)}{chk("Use ~/.ssh/config for this host", True)}</div>
<label>Host Key</label><div class="flexr"><span class="mono">ED25519 SHA256:n3Xq…Uw9mT4</span><span class="lnk">Show…</span></div>
</div>
<div class="banner" style="margin:16px 0 0;border-radius:8px;border:0">{ico("check", 13, "c-green")}<span>Test succeeded. Connected in 0.4 s, server OpenSSH 9.9.</span></div>
<div class="flexr" style="margin-top:16px">{btn("Test Connection")}<span class="sp"></span>{btn("Duplicate")}{btn("Connect", "pri")}</div></div>'''
    mgr = f'<div class="dialogwin" style="width:900px;height:640px"><div class="lights"><i></i><i></i><i></i></div><div class="dw-bar"><b>Connections</b><span class="sp"></span><span class="hint">6 connections</span></div><div style="display:flex;height:588px;position:relative">{lst}{form}</div></div>'

    def card(title, body, err=''):
        return f'<div class="card" style="padding:14px;width:424px"><b>{title}</b><div class="form" style="grid-template-columns:120px 1fr;margin-top:10px">{body}</div>{err}</div>'
    c_ftp = card('FTP / FTPS', f'<label>Protocol</label>{popup("FTPS (Explicit TLS)", 190)}<label>Server</label><div class="flexr">{field("ftp.example.com", w=170)}<span class="c2">Port</span>{field("21", w=46)}</div><label>Encryption</label>{popup("Require TLS 1.2 or later", 190)}<label>Mode</label>{seg(["Passive", "Active"], 0)}<label>Encoding</label>{popup("UTF-8", 110)}',
                 f'<div class="banner warn" style="margin-top:10px;border-radius:8px;border:0">{ico("warn", 13, "c-orange")}<span>Plain FTP sends passwords unencrypted. Shown only when Protocol is FTP.</span></div>')
    c_s3 = card('S3', f'<label>Provider</label>{popup("Amazon S3", 170)}<label>Endpoint</label>{field("s3.eu-north-1.amazonaws.com", "mono", 230)}<label>Region</label>{popup("eu-north-1", 130)}<label>Access Key ID</label>{field("AKIA••••••••7Q2X", "mono", 190)}<label>Secret Key</label>{field("••••••••••••••••", w=190)}<label>Bucket</label>{field("All buckets", "ph", 190)}<label></label>{chk("Path-style addressing")}')
    c_dav = card('WebDAV', f'<label>URL</label>{field("https://files.example.org/remote.php/dav", "mono", 270)}<label>User</label>{field("crc", w=170)}<label>Password</label>{field("••••••••", w=170)}<label>Authentication</label>{popup("Automatic (Basic / Digest)", 200)}',
                 f'<div class="banner err" style="margin-top:10px;border-radius:8px;border:0">{ico("warn", 13, "c-red")}<span><b>Test failed:</b> the certificate for files.example.org expired on 1 Dec 2026. <span class="lnk">Show Certificate</span></span></div>')
    c_scp = card('SCP', f'<label>Server</label><div class="flexr">{field("build-box.local", w=170)}<span class="c2">Port</span>{field("22", w=46)}</div><label>User</label>{field("ci", w=170)}<label>Authentication</label>{seg(["Password", "SSH Key", "Agent"], 2)}',
                 f'<div class="banner" style="margin-top:10px;border-radius:8px;border:0">{ico("info", 13, "c2")}<span>SCP can’t list folders on its own. Browsing uses the SSH shell; resume is unavailable.</span></div>')
    cards = f'<div class="dialogwin" style="width:900px;padding:14px;background:var(--content)"><div class="flexr" style="align-items:stretch;gap:12px;flex-wrap:wrap">{c_ftp}{c_s3}{c_dav}{c_scp}</div></div>'
    quick = base(420, sheet(f'''<h3>Connect to Server</h3><p>Type an address, or pick a saved connection.</p>
<div class="field foc mono" style="height:30px;margin-top:12px;font-size:13px">{ico("server", 14, "c2")}sftp://deploy@web01.example.com/var/www</div>
<div class="menu" style="display:block;margin-top:6px;box-shadow:none;background:none;border:0;padding:0"><div class="on"><b style="font-weight:400">{ico("server", 14)}&nbsp;web01.example.com</b><span>SFTP · deploy</span></div><div><b style="font-weight:400">{ico("server", 14)}&nbsp;staging</b><span>SFTP · deploy</span></div></div>
<div class="acts"><span class="l">{chk("Save to Connections")}</span>{btn("Cancel")}{btn("Connect", "pri")}</div>''', 500))
    return mgr + gap() + cards + gap() + quick


# 05 ---------------------------------------------------------------- host key trust + credentials
def s05():
    fp = lambda s: f'<div class="field mono" style="display:block;height:auto;padding:7px 9px;white-space:normal;word-break:break-all">{s}</div>'
    first = sheet(f'''<div class="flexr" style="align-items:flex-start;gap:14px"><span class="c2">{ico("server", 40)}</span><div><h3>Verify the Identity of “web01.example.com”</h3>
<p>This is the first time you’re connecting to this server. Compare the fingerprint with one from the server’s administrator before trusting it.</p></div></div>
<div class="form" style="grid-template-columns:90px 1fr;margin-top:14px"><label>Address</label><span>web01.example.com (203.0.113.24), port 22</span><label>Key type</label><span>ED25519</span><label>SHA-256</label>{fp("SHA256:n3XqLr0Vb1h2c7yE5aKqP9dZ8sTfGJmWxUw9mT4oYcA")}</div>
<div class="acts"><span class="l">{btn("Copy Fingerprint", "sm")}</span>{btn("Cancel")}{btn("Connect Once")}{btn("Trust and Connect", "pri")}</div>''', 560)
    changed = sheet(f'''<div class="flexr" style="align-items:flex-start;gap:14px"><span class="c-red">{ico("warn", 40)}</span><div><h3>The Host Key for “web01.example.com” Has Changed</h3>
<p>Cleaner did not connect. Either the server was reinstalled, or someone may be intercepting your connection. Don’t continue unless the administrator confirms the new key.</p></div></div>
<div class="form" style="grid-template-columns:90px 1fr;margin-top:14px"><label>Trusted key</label>{fp("ED25519 SHA256:n3XqLr0Vb1h2c7yE5aKqP9dZ8sTfGJmWxUw9mT4oYcA<br><span class='hint'>Trusted on 3 Sep 2026</span>")}<label>Offered key</label>{fp("<span class='c-red'>ED25519 SHA256:Q7dkP0s2NfUaXy4LwB9eHhR1mCz6vJtK3oGi8ZpTqE</span>")}</div>
<div class="acts"><span class="l">{btn("Replace Trusted Key…", "destr")}</span>{btn("Copy Details")}{btn("Disconnect", "pri")}</div>''', 580)
    confirm = sheet(f'''<span class="c-red">{ico("warn", 36)}</span><h3 style="margin-top:8px">Replace the trusted key for “web01.example.com”?</h3><p>The old key will be forgotten. You can’t undo this.</p>
<div class="acts">{btn("Cancel", "pri")}{btn("Replace and Connect", "destr")}</div>''', 300, 'alert')
    pw = sheet(f'''<div class="flexr" style="align-items:flex-start;gap:14px"><span class="c2">{ico("lock", 36)}</span><div><h3>Enter the Password for “deploy”</h3><p>web01.example.com · SFTP</p></div></div>
<div class="form" style="grid-template-columns:90px 1fr;margin-top:14px"><label>User</label>{field("deploy")}<label>Password</label>{field("••••••••••", "foc")}<label></label>{chk("Remember in Keychain", True)}</div>
<div class="banner err" style="margin-top:12px;border-radius:8px;border:0">{ico("warn", 13, "c-red")}<span>That password wasn’t accepted. 2 attempts left.</span></div>
<div class="acts">{btn("Cancel")}{btn("Connect", "pri")}</div>''', 440)
    otp = sheet(f'''<div class="flexr" style="align-items:flex-start;gap:14px"><span class="c2">{ico("key", 36)}</span><div><h3>Verification Code</h3><p>web01.example.com asks: “Verification code:”</p></div></div>
<div class="field foc mono" style="height:30px;margin-top:14px;font-size:15px;letter-spacing:.3em;justify-content:center">482 91_</div>
<div class="acts">{btn("Cancel")}{btn("Continue", "pri")}</div>''', 380)
    return base(480, first) + gap() + base(500, changed) + gap() + base(360, confirm) + gap() + base(440, pw) + gap() + base(360, otp)


# 06 ---------------------------------------------------------------- transfer queue + conflict resolution
def s06():
    def tr(icon, name, route, pct, rate, eta, state, barcls='', ctl='pause'):
        bar = f'<div class="flexr"><div class="bar {barcls}" style="flex:1"><i style="width:{pct}%"></i></div><span class="s num" style="width:34px;text-align:right">{pct}%</span></div>' if pct is not None else '<span class="s">—</span>'
        return f'<div class="tr"><div>{ico(icon, 14, "c2")}</div><div>{name}</div><div class="s">{route}</div><div>{bar}</div><div class="s">{rate}</div><div class="s">{eta}</div><div class="flexr c2" style="justify-content:flex-end">{state}{ico(ctl, 12) if ctl else ""}</div></div>'
    rows = f'''<div class="tr h"><div></div><div>Name</div><div>From → To</div><div>Progress</div><div>Speed</div><div>Time Left</div><div></div></div>
<div class="tr grp-row"><div>{ico("chev-d", 10, "c2")}</div><div>Upload 3 items to web01</div><div class="s">Documents → /var/www/example.com</div><div><div class="flexr"><div class="bar" style="flex:1"><i style="width:44%"></i></div><span class="s num" style="width:34px;text-align:right">44%</span></div></div><div class="s">2.4 MB/s</div><div class="s">about 5 s</div><div class="flexr c2" style="justify-content:flex-end">{ico("pause", 12)}{ico("xmark", 12)}</div></div>
{tr("up", "&nbsp;&nbsp;hero.jpg", "2.0 of 3.2 MB", 62, "2.4 MB/s", "1 s", "")}
{tr("up", "&nbsp;&nbsp;index.html", "Waiting", None, "", "", "", ctl="")}
{tr("up", "&nbsp;&nbsp;styles.css", "<span class='c-orange'>Needs decision: file exists</span>", None, "", "", "<span class='lnk'>Resolve…</span>", ctl="")}
{tr("down", "db-dump-2026-12-26.sql.gz", "web01:/backups → Downloads", 31, "11.8 MB/s", "2 min", "")}
{tr("down", "logs-december.tar", "web01:/var/log → Downloads", 18, "—", "Paused", "", "pau", "play")}
{tr("up", "video-teaser.mov", "<span class='c-red'>Failed: connection reset by server</span>", 73, "", "", "<span class='lnk'>Retry</span>", "err", "")}
{tr("check", "<span class='c2'>brand-guidelines.pdf</span>", "Documents → files.example.org/shared · done 14:01", 100, "", "", "", "ok", "search")}'''
    panel = f'''<div class="bottom" style="height:300px"><div class="bh">{seg(["Transfers", "Terminal"], 0)}{seg(["All 7", "Active 3", "Failed 1", "Done 1"], 0)}<span class="sp"></span><span class="hint num">14.2 MB/s total · 2 min left</span>{btn("Pause All", "sm")}{btn("Clear Completed", "sm")}<span class="c2">{ico("xmark", 13)}</span></div><div style="flex:1;overflow:hidden">{rows}</div></div>'''
    a = mainwin(left(), right(), title='Documents', subtitle='Macintosh HD', transfers=44, panel_on='transfers', bottom=panel)
    def side(title, icon, date, size, newer=False):
        return f'<div class="card" style="flex:1;padding:12px"><span class="hint">{title}</span><div class="flexr" style="margin-top:8px;gap:10px">{ico(icon, 32, "c2")}<div class="flexc"><b>styles.css</b><span class="hint num">{size}</span><span class="hint">{date}{" · <b>newer</b>" if newer else ""}</span></div></div></div>'
    conflict = sheet(f'''<h3>“styles.css” already exists in “example.com”</h3><p>Uploading to web01.example.com:/var/www/example.com</p>
<div class="flexr" style="margin-top:14px;align-items:stretch">{side("Your file (source)", "code", "Today, 13:57", "38,112 bytes", True)}<span class="c2" style="align-self:center">{ico("arrow-r", 18)}</span>{side("On the server (destination)", "code", "Yesterday, 17:12", "37,480 bytes")}</div>
<div class="flexr" style="margin-top:14px">{chk("Apply to all 4 remaining conflicts", False)}<span class="sp"></span><span class="lnk">Compare…</span></div>
<div class="acts"><span class="l">{btn("Stop")}</span>{btn("Skip")}{btn("Keep Both")}{btn("Replace", "pri")}</div>''', 600)
    resume = sheet(f'''<h3>Resume “logs-december.tar”?</h3><p>A partial copy (212 MB of 1.18 GB) exists in “Downloads”. The server file hasn’t changed since the transfer started.</p>
<div class="acts"><span class="l">{btn("Skip")}</span>{btn("Start Over")}{btn("Resume", "pri")}</div>''', 460)
    pop = f'''<div class="pop" style="right:250px;top:50px;width:320px"><div class="flexr"><b>Transfers</b><span class="sp"></span><span class="lnk" style="font-size:12px">Show All</span></div>
<div class="flexc" style="gap:10px;margin-top:10px;font-size:12px"><div><div class="flexr">{ico("up", 13, "c2")}hero.jpg<span class="sp"></span><span class="hint num">2.4 MB/s</span></div><div class="bar" style="margin-top:5px"><i style="width:62%"></i></div></div>
<div><div class="flexr">{ico("down", 13, "c2")}db-dump-2026-12-26.sql.gz<span class="sp"></span><span class="hint num">2 min</span></div><div class="bar" style="margin-top:5px"><i style="width:31%"></i></div></div>
<div class="flexr">{ico("warn", 13, "c-orange")}1 conflict needs a decision<span class="sp"></span><span class="lnk">Resolve…</span></div></div></div>'''
    b = mainwin(left(tabs=None, status=''), right(tabs=None, status=''), title='Documents', subtitle='Macintosh HD', transfers=44, h=420, overlay=pop)
    return a + gap() + base(500, conflict) + gap() + base(360, resume) + gap() + b


# 07 ---------------------------------------------------------------- folder sync
def s07():
    setup = f'''<div class="dialogwin" style="width:760px"><div class="lights"><i></i><i></i><i></i></div><div class="dw-bar"><b>Synchronise Folders</b></div><div style="padding:20px 24px;background:var(--content)">
<div class="flexr" style="align-items:stretch;gap:12px"><div class="card" style="flex:1;padding:12px"><span class="hint">Left</span><div class="flexr" style="margin-top:6px">{ico("folder", 20)}<div class="flexc"><b>Site</b><span class="hint mono">~/Documents/Site</span></div></div></div>
<span class="c-acc" style="align-self:center">{ico("arrow-r", 22)}</span>
<div class="card" style="flex:1;padding:12px"><span class="hint">Right</span><div class="flexr" style="margin-top:6px">{ico("server", 20, "c-acc")}<div class="flexc"><b>example.com</b><span class="hint mono">web01:/var/www/example.com</span></div></div></div></div>
<div class="form" style="margin-top:18px"><label>Mode</label>{seg([ico("arrow-r", 12) + "One-Way", ico("sync", 12) + "Two-Way", ico("equal", 12) + "Mirror"], 0)}
<label></label><span class="hint">Copies new and changed items from left to right. Nothing is deleted on either side.</span>
<label>Direction</label>{popup("Left to right", 150)}
<label>Compare by</label>{popup("Size and modification date", 220)}
<label>Skip</label>{field(".DS_Store, .git, node_modules, *.tmp", "mono", 330)}
<label></label><div class="flexc" style="gap:7px">{chk("Include hidden items")}{chk("Move deleted items to Trash where possible", True)}{chk("Preserve modification dates", True)}</div></div>
<div class="flexr" style="margin-top:20px"><span class="hint">Nothing changes until you review the preview.</span><span class="sp"></span>{btn("Cancel")}{btn("Compare…", "pri")}</div></div></div>'''
    def r(l, act, rr, cls='', why=''):
        colors = {'copy': 'c-green', 'upd': 'c-acc', 'del': 'c-red', 'conf': 'c-orange', 'same': 'c3'}
        icn = {'copy': 'arrow-r', 'upd': 'arrow-r', 'del': 'trash', 'conf': 'warn', 'same': 'equal', 'copyl': 'arrow-l'}
        label = {'copy': 'Copy', 'upd': 'Update', 'del': 'Delete', 'conf': 'Conflict', 'same': 'Same', 'copyl': 'Copy'}
        return f'<div class="tr {cls}" style="grid-template-columns:22px 1fr 150px 1fr 190px">{chk("", act != "same")}<div>{l}</div><div class="flexr {colors.get(act, "c-green")}" style="gap:5px;font-weight:500">{ico(icn[act], 13)}{label[act]}{ico("updown", 10, "c3")}</div><div>{rr}</div><div class="s">{why}</div></div>'
    f = lambda k, n, m='': f'<span class="flexr" style="gap:6px">{ico(k, 14, "" if k == "folder" else "c2")}{n}<span class="hint num">{m}</span></span>'
    none = '<span class="c3">—</span>'
    prev = f'''<div class="dialogwin" style="width:1100px"><div class="lights"><i></i><i></i><i></i></div><div class="dw-bar"><b>Sync Preview</b><span class="hint">Site {ico("arrow-r", 11)} web01:/var/www/example.com · One-Way</span><span class="sp"></span>{seg(["All 214", "Changes 9", "Conflicts 1"], 1)}<div class="field ph" style="width:150px">{ico("search", 13)}Filter</div></div>
<div style="background:var(--content)"><div class="tr h" style="grid-template-columns:22px 1fr 150px 1fr 190px"><div></div><div>Left · ~/Documents/Site</div><div>Action</div><div>Right · /var/www/example.com</div><div>Reason</div></div>
{r(f("folder", "assets/img"), "copy", none, why="Only on left · 14 items, 8.1 MB")}
{r(f("image", "hero.jpg", "3.2 MB"), "copy", none, why="Only on left")}
{r(f("code", "index.html", "14 KB · Today 13:57"), "upd", f("code", "index.html", "14 KB · Today 13:20"), why="Left is newer")}
{r(f("code", "styles.css", "38 KB · Today 13:57"), "upd", f("code", "styles.css", "37 KB · Yesterday"), why="Left is newer, size differs")}
{r(f("code", "sitemap.xml", "21 KB · 18 Dec"), "conf", f("code", "sitemap.xml", "22 KB · 20 Dec"), why="Right is newer. One-way would overwrite it")}
{r(f("doc", "robots.txt", "1 KB"), "same", f("doc", "robots.txt", "1 KB"), "", "Identical")}
{r(none, "same", f("code", "nginx.conf", "3 KB"), "", "Only on right · kept (One-Way)")}
<div style="height:40px"></div></div>
<div class="flexr" style="padding:12px 16px;border-top:.5px solid var(--sep)"><span class="chip c-green">{ico("arrow-r", 12)}2 copy · 11.3 MB</span><span class="chip c-acc">{ico("arrow-r", 12)}2 update</span><span class="chip c-red">{ico("trash", 12)}0 delete</span><span class="chip c-orange">{ico("warn", 12)}1 conflict</span><span class="hint">205 identical</span><span class="sp"></span>{btn("Back")}{btn("Save as Preset…")}{btn("Synchronise 4 Items", "pri")}</div></div>'''
    def state(inner):
        return f'<div class="dialogwin" style="width:540px;height:210px;display:flex;background:var(--content)">{inner}</div>'
    comparing = state(f'<div class="empty"><i class="spin"></i><b>Comparing Folders…</b><p>1,932 items checked · reading /var/www/example.com/assets</p>{btn("Stop")}</div>')
    insync = state(f'<div class="empty"><span class="big c-green">{ico("check", 40, "c-green")}</span><b>Folders Are in Sync</b><p>214 items compared. Nothing to copy or delete.</p>{btn("Done", "pri")}</div>')
    err = state(f'<div class="empty"><span class="big">{ico("offline", 40, "c-orange")}</span><b>Comparison Paused</b><p>Lost connection to web01 after 1,932 items. Reconnecting, attempt 2 of 5…</p><div class="flexr">{btn("Stop")}{btn("Retry Now")}</div></div>')
    mirror = f'''<div class="dialogwin" style="width:540px;height:210px;background:var(--content);padding:20px"><div class="flexr" style="align-items:flex-start;gap:12px"><span class="c-red">{ico("warn", 34)}</span><div><b style="font-size:15px">Mirror will delete 38 items on the right</b><p class="hint" style="margin-top:4px">Items that exist only in web01:/var/www/example.com are removed so it matches the left folder exactly. Remote deletions can’t be undone.</p></div></div>
<div class="flexr" style="margin-top:44px"><span class="lnk">Review Deletions</span><span class="sp"></span>{btn("Cancel", "pri")}{btn("Mirror and Delete 38 Items", "destr")}</div></div>'''
    return setup + gap() + prev + gap() + f'<div class="flexr" style="gap:20px;align-items:flex-start">{comparing}{insync}</div>' + gap(20) + f'<div class="flexr" style="gap:20px;align-items:flex-start">{err}{mirror}</div>'


# 08 ---------------------------------------------------------------- batch rename
def s08():
    def rule(n, kind, body):
        return f'<div class="grp" style="margin-top:8px"><div><span class="c3">{ico("list", 12)}</span>{popup(kind, 130)}{body}<span class="r">{ico("plus", 13)}{ico("xmark", 13)}</span></div></div>'
    def pr(a, b, cls='', note=''):
        return f'<div class="tr" style="grid-template-columns:1fr 20px 1fr 130px"><div class="s">{a}</div>{ico("arrow-r", 11, "c3")}<div class="{cls}">{b}</div><div class="s {cls}">{note}</div></div>'
    body = f'''<h3>Rename 6 Items</h3><p>in Documents › Photos</p>
{rule(1, "Replace Text", f'<span class="c2">Find</span>{field("IMG_", "mono", 110)}<span class="c2">Replace with</span>{field("launch-", "mono foc", 110)}{chk("Regex")}')}
{rule(2, "Number", f'<span class="c2">Start at</span>{field("1", w=40)}<span class="c2">Digits</span>{field("3", w=34)}{popup("After name", 110)}<span class="c2">Separator</span>{field("-", w=30)}')}
{rule(3, "Change Case", f'{seg(["lowercase", "UPPERCASE", "Title Case"], 0)}<span class="c2">Apply to</span>{popup("Name and extension", 160)}')}
<div class="gh">Preview</div>
<div class="card" style="overflow:hidden"><div class="tr h" style="grid-template-columns:1fr 20px 1fr 130px;display:grid"><div>Current Name</div><div></div><div>New Name</div><div></div></div>
{pr("IMG_4410.JPG", "launch-4410-001.jpg")}{pr("IMG_4411.JPG", "launch-4411-002.jpg")}{pr("IMG_4412.JPG", "launch-4412-003.jpg")}{pr("IMG_4413.HEIC", "launch-4413-004.heic")}
{pr("team photo.jpg", "team photo-005.jpg", "c3", "No match for rule 1")}{pr("IMG_4410 copy.JPG", "launch-4410 copy-006.jpg")}</div>
<div class="acts"><span class="l"><span class="hint">{ico("check", 11, "c-green")} No name conflicts · ⌘Z undoes the rename</span></span>{btn("Cancel")}{btn("Rename 6 Items", "pri")}</div>'''
    err = f'''<h3>Rename 6 Items</h3><p>in Documents › Photos</p>
{rule(1, "Replace Text", f'<span class="c2">Find</span>{field("IMG_\\d+", "mono", 110)}<span class="c2">Replace with</span>{field("launch", "mono foc", 110)}{chk("Regex", True)}')}
<div class="gh">Preview</div><div class="card" style="overflow:hidden">{pr("IMG_4410.JPG", "launch.JPG", "c-red", "Duplicate name")}{pr("IMG_4411.JPG", "launch.JPG", "c-red", "Duplicate name")}{pr("IMG_4413.HEIC", "launch.HEIC")}</div>
<div class="acts"><span class="l"><span class="hint c-red">{ico("warn", 11)} 4 items would get the same name. Add a Number rule.</span></span>{btn("Cancel")}{btn("Rename 6 Items", "pri dis")}</div>'''
    return base(660, sheet(body, 720)) + gap() + base(440, sheet(err, 720))


# 09 ---------------------------------------------------------------- terminal, archive browsing, remote editing
def s09():
    arch_rows = [("css", "folder", "24 Dec 2026, 11:04", "—"), ("img", "folder", "24 Dec 2026, 11:04", "—"), ("index.html", "code", "24 Dec 2026, 10:58", "13 KB"), ("nginx.conf", "code", "19 Dec 2026, 22:10", "3 KB"), ("README.md", "doc", "2 Nov 2026, 09:00", "2 KB")]
    ban = f'<div class="banner">{ico("zip", 14, "c2")}<span>Browsing archive <b>site-backup.zip</b> · read-only · 1,204 items, 182.4 MB (611 MB unpacked)</span><span class="r"><span class="lnk">Extract All…</span></span></div>'
    lp = pane(listview(arch_rows, sel=(3,)), P_LOCAL + [("zip", "site-backup.zip"), ("folder", "site")], tabs=[("Documents", "folder", False), ("site-backup.zip", "zip", True)], banner=ban, status='5 items, 1 selected (3 KB) · inside site-backup.zip')
    rban = f'<div class="banner">{ico("pencil", 14, "c-acc")}<span><b>nginx.conf</b> is open in BBEdit. Saved changes upload automatically · last upload 14:02:11</span><span class="r"><span class="lnk">Upload Now</span><span class="lnk">Stop Editing</span></span></div>'
    rows = [r if r[0] != 'hero.jpg' else ("hero.jpg", "image", "Today, 14:02", "3.2 MB") for r in REMOTE]
    rp = pane(listview(rows, sel=(6,)), P_REMOTE, active=True, tabs=T_REMOTE, banner=rban, badge=badge('SFTP', 'ok'), status='10 items, 1 selected (3 KB) · 1 file being edited')
    term = f'''<div class="bottom" style="height:240px"><div class="bh">{seg(["Transfers", "Terminal"], 1)}<span class="badge"><i class="dot ok"></i>deploy@web01</span><span class="hint mono">/var/www/example.com</span><span class="sp"></span>{chk("Follow active pane", True)}<span class="c2 flexr">{ico("plus", 13)}{ico("xmark", 13)}</span></div>
<div class="term"><span class="p">deploy@web01</span>:<span class="d">/var/www/example.com</span>$ nginx -t
nginx: the configuration file /etc/nginx/nginx.conf syntax is ok
nginx: configuration file /etc/nginx/nginx.conf test is successful
<span class="p">deploy@web01</span>:<span class="d">/var/www/example.com</span>$ sudo systemctl reload nginx
<span class="p">deploy@web01</span>:<span class="d">/var/www/example.com</span>$ tail -n 2 logs/access.log
203.0.113.9 - - [27/Dec/2026:14:02:31 +0000] "GET / HTTP/2.0" 200 14211
203.0.113.9 - - [27/Dec/2026:14:02:31 +0000] "GET /styles.css HTTP/2.0" 200 38112
<span class="p">deploy@web01</span>:<span class="d">/var/www/example.com</span>$ <span class="cur"></span></div></div>'''
    a = mainwin(lp, rp, title='example.com', subtitle='web01.example.com — SFTP', sel='web01.example.com', panel_on='terminal', bottom=term)
    def tstate(inner, hd):
        return f'<div class="dialogwin" style="width:620px;height:190px;display:flex;flex-direction:column;background:var(--content)"><div class="bh">{seg(["Transfers", "Terminal"], 1)}{hd}</div>{inner}</div>'
    t1 = tstate(f'<div class="term"><span class="c2">Connecting to web01.example.com as deploy…</span>\n<span class="cur"></span></div>', '<span class="badge"><i class="dot warn"></i>Connecting</span>')
    t2 = tstate(f'<div class="banner err">{ico("warn", 13, "c-red")}<span>Session ended: connection to web01 was lost. Scrollback is kept.</span><span class="r"><span class="lnk">Reconnect</span></span></div><div class="term" style="opacity:.55"><span class="p">deploy@web01</span>:<span class="d">~</span>$ tail -f logs/access.log\nclient_loop: send disconnect: Broken pipe</div>', '<span class="badge"><i class="dot err"></i>Disconnected</span>')
    t3 = tstate(f'<div class="empty"><span class="big">{ico("terminal", 34)}</span><b>No Terminal for “media-archive”</b><p>The built-in terminal needs an SSH connection. S3, WebDAV and FTP servers don’t offer a shell.</p></div>', '')
    e1 = f'<div class="dialogwin" style="width:620px;background:var(--content)"><div class="banner warn" style="border:0">{ico("warn", 14, "c-orange")}<span><b>nginx.conf changed on the server</b> since you opened it (14:05, by root). Your saved changes aren’t uploaded yet.</span><span class="r"><span class="lnk">Compare…</span><span class="lnk">Overwrite</span><span class="lnk">Discard Mine</span></span></div><div class="banner err" style="border:0">{ico("warn", 14, "c-red")}<span><b>Upload of nginx.conf failed</b>: connection lost. Your edits are safe in the local copy. Will retry when reconnected.</span><span class="r"><span class="lnk">Retry Now</span><span class="lnk">Show Local Copy</span></span></div><div class="banner" style="border:0"><i class="ring" style="--p:70%"></i><span>Uploading <b>nginx.conf</b>… 2 KB of 3 KB</span></div></div>'
    return a + gap() + f'<div class="flexr" style="gap:20px;align-items:flex-start">{t1}{t2}</div>' + gap(20) + f'<div class="flexr" style="gap:20px;align-items:flex-start">{t3}{e1}</div>'


# 10 ---------------------------------------------------------------- Quick Look
def s10():
    def ql(inner, title, w=560, h=400):
        return f'''<div class="pop" style="left:50%;top:50%;transform:translate(-50%,-50%);width:{w}px;height:{h}px;padding:0;overflow:hidden;display:flex;flex-direction:column">
<div class="flexr" style="height:44px;padding:0 12px;flex:none"><span class="c2">{ico("xmark", 13)}</span><b style="margin-left:6px">{title}</b><span class="sp"></span>{btn("Open with Preview", "sm")}<span class="c2">{ico("share", 14)}</span></div>
<div style="flex:1;display:flex;background:var(--content)">{inner}</div></div>'''
    loaded = ql('<div class="thumb" style="flex:1;border-radius:0;box-shadow:none"></div>', 'hero.jpg')
    loading = ql(f'<div class="empty"><span class="big">{ico("image", 56)}</span><b>hero.jpg</b><p>Fetching preview from web01… <span class="num">2.0 of 3.2 MB</span></p><div class="bar" style="width:220px"><i style="width:62%"></i></div><span class="lnk" style="margin-top:6px">Cancel</span></div>', 'hero.jpg', 460, 320)
    big = ql(f'<div class="empty"><span class="big">{ico("zip", 56)}</span><b>db-dump-2026-12-26.sql.gz</b><p>Gzip archive · 1.4 GB · on web01<br>Previewing downloads the whole file.</p><div class="flexr">{btn("Download and Preview")}</div></div>', 'db-dump-2026-12-26.sql.gz', 460, 320)
    err = ql(f'<div class="empty"><span class="big">{ico("offline", 50)}</span><b>Preview Unavailable</b><p>web01 is offline. The file’s details are shown from the last listing.</p><div class="kv" style="text-align:left"><span>Size</span><span>3.2 MB</span><span>Modified</span><span>Today, 14:02</span></div>{btn("Reconnect")}</div>', 'hero.jpg', 460, 340)
    a = mainwin(left(sel=(6,)), right(), title='Documents', subtitle='Macintosh HD', overlay=loaded, h=620)
    w = lambda o, h=440: mainwin(left(active=False, sel=(), tabs=None, status=''), right(active=True, sel=(4,), tabs=None, status=''), title='example.com', subtitle='web01.example.com — SFTP', sel='web01.example.com', overlay=o, h=h)
    return a + gap() + w(loading) + gap() + w(big) + gap() + w(err)


# 11 ---------------------------------------------------------------- settings
def s11():
    tabs = [("gear", "General"), ("eye", "Appearance"), ("columns", "Panes"), ("transfers", "Transfers"), ("server", "Connections"), ("pencil", "Editing"), ("terminal", "Terminal"), ("cmd", "Shortcuts")]
    def win(on, body, h):
        tb = ''.join(f'<div class="flexc" style="align-items:center;gap:3px;padding:6px 10px;border-radius:9px;font-size:11px;{"background:var(--fill2);color:var(--accent)" if i == on else "color:var(--label2)"}">{ico(ic, 20)}{n}</div>' for i, (ic, n) in enumerate(tabs))
        return f'<div class="dialogwin" style="width:720px"><div class="lights"><i></i><i></i><i></i></div><div style="text-align:center;font-weight:650;padding:14px 0 6px">{tabs[on][1]}</div><div class="flexr" style="justify-content:center;gap:2px;padding-bottom:10px;border-bottom:.5px solid var(--sep)">{tb}</div><div style="padding:8px 60px 26px;background:var(--content);height:{h}px">{body}</div></div>'
    row = lambda l, r: f'<div>{l}<span class="r">{r}</span></div>'
    sw = lambda on=True: f'<i class="sw {"on" if on else ""}"></i>'
    appearance = f'''<div class="gh">Look</div><div class="grp">{row("Appearance", seg(["Auto", "Light", "Dark"], 0))}{row("Accent colour", "Follows System Settings")}{row("Sidebar icon size", popup("Medium", 100))}</div>
<div class="gh">File lists</div><div class="grp">{row("Density", seg(["Compact", "Regular", "Comfortable"], 1))}{row("Text size", f'<span class="num">13 pt</span>' + '<div class="bar" style="width:120px"><i style="width:50%"></i></div>')}{row("Alternating row backgrounds", sw())}{row("Show file extensions", sw())}{row("Show hidden files", sw(False))}{row("Use relative dates (Today, Yesterday)", sw())}</div>
<div class="gh">Active pane</div><div class="grp">{row("Emphasise the active pane", popup("Standard", 120))}{row("Dim file icons in the inactive pane", sw(False))}</div>'''
    transfers = f'''<div class="gh">Queue</div><div class="grp">{row("Simultaneous transfers per server", popup("3", 60))}{row("When a file already exists", popup("Ask", 150))}{row("Resume interrupted transfers automatically", sw())}{row("Verify after upload (checksum when supported)", sw(False))}{row("Limit speed", f'{field("No limit", "ph", 90)}')}</div>
<div class="gh">When finished</div><div class="grp">{row("Notify when a transfer finishes in the background", sw())}{row("Remove completed transfers", popup("When Cleaner quits", 170))}{row("Preserve modification dates", sw())}</div>'''
    conns = f'''<div class="gh">Security</div><div class="grp">{row("Unknown host keys", popup("Always ask", 150))}{row("Warn before using unencrypted FTP", sw())}{row("Store passwords in Keychain", sw())}{row("Known hosts", btn("Manage…", "sm"))}</div>
<div class="gh">Sessions</div><div class="grp">{row("Disconnect when idle for", popup("10 minutes", 120))}{row("Reconnect automatically", popup("Up to 5 attempts", 150))}{row("Keep-alive interval", popup("30 seconds", 120))}</div>'''
    return win(1, appearance, 580) + gap() + win(3, transfers, 420) + gap() + win(4, conns, 420)


# 12 ---------------------------------------------------------------- onboarding
def s12():
    def step(n, icon, title, text, body, primary, secondary=''):
        dots = ''.join(f'<i class="dot" style="background:var(--{"accent" if i == n else "label3"})"></i>' for i in range(3))
        return f'''<div class="dialogwin" style="width:560px;height:470px;display:flex;flex-direction:column;align-items:center;padding:44px 48px 24px;text-align:center;background:var(--glassthick)">
<span class="c-acc">{ico(icon, 56)}</span><h3 style="font-size:22px;font-weight:700;margin-top:14px">{title}</h3><p class="c2" style="margin-top:6px;max-width:400px">{text}</p>
<div style="margin-top:20px;width:100%;text-align:left">{body}</div><span class="sp"></span>
<div class="flexr" style="width:100%"><div class="flexr" style="gap:6px">{dots}</div><span class="sp"></span>{secondary}{btn(primary, "pri")}</div></div>'''
    row = lambda ic, t, d, r: f'<div>{ico(ic, 20, "c-acc")}<div class="flexc"><span>{t}</span><span class="hint">{d}</span></div><span class="r">{r}</span></div>'
    s1 = step(0, 'columns', 'Welcome to Cleaner', 'Two panes, every server, all from the keyboard.',
              f'<div class="grp">{row("columns", "Two panes, side by side", "Press Tab to switch. F5 copies to the other side.", "")}{row("server", "Local and remote alike", "SFTP, SCP, FTP, FTPS, S3 and WebDAV.", "")}{row("cmd", "Everything has a shortcut", "Press ⇧⌘P to find any command.", "")}</div>', 'Continue')
    s2 = step(1, 'lock', 'Let Cleaner See Your Files', 'macOS asks before any app reads Desktop, Documents, Downloads or external disks. Grant access once instead of folder by folder.',
              f'<div class="grp">{row("drive", "Full Disk Access", "Recommended for a file manager. You can change this later.", btn("Open System Settings", "sm"))}{row("folder", "Ask per folder", "macOS will prompt the first time you open each folder.", chk("", False))}</div>', 'Continue', btn('Not Now'))
    s3 = step(2, 'server', 'Bring Your Servers', 'Cleaner found 4 hosts in ~/.ssh/config. Passwords and keys stay where they are.',
              f'<div class="grp">{row("server", "web01.example.com", "deploy · port 22 · id_ed25519", chk("", True))}{row("server", "staging", "deploy · port 2222", chk("", True))}{row("server", "build-box", "ci · port 22", chk("", True))}{row("server", "old-nas", "admin · port 22", chk("", False))}</div>', 'Import 3 and Finish', btn('Skip'))
    first = mainwin(left(sel=(), tabs=None, status='12 items · 412.6 GB available'),
                    pane(f'<div class="empty"><span class="big">{ico("server", 44)}</span><b>Connect to a Server</b><p>Pick one of your 3 imported servers from the sidebar, or press ⌘K.</p>{btn("Connect to Server…", "pri")}<span class="hint">or browse a local folder here: press ⇧⌘G</span></div>', [("house", "crc")], status=''),
                    title='Documents', subtitle='Macintosh HD', h=480)
    return f'<div class="flexr" style="gap:20px;align-items:flex-start">{s1}{s2}</div>' + gap(20) + f'<div class="flexr" style="gap:20px;align-items:flex-start">{s3}</div>' + gap() + first


# 13 ---------------------------------------------------------------- command palette + menu bar
def s13():
    def it(icon, name, sub, kb='', on=False):
        return f'<div class="sb-i {"on" if on else ""}" style="height:32px;{"background:var(--accent);color:#fff" if on else ""}">{ico(icon, 15, "" if on else "c2")}{name}<span class="hint" style="{"color:#fff" if on else ""}">{sub}</span><span class="r">{"".join(f"<span class=kbd style='{'color:#fff;background:rgba(255,255,255,.22)' if on else ''}'>{k}</span>" for k in kb.split())}</span></div>'
    pal = f'''<div class="pop" style="left:50%;top:110px;transform:translateX(-50%);width:600px;padding:8px;border-radius:20px">
<div class="flexr" style="height:40px;padding:0 10px;font-size:17px">{ico("search", 17, "c2")}<span>sync</span><span class="c3">hronise Folders…</span></div><div style="border-top:.5px solid var(--sep);margin:4px 0"></div>
<div class="sb-h">Commands</div>{it("sync", "Synchronise Folders…", "", "⌃ ⌘ Y", True)}{it("sync", "Synchronise with Preset", "Site → web01")}{it("eye", "Show Sync Preview for Last Run", "")}
<div class="sb-h">Servers</div>{it("server", "staging", "SFTP · deploy@staging.example.com")}
<div class="sb-h">Folders</div>{it("folder", "Sync Reports", "~/Documents/Invoices 2026")}
<div class="flexr hint" style="padding:8px 10px 2px;border-top:.5px solid var(--sep);margin-top:6px"><span class="kbd">↩</span> Run <span class="kbd">⌘↩</span> Run in other pane <span class="sp"></span><span class="kbd">esc</span> Close</div></div>'''
    a = mainwin(left(), right(), title='Documents', subtitle='Macintosh HD', overlay='<div class="scrim" style="background:transparent"></div>' + pal, h=560)
    empty = f'''<div class="pop" style="position:relative;width:600px;padding:8px;border-radius:20px"><div class="flexr" style="height:40px;padding:0 10px;font-size:17px">{ico("search", 17, "c2")}<span>xyzzy</span></div><div style="border-top:.5px solid var(--sep);margin:4px 0"></div><div class="empty" style="padding:22px"><b>No Matches</b><p>Try a command name, a server, or a folder. Type <span class="kbd">/</span> to go to a path.</p></div></div>'''
    def menu(title, items):
        h = f'<div class="menu"><h4>{title}</h4>'
        for x in items:
            h += '<hr>' if x == '-' else f'<div>{x[0]}<span>{x[1]}</span></div>'
        return h + '</div>'
    menus = [
        ('File', [('New Window', '⌘N'), ('New Tab', '⌘T'), ('New Folder', '⇧⌘N'), ('New File', '⌃⌘N'), '-', ('Open', '⌘↓'), ('Open With', '▸'), ('Edit in External Editor', 'F4'), ('Quick Look', 'Space'), '-', ('Copy to Other Pane', 'F5'), ('Move to Other Pane', 'F6'), ('Rename', '↩'), ('Rename Items…', '⌃⌘R'), ('Compress', ''), ('Extract Here', ''), '-', ('Get Info', '⌘I'), ('Move to Trash', '⌘⌫'), ('Close Tab', '⌘W'), ('Close Window', '⇧⌘W')]),
        ('Edit', [('Undo', '⌘Z'), ('Redo', '⇧⌘Z'), '-', ('Cut', '⌘X'), ('Copy', '⌘C'), ('Paste', '⌘V'), ('Move Item Here', '⌥⌘V'), ('Copy Path', '⌥⌘C'), '-', ('Select All', '⌘A'), ('Select by Pattern…', '⌃⌘A'), ('Invert Selection', '⇧⌘I'), '-', ('Find', '⌘F'), ('Filter in Pane', '⌥⌘F')]),
        ('View', [('as Icons', '⌘1'), ('as List', '⌘2'), ('as Columns', '⌘3'), '-', ('Sort By', '▸'), ('Show Hidden Files', '⇧⌘.'), ('Density', '▸'), ('Bigger / Smaller', '⌘+ ⌘−'), '-', ('Show Sidebar', '⌃⌘S'), ('Show Inspector', '⌥⌘I'), ('Show Transfers', '⇧⌘J'), ('Show Terminal', '⌃`'), ('Show Tab Bar', '⇧⌘T'), '-', ('Single Pane', '⌃⌘D'), ('Swap Panes', '⌘U'), ('Equalise Panes', ''), ('Command Palette…', '⇧⌘P'), ('Customise Toolbar…', '')]),
        ('Go', [('Back', '⌘['), ('Forward', '⌘]'), ('Enclosing Folder', '⌘↑'), ('Switch Pane', '⇥'), ('Same Folder in Other Pane', '⌥⌘O'), '-', ('Home', '⇧⌘H'), ('Desktop', '⇧⌘D'), ('Downloads', '⌥⌘L'), ('Go to Folder…', '⇧⌘G'), ('Recent Folders', '▸'), '-', ('Reload', '⌘R')]),
        ('Server', [('Connect to Server…', '⌘K'), ('Connections…', '⇧⌘K'), ('Favourite Servers', '▸'), '-', ('Disconnect', '⌥⌘K'), ('Reconnect', ''), ('Open Terminal Here', ''), '-', ('Synchronise Folders…', '⌃⌘Y'), ('Sync Presets', '▸'), '-', ('Pause All Transfers', ''), ('Resume All Transfers', ''), ('Clear Completed', '')]),
        ('Window', [('Minimise', '⌘M'), ('Zoom', ''), ('Fill / Tile', '▸'), '-', ('Show Previous Tab', '⌃⇧⇥'), ('Show Next Tab', '⌃⇥'), ('Move Tab to Other Pane', '⌥⌘M'), '-', ('Transfers', ''), ('Connections', ''), ('Bring All to Front', '')]),
    ]
    mb = '<div class="flexr" style="gap:12px;align-items:flex-start;flex-wrap:wrap;width:1280px">' + ''.join(menu(t, i) for t, i in menus) + '</div>'
    return a + gap() + empty + gap() + mb


# 14 ---------------------------------------------------------------- appearances and states board
def s14():
    r = lambda i, **k: listview([LOCAL[i]], **k).split('<div class="rows" style="padding-top:2px">')[1][:-6]
    def cell(title, inner, active=True, cls=''):
        return f'<div style="width:398px"><div class="hint" style="margin-bottom:4px">{title}</div><div class="pane {"active" if active else ""} {cls}" style="border-radius:8px;box-shadow:0 0 0 .5px var(--sep2);padding:3px 0"><div class="rows">{inner}</div></div></div>'
    board = f'''<div class="dialogwin" style="width:1280px;padding:18px;background:var(--content)"><b>Row states</b>
<div class="flexr" style="gap:20px;margin-top:10px;flex-wrap:wrap;align-items:flex-start">
{cell("Rest", r(4) + r(5))}{cell("Selected, active pane", r(4, sel=(0,)) + r(5))}{cell("Selected, inactive pane", r(4, sel=(0,)) + r(5), False)}{cell("Keyboard focus, not selected (⌃↑/⌃↓)", r(4, focus=0) + r(5))}
{cell("Drop target: folder row", r(0, drop=0) + r(5))}{cell("Drop target: whole pane", r(4) + r(5), True, "dropall")}{cell("Cut / pending move (50%)", r(4, dim=(0,)) + r(5))}{cell("In transfer + being edited", listview([REMOTE[4], REMOTE[6]]).split('<div class="rows" style="padding-top:2px">')[1][:-6])}
</div><b style="display:block;margin-top:18px">Density</b><div class="flexr" style="gap:20px;margin-top:10px;align-items:flex-start">
{cell("Compact · 20 pt rows, 12 pt text", "<div style='font-size:12px'>" + (r(0, h=20) + r(4, h=20) + r(5, h=20)).replace("font-size:13px", "") .replace('class="row', 'style="font-size:12px" class="row') + "</div>")}{cell("Regular · 24 pt rows, 13 pt text (default)", r(0) + r(4) + r(5))}{cell("Comfortable · 28 pt rows, 13 pt text, 18 pt icons", r(0, h=28) + r(4, h=28) + r(5, h=28))}
<div style="width:300px"><div class="hint" style="margin-bottom:4px">Connection status (shape + colour)</div><div class="flexc" style="gap:6px;align-items:flex-start">{badge("", "ok", "Connected")}{badge("", "warn", "Reconnecting")}{badge("", "err", "Offline")}{badge("", "off", "Disconnected")}</div></div>
</div><b style="display:block;margin-top:18px">Controls</b><div class="flexr" style="gap:14px;margin-top:10px">{btn("Default", "pri")}{btn("Standard")}{btn("Destructive", "destr")}{btn("Disabled", "dis")}{field("Focused field", "foc", 150)}{seg(["One", "Two", "Three"], 1)}{chk("Checkbox", True)}<i class="sw on"></i>
<div class="g"><span class="tb">{ico("list")}</span><span class="tb on">{ico("columns")}</span></div><div class="g tint"><span class="tb">Connect</span></div></div></div>'''
    return mainwin(left(), right(), title='Documents', subtitle='Macintosh HD — 412.6 GB available', transfers=62, h=520) + gap() + board


SCREENS = [
    ('01-main-window.html', 'Main dual-pane window', ['Left pane active (emphasised selection, bold current-folder crumb). Right pane shows an SFTP folder with one upload in progress and one file being edited.', 'Glass: sidebar, toolbar groups. Opaque: tab strips, path bars, lists, status bars.', 'Custom drawing: per-pane tab strip; row status accessory (progress ring, pencil).'], s01, None),
    ('02-views-and-inspector.html', 'Column view, icon view and inspector', ['Top: column view (NSBrowser) left, icon view (NSCollectionView) right.', 'Bottom: list views with the inspector open (NSSplitViewItem inspector, glass).'], s02, None),
    ('03-pane-states.html', 'Pane states', ['Empty folder · loading · error · reconnecting (cached listing dimmed) · disconnected · offline · privacy access needed · no search results.', 'All states are plain SwiftUI/AppKit views placed over or above the table; banners are a 30 pt accessory row.'], s03, None),
    ('04-connections.html', 'Connection manager and editor', ['Top: Connections window with the SFTP editor and a successful test.', 'Middle: protocol-specific field sets for FTP/FTPS, S3, WebDAV and SCP, including a warning and a failed test.', 'Bottom: Connect to Server sheet (⌘K).'], s04, None),
    ('05-trust-and-credentials.html', 'Host-key trust and credential prompts', ['First connection · changed host key (default button is Disconnect) · second confirmation before replacing a key · password prompt with error · one-time code.'], s05, None),
    ('06-transfers.html', 'Transfer queue and conflict resolution', ['Bottom panel with grouped queue (active, waiting, needs decision, paused, failed, done) · conflict sheet · resume sheet · toolbar popover summary.'], s06, None),
    ('07-folder-sync.html', 'Folder sync: setup, preview and states', ['Setup window · preview/diff table with per-row action override · comparing, in sync, connection lost · mirror deletion confirmation.'], s07, None),
    ('08-batch-rename.html', 'Batch rename', ['Rule stack with live preview · conflict state disables the Rename button.'], s08, None),
    ('09-terminal-archive-remote-edit.html', 'Terminal panel, archive browsing and remote editing', ['Left pane browses inside a zip (archive crumb, read-only banner). Right pane shows the remote-editing row status and banner. Bottom panel hosts the SSH terminal.', 'Below: terminal connecting, disconnected and unavailable states; remote-edit conflict, failure and upload banners.', 'Custom: terminal emulator view (third-party or custom NSView).'], s09, None),
    ('10-quick-look.html', 'Quick Look', ['System QLPreviewPanel for loaded previews. Remote files: fetching, large-file confirmation and offline states are a custom preview item view inside the same panel.'], s10, None),
    ('11-settings.html', 'Settings', ['Standard Settings window with toolbar tabs and grouped forms: Appearance, Transfers, Connections shown.'], s11, None),
    ('12-onboarding.html', 'Onboarding and first run', ['Three steps (welcome, file access, import servers), then the first-run main window with a Connect empty state in the right pane.'], s12, None),
    ('13-command-palette-and-menus.html', 'Command palette and menu bar', ['Palette: floating glass panel (custom NSPanel + NSGlassEffectView). Below: no-match state and the menu bar structure.'], s13, None),
    ('14-appearances-and-states.html', 'Appearances, row states, density, controls', ['Four appearances: light, dark, and each with Increase Contrast + Reduce Transparency (glass turns opaque, strokes strengthen, active pane gains a 2 pt accent rule).', 'Board: selection, focus, drop targets, cut, status accessories, three densities, connection status, controls.'], s14, ('light', 'dark', 'light ic', 'dark ic')),
]

if __name__ == '__main__':
    for fname, title, notes, fn, variants in SCREENS:
        page(fname, title, notes, fn(), variants or ('light', 'dark'), OUT)
    print('wrote', len(SCREENS), 'files to', OUT)
