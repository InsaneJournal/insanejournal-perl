#!/bin/sh

grep $1 /home/lj/logs/access_log | grep talkpost_do | awk '{print $11" "$1}' | grep -v talkpost_do | sed s/^\"// | sed s/\?.*reply\"//

