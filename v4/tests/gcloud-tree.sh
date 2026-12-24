#!/bin/sh
# Checks gcloud calls against gcloud.tree, the real command tree.
#   gcloud-tree.sh check ARGS...   one call, as gcloud would get it
#   gcloud-tree.sh audit FILES...  every call written in these files
#   gcloud-tree.sh refresh         rebuild gcloud.tree from the installed gcloud
set -eu
D=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
TREE=$D/gcloud.tree

check() { # args on stdin, one per line; $1 names the call in errors
	awk -v tree="$TREE" -v where="$1" '
	BEGIN {
		while ((getline l < tree) > 0) {
			if (l ~ /^#/ || l == "") continue
			n = split(l, w, " "); p = w[1]
			for (i = 2; i <= n && w[i] !~ /^-/; i++) p = p " " w[i]
			cmd[p] = 1
			for (; i <= n; i++) flag[p, w[i]] = 1
			k = p; sub(/ [^ ]+$/, "", k); if (k != p) group[k] = 1
		}
	}
	$0 == "--" { done = 1 } !done { a[++m] = $0 }
	END {
		p = "gcloud"
		for (i = 1; i <= m; i++)
			if (a[i] !~ /^-/ && (p in group) && ((p " " a[i]) in cmd)) p = p " " a[i]
		if (p in group) { print where ": gcloud has no such command under: " p > "/dev/stderr"; exit 1 }
		for (i = 1; i <= m; i++) {
			if (a[i] !~ /^--/) continue
			f = a[i]; sub(/[= ].*/, "", f); g = f; sub(/^--no-/, "--", g)
			if (!((p, f) in flag) && !(("gcloud", f) in flag) && !((p, g) in flag)) {
				print where ": " p " has no flag " f > "/dev/stderr"; bad = 1
			}
		}
		exit bad
	}'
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
	tops=$(awk '!/^#/ { print $2 }' "$TREE" | grep -v '^-' | sort -u)
	calls "$@" | while IFS= read -r where; do
		args=; while IFS= read -r w && [ -n "$w" ]; do args="$args$w
"; done
		first=$(printf '%s' "$args" | grep -v '^-' | grep -v '\$' | head -1)
		printf '%s\n' "$tops" | grep -qx -- "$first" || continue
		printf '%s' "$args" | sed 's/^\([a-z-]*\)\$.*/\1/; s/^$/VALUE/' | check "$where" || echo FAIL
	done | grep -c FAIL | grep -qx 0
}

case "${1:-}" in
check) shift; printf '%s\n' "$@" | check gcloud ;;
audit) shift; audit "$@" ;;
refresh)
	{ echo "# gcloud $(gcloud version 2>/dev/null | sed -n 's/Google Cloud SDK //p'): v4/tests/gcloud-tree.sh refresh"
	  gcloud meta list-commands --flags 2>/dev/null | grep -E '^gcloud( -|$)|^gcloud (compute( (instances|disks|addresses|firewall-rules|network-firewall-policies|networks|images|ssh|scp)( |$)|$)|iam( (service-accounts|workload-identity-pools)( |$)|$)|storage( |$)|monitoring( |$)|beta( monitoring( |$)|$)|services( |$)|projects( |$)|config( |$))' \
		| grep -vE '^gcloud (beta|alpha) (compute|storage|iam|services|projects|config)'; } > "$TREE.new" && mv "$TREE.new" "$TREE" ;;
*) echo "usage: $0 check ARGS... | audit FILES... | refresh" >&2; exit 2 ;;
esac
