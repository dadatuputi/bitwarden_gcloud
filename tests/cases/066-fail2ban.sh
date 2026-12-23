# fail2ban 1.x folded iptables-common.conf into iptables.conf, so an override has
# to be iptables.local or fail2ban never reads it.
assert_not_contains "$(ls "$ROOT/fail2ban/action.d")" "iptables-common" "no override that fail2ban 1.x ignores"

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
	image=ghcr.io/crazy-max/fail2ban:latest
	out=$(docker run --rm --entrypoint sh -v "$ROOT/fail2ban:/src:ro" "$image" -c '
		mkdir -p /etc/fail2ban/jail.d /bitwarden; touch /bitwarden/bitwarden.log
		cp /src/action.d/* /etc/fail2ban/action.d/
		cp /src/filter.d/* /etc/fail2ban/filter.d/
		cp /src/jail.d/* /etc/fail2ban/jail.d/
		fail2ban-client -d' 2>&1)
	assert_contains "$out" "'bitwarden', 'action'" "both jails load ($image)"
	assert_contains "$out" "['blocktype', 'DROP']" "bans drop packets"
	assert_not_contains "$out" "REJECT" "and never answer them"
else
	printf '  skip fail2ban config dump (no docker daemon)\n'
fi
