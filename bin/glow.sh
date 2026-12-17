#!/bin/sh

C=${COLUMNS:-`tput cols`}

exec glow -w $C -p $@
