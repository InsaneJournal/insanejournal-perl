#!/bin/sh

grep $1  /home/lj/logs/access_log | grep talkpost_do | awk '{print $11}' | grep -v talkpost_do | cut -d / -f 5 | sort | uniq | wc -l
