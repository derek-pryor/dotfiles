#!/bin/bash

# References used to create this script
# https://github.com/derek-pryor/dotfiles/bin/notes.sh

PAGER="-p"

cd ~/worklog

printHelp() {
    cat << EOF
Usage: $0 [edit] [-p]

Action:
  edit Edit the current days worklog, creating the file if it doesn't exist

Options:
-p		Display files using a pager
EOF
}

printLog() {
	(
	for file in $(ls *.md); do
	    cat $file
	done
    ) | glow $PAGER -
}

case "$0" in
    *worklog.sh)
	case "$1" in
	    -h)
		printHelp
		exit 0
		;;
	    edit)
		today=$(date +%Y%m%d)
		fileName="${today}.md"
		if [[ ! -f ${fileName} ]]; then
		    echo "# `date '+%A %B %d %Y'`" > ${fileName}
		fi

		exec ${EDITOR:-vim} $fileName
		;;
	    *)
		printLog
		exit 0
		;;
	esac
	;;
esac
