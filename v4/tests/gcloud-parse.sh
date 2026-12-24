#!/bin/sh
# Has gcloud itself parse calls, offline: it rejects an unknown command, flag
# or choice with exit 2 before it signs in.
#   gcloud-parse.sh check FILE     calls in FILE, one per line, shell-quoted
#   gcloud-parse.sh audit FILES... every call written in these files
# GCLOUD names the real gcloud when a stand-in is first on PATH.
set -eu
GCLOUD=${GCLOUD:-gcloud}
CLOUDSDK_CONFIG=$(mktemp -d); export CLOUDSDK_CONFIG CLOUDSDK_CORE_DISABLE_PROMPTS=1
COND=$CLOUDSDK_CONFIG/condition.yaml
printf 'title: t\nexpression: >-\n  true\n' > "$COND"
trap 'rm -rf "$CLOUDSDK_CONFIG"' EXIT
unset CLOUDSDK_AUTH_ACCESS_TOKEN CLOUDSDK_CORE_PROJECT CLOUDSDK_CORE_ACCOUNT 2>/dev/null || true

# shellcheck disable=SC2120
parse() { # MODE=strict|loose parse < calls: prints each call gcloud refuses
	while IFS= read -r c; do
		eval "set -- $c"
		# a temporary file the call read is gone by now: hand it a stand-in
		n=$#; i=0; prev=
		for a; do
			i=$((i + 1)); [ "$prev" = --condition-from-file ] && a=$COND; set -- "$@" "$a"; prev=$a
			[ "$i" -lt "$n" ] || break
		done
		shift "$n"
		s=0; out=$("$GCLOUD" --project bwgc-parse-check "$@" 2>&1 >/dev/null) || s=$?
		[ "$s" = 2 ] || continue
		# loose: variables became VALUE and may have held flags, so only a
		# wrong command, flag or literal choice counts
		case "$MODE" in
		loose) printf '%s' "$out" | tr '\n' ' ' | grep -Eq "Invalid choice: '[^V]|unrecognized arguments:.*--[a-z]" || continue ;;
		esac
		printf 'gcloud %s\n  %s\n' "$c" "$(printf '%s' "$out" | head -2 | tr '\n' ' ')"
	done
}
check() { # check <mode> <file>: four at a time
	d=$(mktemp -d); sort -u "$2" | split -n r/4 - "$d/part."
	for f in "$d"/part.*; do MODE=$1 parse < "$f" > "$f.out" & done; wait
	cat "$d"/part.*.out > "$d/all"; rm -f "$d"/part.*
	if [ -s "$d/all" ]; then cat "$d/all" >&2; rm -rf "$d"; return 1; fi
	rm -rf "$d"
}

# Each call written in a shell file or a fenced block of a Markdown file: the
# words after gcloud (or the gc and g wrappers) up to a pipe, redirect or the
# end of a $( ). Words holding a variable count as values.
calls() {
	awk '
	FILENAME ~ /\.md$/ && /^```/ { fence = !fence; next }
	FILENAME ~ /\.md$/ && !fence { next }
	/^[ \t]*#/ { next }
	{ line = (cont ? cont " " : "") $0; cont = "" }
	line ~ /\\$/ { sub(/\\$/, "", line); cont = line; next }
	{
		s = line
		while (match(s, /(^|[^A-Za-z0-9_$.\/-])(gcloud|gc|g) [a-z]/)) {
			s = substr(s, RSTART + RLENGTH - 1); out = FILENAME ":" FNR; tok = ""; q = ""; depth = 0
			for (i = 1; i <= length(s); i++) {
				c = substr(s, i, 1)
				if (q != "") { if (c == q) q = ""; else tok = tok c; continue }
				if (c == "\"" || c == "'\''") { q = c; continue }
				if (c == "(") depth++
				if (c == ")" && depth-- == 0) break
				if (depth == 0 && (c == "|" || c == ";" || c == "&" || c == ">" || c == "<" || c == "`")) break
				if (c == " " || c == "\t") { if (tok != "") out = out "\n" tok; tok = ""; continue }
				tok = tok c
			}
			if (tok != "") out = out "\n" tok
			print out; print ""
			s = substr(s, i)
		}
	}' "$@"
}

audit() {
	f=$(mktemp)
	calls "$@" | while IFS= read -r where; do
		line=; first=
		while IFS= read -r w && [ -n "$w" ]; do
			case "$w" in [0-9]) continue ;; --*=*\$*) w=${w%%=*}=VALUE ;; [a-z]*\$*) w=${w%%\$*} ;; *\$*) w=VALUE ;; esac
			[ -n "$first" ] || case "$w" in -*|VALUE) ;; *) first=$w ;; esac
			line="$line'$(printf '%s' "$w" | sed "s/'/'\\\\''/g")' "
		done
		case "$first" in compute|iam|storage|monitoring|beta|services|projects|config) printf '%s\n' "$line" ;; esac
	done > "$f"
	s=0; check loose "$f" || s=1; rm -f "$f"; return "$s"
}

case "${1:-}" in
check) check strict "$2" ;;
audit) shift; audit "$@" ;;
*) echo "usage: $0 check FILE | audit FILES..." >&2; exit 2 ;;
esac
