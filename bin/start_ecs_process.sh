#!/bin/bash

# Die if config does not exist
if [ ! -f /mnt/ljconfig.pl ]
then
  echo "no ljconfig.pl in /mnt"
  exit 1
fi

# Copy config into place
cp /mnt/ljconfig.pl /home/lj/cgi-bin/ljconfig.pl
chown lj:lj /home/lj/cgi-bin/ljconfig.pl
chmod 0750 /home/lj/cgi-bin/ljconfig.pl

# Start Process
exec $@
