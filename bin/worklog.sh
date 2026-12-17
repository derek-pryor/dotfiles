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
		when="now"
		if [ "$2" == "yesterday" ] ; then
		    when="$(case $(date +%u) in 1) echo '3 days ago';; 2|3|4|5|6|7) echo '1 days ago';; esac)"
		fi
		today=$(date -d "${when}" +%Y%m%d)
		fileName="${today}.md"
		if [[ ! -f ${fileName} ]]; then
		    echo "# `date -d \"${when}\" '+%A %B %d %Y'`" > ${fileName}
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
