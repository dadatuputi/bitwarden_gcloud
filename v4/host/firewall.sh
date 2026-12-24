#!/bin/sh
# Containers may resolve names through 169.254.169.254 but not reach the
# metadata server on it, which hands out the instance's token.
set -eu
rule="-d 169.254.169.254/32 -p tcp --dport 80 -j DROP"
i=0
until iptables -nL DOCKER-USER >/dev/null 2>&1; do
	i=$((i + 1)); [ "$i" -lt 30 ] || { echo "bwgc: no DOCKER-USER chain" >&2; exit 1; }
	sleep 2
done
# shellcheck disable=SC2086
iptables -C DOCKER-USER $rule 2>/dev/null || iptables -I DOCKER-USER $rule
