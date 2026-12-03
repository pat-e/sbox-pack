<?php
// ~/docker/rtorrent/data/rutorrent/conf/users/@MASTER@/config.php, written by
// sbox-pack's rtorrent app (only when there is none).
//
// ruTorrent reads conf/users/<login>/config.php after its main config, for the
// user logged in through the container's basic auth.
//
// The save-path dialog and the file plugins show the torrent directories,
// not the whole container.
$topDirectory = '@HOME@/torrents/';
// The image writes the main config with the CSRF check off on every start,
// and ruTorrent 5.3 checks it before it reads this file, so this line has no
// effect today; the host's nginx does the check instead
// (/etc/nginx/conf.d/sbox-rutorrent.conf). It is here for a later ruTorrent
// that reads user settings first.
$enableCSRFCheck = true;
