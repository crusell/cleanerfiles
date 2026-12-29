#!/bin/sh
# Run by the image once, after the installation: the login directory of the test user is to hold no sample files. The
# installation has already copied them there; the scan after the seed takes them out of the listings.
set -eu
php /var/www/html/occ config:system:set skeletondirectory --value=
files=/var/www/html/data/$NEXTCLOUD_ADMIN_USER/files
[ ! -d "$files" ] || find "$files" -mindepth 1 -delete
