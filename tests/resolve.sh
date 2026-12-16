#!/bin/sh
# Runs inside the image under test. Prints what qemu-user must execute for a command: the ELF itself, or the
# interpreter followed by the script. Follows symlinks and nixpkgs' wrapper convention (bin/.NAME-wrapped).
# qemu-user emulates execve with the host's exec, so only the first process of a chain is CPU-restricted;
# resolving wrappers to the real program is what makes the test cover it.
p=$(readlink -f "$1")
d=${p%/*}
b=${p##*/}
[ -e "$d/.$b-wrapped" ] && p=$d/.$b-wrapped
# A Nix python env's bin/python3.X is a compiled wrapper (no .NAME-wrapped) that sets NIX_PYTHON* and execs the real
# interpreter, which qemu-user would then run unrestricted. Run the real interpreter with those variables instead; if
# it cannot be found, print nothing so that the check fails.
env=${d%/bin}
if [ "${p#/nix/store/}" != "$p" ] && [ "${b#python3}" != "$b" ] && [ "$(head -c4 "$p" | tail -c3)" = ELF ] && ls -d "$env"/lib/python3*/site-packages >/dev/null 2>&1; then
	real=$(grep -ao '/nix/store/[a-z0-9]\{32\}-python3-[0-9.]*/bin/python3[0-9.]*' "$p" | grep -v "^$env/" | head -n1)
	[ -n "$real" ] && [ -x "$real" ] || exit 0
	echo "-E NIX_PYTHONPREFIX=$env -E NIX_PYTHONEXECUTABLE=$p -E NIX_PYTHONPATH=$(echo "$env"/lib/python3*/site-packages) -E PYTHONNOUSERSITE=true $(readlink -f "$real")"
	exit 0
fi
if [ "$(head -c2 "$p")" = '#!' ]; then
	# shellcheck disable=SC2046
	set -- $(head -n1 "$p" | cut -c3-)
	interp=$1
	shift
	if [ "${interp##*/}" = env ]; then
		interp=$(command -v "$1")
		shift
	fi
	echo "$(readlink -f "$interp") $* $p"
else
	echo "$p"
fi
