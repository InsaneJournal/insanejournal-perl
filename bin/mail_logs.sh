#!/bin/sh

for i in /home/lj/send-email.log.*
do
	cat $i >> /home/lj/send-email.log
	echo -n > $i
done
strings send-email.log | egrep -v 'work_once found no jobs|Working on TheSchwartz::Worker::SendEmail|heSchwartz::work_once got job of class|job completed|sent successfully.' 
echo -n > /home/lj/send-email.log
