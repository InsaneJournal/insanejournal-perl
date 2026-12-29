#!/bin/sh

grep talkpost_do /home/lj/logs/access_log | grep -v ljsession |  awk '{print $1}' | sort | uniq -c | sort -n | tail -50 | grep -vE `grep "block in log quick on rl0" /etc/ipf.rules | grep "port = 80" | awk '{print $10}' | sed 's/$/|/' | tr -d '\n' | sed 's/|$//'` | grep -vE `cat /home/lj/notspam`
