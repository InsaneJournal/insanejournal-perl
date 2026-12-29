#!/bin/sh

PROCESS=$1
echo Starting $PROCESS

until $PROCESS 
do
  echo $PROCESS died with exit code $?, re-spawning 
  sleep 1
done
