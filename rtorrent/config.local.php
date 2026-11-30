<?php
// /srv/rutorrent/conf/config.local.php, rendered by sbox-pack's rtorrent app.
// ruTorrent's own conf/config.php reads this file last, so these values win;
// a ruTorrent update keeps them (the app renders this file into every new
// tree). Edit the repo template, not this copy.

// rTorrent's SCGI socket, opened by systemd (rtorrent@.socket).
$scgi_port = 0;
$scgi_host = "unix:///run/rtorrent/@MASTER@.sock";
$localHostedMode = true;

// Profiles (settings, stored torrents, tracker logins of loginmgr) outside the
// web root, as ruTorrent's README asks.
$profilePath = '/var/lib/rutorrent';
$profileMask = 0770;
$tempDirectory = '/var/lib/rutorrent/tmp';
$log_file = '/var/lib/rutorrent/errors.log';

// The save-path dialog and the plugins that read files (mediainfo,
// screenshots) run as www-data. They see the torrent directories only:
// www-data may pass through the home (ACL x) and read ~/torrents (ACL r-X),
// nothing else in it.
$topDirectory = '@HOME@/torrents/';

// POST requests must come from this site: ruTorrent compares Origin (or
// Referer) with the request's own Host, so no host name is needed here.
// Basic auth alone would let any page in the same browser post to ruTorrent.
$enableCSRFCheck = true;

// Programs of ruTorrent's plugins that are not found under their own name.
// Debian has no "python", only python3 (the _cloudflare plugin runs
// python -c "import cloudscraper"; python3-cloudscraper is installed).
$pathToExternals['python'] = '/usr/bin/python3';
