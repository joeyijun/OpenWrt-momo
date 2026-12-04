#!/bin/sh
# Run on OpenWrt with sing-box, ucode, utpl, and jsonfilter installed. Only scratch files are written.
set -e
umask 077

case "$#" in
	0)
		source_dir="$(dirname "$0")/../momo/files"
		set -- "$source_dir/momo.init" "$source_dir/scripts/include.sh" "$source_dir/ucode/include.uc" "$source_dir/ucode/mixin.uc" "$source_dir/ucode/hijack.ut" "$source_dir/momo.conf"
	;;
	6) ;;
	*) echo "Usage: $0 [momo.init include.sh include.uc mixin.uc hijack.ut momo.conf]" >&2; exit 1 ;;
esac

momo_init="$1"
include_sh="$2"
include_uc="$3"
mixin_uc="$4"
hijack_ut="$5"
momo_conf="$6"

fail() {
	printf 'FAIL %s\n' "$1" >&2
	exit 1
}

command -v sing-box >/dev/null || fail 'sing-box not found'
command -v ucode >/dev/null || fail 'ucode not found'
command -v utpl >/dev/null || fail 'utpl not found'
command -v jsonfilter >/dev/null || fail 'jsonfilter not found'

dir=$(mktemp -d /tmp/momo-fakeip-mixin.XXXXXX)
trap 'rm -rf -- "$dir"' EXIT

# 1. Test resolve_fake_ip_server in momo.init and include.uc
eval "$(sed -n '/^resolve_fake_ip_server() {/,/^}/p' "$momo_init")"

cat > "$dir/profile-exact.json" <<'JSON'
{
  "dns": {
    "servers": [
      { "tag": "dns-remote", "type": "https", "server": "1.1.1.1" },
      { "tag": "fake-ip-dns-server", "type": "fakeip", "inet4_range": "198.18.0.0/15", "inet6_range": "fc00::/18" }
    ]
  }
}
JSON

cat > "$dir/profile-mismatch.json" <<'JSON'
{
  "dns": {
    "servers": [
      { "tag": "dns-local", "type": "udp", "server": "223.5.5.5" },
      { "tag": "dns-fakeip", "type": "fakeip", "inet4_range": "198.18.0.0/15", "inet6_range": "fc00::/18" }
    ]
  }
}
JSON

cat > "$dir/profile-multi.json" <<'JSON'
{
  "dns": {
    "servers": [
      { "tag": "fakeip-v4", "type": "fakeip", "inet4_range": "198.18.0.0/15" },
      { "tag": "fakeip-v6", "type": "fakeip", "inet4_range": "198.20.0.0/15", "inet6_range": "fc00::/18" }
    ]
  }
}
JSON

cat > "$dir/profile-nofakeip.json" <<'JSON'
{
  "dns": {
    "servers": [
      { "tag": "dns-local", "type": "udp", "server": "223.5.5.5" }
    ]
  }
}
JSON

server_json=$(resolve_fake_ip_server "$dir/profile-exact.json" "fake-ip-dns-server")
[ "$(printf '%s\n' "$server_json" | jsonfilter -q -e "@['inet6_range']")" = "fc00::/18" ] || fail 'init exact tag match failed'

server_json=$(resolve_fake_ip_server "$dir/profile-mismatch.json" "fake-ip-dns-server")
[ "$(printf '%s\n' "$server_json" | jsonfilter -q -e "@['tag']")" = "dns-fakeip" ] || fail 'init fallback tag wrong'
[ "$(printf '%s\n' "$server_json" | jsonfilter -q -e "@['inet6_range']")" = "fc00::/18" ] || fail 'init fallback inet6_range failed'

server_json=$(resolve_fake_ip_server "$dir/profile-mismatch.json" "")
[ "$(printf '%s\n' "$server_json" | jsonfilter -q -e "@['tag']")" = "dns-fakeip" ] || fail 'init empty tag fallback failed'

server_json=$(resolve_fake_ip_server "$dir/profile-multi.json" "fakeip-v4")
[ "$(printf '%s\n' "$server_json" | jsonfilter -q -e "@['tag']")" = "fakeip-v4" ] || fail 'init explicit multi-server tag failed'
[ -z "$(printf '%s\n' "$server_json" | jsonfilter -q -e "@['inet6_range']")" ] || fail 'init stole inet6_range from another fakeip server'

if resolve_fake_ip_server "$dir/profile-nofakeip.json" "fake-ip-dns-server" >/dev/null 2>&1; then
	fail 'init unexpectedly returned a server when none existed'
fi

cp "$include_uc" "$dir/include.uc"
cat > "$dir/test-resolve.uc" <<UCODE
'use strict';
import { readfile } from 'fs';
import { resolve_fake_ip_server } from '$dir/include.uc';

const dir = getenv('MOMO_TEST_DIR');
const p_exact = json(readfile(dir + '/profile-exact.json'));
const p_mismatch = json(readfile(dir + '/profile-mismatch.json'));
const p_multi = json(readfile(dir + '/profile-multi.json'));
const p_none = json(readfile(dir + '/profile-nofakeip.json'));

const r1 = resolve_fake_ip_server(p_exact, 'fake-ip-dns-server');
if (r1?.inet4_range != '198.18.0.0/15' || r1?.inet6_range != 'fc00::/18')
	die('uc exact match failed');
const r2 = resolve_fake_ip_server(p_mismatch, 'fake-ip-dns-server');
if (r2?.tag != 'dns-fakeip' || r2?.inet6_range != 'fc00::/18')
	die('uc mismatched tag fallback failed');
const r3 = resolve_fake_ip_server(p_mismatch, '');
if (r3?.tag != 'dns-fakeip')
	die('uc empty tag fallback failed');
const r4 = resolve_fake_ip_server(p_multi, 'fakeip-v4');
if (r4?.tag != 'fakeip-v4' || r4?.inet6_range != null)
	die('uc multi fakeip stole inet6_range');
if (resolve_fake_ip_server(p_none, 'fake-ip-dns-server') != null)
	die('uc returned non-null when no fakeip server exists');
if (resolve_fake_ip_server({}, 'fake-ip-dns-server') != null)
	die('uc failed on profile without dns');
UCODE
MOMO_TEST_DIR="$dir" ucode -S "$dir/test-resolve.uc"
printf 'PASS resolve_fake_ip_server handles exact, fallback, multi-server, and empty profiles\n'

# 2. Test mixin.uc migration and cache defaults with real sing-box check
mkdir -p "$dir/uci" "$dir/run"
cp "$momo_conf" "$dir/uci/momo"
sed "s%/etc/momo/ucode/include.uc%$dir/include.uc%g" "$mixin_uc" > "$dir/mixin.uc"
sed "s%/etc/momo/ucode/include.uc%$dir/include.uc%g" "$hijack_ut" > "$dir/hijack.ut"

cat > "$dir/in.json" <<'JSON'
{
  "inbounds": [
    { "tag": "dns-in", "type": "direct", "listen": "::", "listen_port": 1053 },
    { "tag": "tproxy-in", "type": "tproxy", "listen": "::", "listen_port": 7891 }
  ],
  "outbounds": [
    { "type": "direct", "tag": "direct" },
    { "type": "direct", "tag": "direct-opts", "connect_timeout": "5s" },
    { "type": "socks", "tag": "proxy", "server": "127.0.0.1", "server_port": 1080 },
    { "type": "socks", "tag": "proxy-alt", "server": "127.0.0.1", "server_port": 1081 }
  ],
  "dns": {
    "servers": [
      { "tag": "dns-local", "type": "udp", "server": "223.5.5.5" },
      { "tag": "dns-fakeip", "type": "fakeip", "inet4_range": "198.18.0.0/15", "inet6_range": "fc00::/18" }
    ],
    "final": "dns-local"
  },
  "route": {
    "default_domain_resolver": "dns-local",
    "final": "direct",
    "rule_set": [
      {
        "tag": "rs-migrate",
        "type": "remote",
        "format": "binary",
        "url": "https://example.com/a.srs",
        "download_detour": "proxy"
      },
      {
        "tag": "rs-keep",
        "type": "remote",
        "format": "binary",
        "url": "https://example.com/b.srs",
        "download_detour": "proxy",
        "http_client": { "detour": "proxy-alt" }
      },
      {
        "tag": "rs-empty",
        "type": "remote",
        "format": "binary",
        "url": "https://example.com/c.srs",
        "download_detour": ""
      },
      {
        "tag": "rs-empty-direct",
        "type": "remote",
        "format": "binary",
        "url": "https://example.com/d.srs",
        "download_detour": "direct"
      },
      {
        "tag": "rs-direct-opts",
        "type": "remote",
        "format": "binary",
        "url": "https://example.com/e.srs",
        "download_detour": "direct-opts"
      },
      {
        "tag": "rs-inline",
        "type": "inline",
        "rules": [ { "domain": [ "example.com" ] } ]
      }
    ]
  }
}
JSON

MOMO_UCI_DIR="$dir/uci" ucode -S "$dir/mixin.uc" "$dir/in.json" > "$dir/out.json"

MOMO_OUT_JSON="$dir/out.json" ucode -S -e '
import { readfile } from "fs";
const out = json(readfile(getenv("MOMO_OUT_JSON")));
const by_tag = {};
for (let rs in out.route.rule_set)
	by_tag[rs.tag] = rs;

if (by_tag["rs-migrate"]?.http_client?.detour != "proxy" || exists(by_tag["rs-migrate"], "download_detour"))
	die("rs-migrate was not converted cleanly");
if (by_tag["rs-keep"]?.http_client?.detour != "proxy-alt" || exists(by_tag["rs-keep"], "download_detour"))
	die("rs-keep did not preserve existing http_client");
if (exists(by_tag["rs-empty"], "download_detour") || exists(by_tag["rs-empty"], "http_client"))
	die("rs-empty kept empty download_detour or created empty http_client");
if (exists(by_tag["rs-empty-direct"], "download_detour") || exists(by_tag["rs-empty-direct"], "http_client"))
	die("rs-empty-direct kept empty-direct download_detour or created invalid http_client");
if (by_tag["rs-direct-opts"]?.http_client?.detour != "direct-opts" || exists(by_tag["rs-direct-opts"], "download_detour"))
	die("rs-direct-opts did not migrate non-empty direct download_detour cleanly");
if (exists(out?.dns, "independent_cache"))
	die("default mixin emitted deprecated dns.independent_cache");
if (out?.dns?.cache_capacity != 4096)
	die("unexpected default dns.cache_capacity");
if (out?.experimental?.cache_file?.path != "/var/run/momo/cache.db")
	die("unexpected default cache_path");
if (out?.experimental?.cache_file?.store_fakeip !== true)
	die("unexpected default cache_store_fakeip");
if (exists(out?.experimental?.cache_file, "store_rdrc"))
	die("default mixin emitted deprecated cache_file.store_rdrc");
'

mkdir -p "$dir/uci-check"
sed "s%/var/run/momo/cache.db%$dir/run/cache.db%g" "$dir/uci/momo" > "$dir/uci-check/momo"
MOMO_UCI_DIR="$dir/uci-check" ucode -S "$dir/mixin.uc" "$dir/in.json" > "$dir/out-check.json"
if ! sing-box -D "$dir/run" -c "$dir/out-check.json" check > "$dir/check.err" 2>&1; then
	cat "$dir/check.err" >&2
	fail 'sing-box check rejected migrated profile'
fi
if grep -qiE 'WARN|deprecated' "$dir/check.err"; then
	cat "$dir/check.err" >&2
	fail 'sing-box check emitted warning or deprecation'
fi
printf 'PASS mixin.uc migrates rule_set download_detour and passes sing-box check\n'

# 3. Test hijack.ut rendering with Fake-IP fallback and redirect syntax fix
cat > "$dir/hijack-profile.json" <<'JSON'
{
  "inbounds": [
    { "tag": "dns-in", "type": "direct", "listen": "::", "listen_port": 1053 },
    { "tag": "redirect-in", "type": "redirect", "listen": "::", "listen_port": 7890 },
    { "tag": "tproxy-in", "type": "tproxy", "listen": "::", "listen_port": 7891 }
  ],
  "dns": {
    "servers": [
      { "tag": "dns-fakeip", "type": "fakeip", "inet4_range": "198.18.0.0/15", "inet6_range": "fc00::/18" }
    ]
  }
}
JSON

utpl_lib_dir=''
if ! ucode -e 'const f = require("fw4"); if (type(f?.hex) != "function") exit(1);' >/dev/null 2>&1; then
	mkdir -p "$dir/lib"
	printf 'return { hex: function(x) { return sprintf("0x%%x", x); } };\n' > "$dir/lib/fw4.uc"
	utpl_lib_dir="$dir/lib"
fi

run_utpl() {
	local uci_dir="$1" profile_json="$2" out_nft="$3"
	if [ -n "$utpl_lib_dir" ]; then
		MOMO_UCI_DIR="$uci_dir" MOMO_RUN_PROFILE_PATH="$profile_json" \
			utpl -S -L "$utpl_lib_dir" "$dir/hijack.ut" > "$out_nft"
	else
		MOMO_UCI_DIR="$uci_dir" MOMO_RUN_PROFILE_PATH="$profile_json" \
			utpl -S "$dir/hijack.ut" > "$out_nft"
	fi
}

run_utpl "$dir/uci" "$dir/hijack-profile.json" "$dir/hijack.nft"
grep -Eq 'ip6 daddr @reserved_ip6[[:space:]]+ip6 daddr != fc00::/18[[:space:]]+counter return' "$dir/hijack.nft" ||
	fail 'hijack.ut did not exempt fallback fake_ip6_range from reserved_ip6'
grep -Eq 'ip daddr @reserved_ip[[:space:]]+ip daddr != 198\.18\.0\.0/15[[:space:]]+counter return' "$dir/hijack.nft" ||
	fail 'hijack.ut did not exempt fallback fake_ip_range from reserved_ip'
grep -Fq 'icmpv6 type echo-request ip6 daddr fc00::/18 counter redirect' "$dir/hijack.nft" ||
	fail 'hijack.ut missing fallback fake_ip6_range ping hijack'

mkdir -p "$dir/uci-redirect"
awk -v q="'" '
	BEGIN { in_lan_ac = 0 }
	{
		if ($0 ~ /tcp_mode/) sub(q "tproxy" q, q "redirect" q)
		if ($0 ~ /^config lan_access_control/) in_lan_ac = 1
		else if ($0 ~ /^config /) in_lan_ac = 0
		if (in_lan_ac && $0 ~ ("option " q "proxy" q)) sub(q "1" q, q "0" q)
		print
	}
' "$momo_conf" > "$dir/uci-redirect/momo"
run_utpl "$dir/uci-redirect" "$dir/hijack-profile.json" "$dir/hijack-redirect.nft"
if grep -Eq 'counter[[:space:]]+counter' "$dir/hijack-redirect.nft"; then
	fail 'hijack.ut generated invalid duplicate counter statement in lan_redirect'
fi
grep -Eq 'meta nfproto @proxy_nfproto meta l4proto tcp counter[[:space:]]+return #' "$dir/hijack-redirect.nft" ||
	fail 'hijack.ut missing valid lan_redirect return rule'
printf 'PASS hijack.ut renders fallback Fake-IPv6 rules and valid lan_redirect syntax\n'

# 4. Test momo.init helpers (ensure_cache_dir, env params, and cgroup_id default)
IPKG_INSTROOT="$dir/root"
mkdir -p "$IPKG_INSTROOT/etc/momo/scripts" "$IPKG_INSTROOT/usr/share/libubox"
cp "$include_sh" "$IPKG_INSTROOT/etc/momo/scripts/include.sh"
ln -s /usr/share/libubox/jshn.sh "$IPKG_INSTROOT/usr/share/libubox/jshn.sh"
sed "s%/etc/crontabs/root%$dir/crontab%g" "$momo_init" > "$dir/init.sh"
extra_command() { :; }
. "$dir/init.sh"

TEMP_DIR="$dir/tmp"
RUN_DIR="$dir/run"
RUN_PROFILE_PATH="$dir/init-profile.json"
LOG_DIR="$dir/log"
CORE_LOG_PATH="$LOG_DIR/core.log"
APP_LOG_PATH="$LOG_DIR/app.log"
PID_FILE_PATH="$TEMP_DIR/momo.pid"
STARTED_FLAG_PATH="$TEMP_DIR/flag"
PROG="$(command -v sing-box)"
: > "$dir/crontab"

cat > "$dir/cache-enabled.json" <<JSON
{
  "experimental": {
    "cache_file": {
      "enabled": true,
      "path": "$dir/cache/nested/cache.db"
    }
  }
}
JSON
cat > "$dir/cache-disabled.json" <<JSON
{
  "experimental": {
    "cache_file": {
      "enabled": false,
      "path": "$dir/disabled-cache/cache.db"
    }
  }
}
JSON

ensure_cache_dir "$dir/cache-enabled.json"
[ -d "$dir/cache/nested" ] || fail 'ensure_cache_dir did not create missing nested directory'
ensure_cache_dir "$dir/cache-disabled.json"
[ ! -d "$dir/disabled-cache" ] || fail 'ensure_cache_dir created directory when cache disabled'

env_go_max_procs_override=''
env_go_mem_limit_override=''
config_load() { return 0; }
config_get() {
	local val="${4:-}"
	case "${2:-}.${3:-}" in
		config.enabled) val=1 ;;
		procd.env_go_max_procs) val="$env_go_max_procs_override" ;;
		procd.env_go_mem_limit) val="$env_go_mem_limit_override" ;;
	esac
	export "$1=$val"
}
config_get_bool() { config_get "$@"; }
procd_open_instance() { :; }
procd_set_param() { :; }
procd_append_param() { printf '%s\n' "$*" >> "$dir/procd-params.log"; }
procd_close_instance() { :; }

momo_profile_prepared=1
: > "$RUN_PROFILE_PATH"
: > "$dir/procd-params.log"
start_service
if grep -q '^env ' "$dir/procd-params.log"; then
	fail 'start_service appended empty GOMAXPROCS/GOMEMLIMIT env params'
fi

env_go_mem_limit_override='180MiB'
: > "$dir/procd-params.log"
start_service
grep -qx 'env GOMEMLIMIT=180MiB' "$dir/procd-params.log" || fail 'start_service did not pass GOMEMLIMIT=180MiB'
if grep -q '^env GOMAXPROCS=' "$dir/procd-params.log"; then
	fail 'start_service passed empty GOMAXPROCS'
fi

init_cgroup_default=$(sed -n 's/.*config_get cgroup_id "routing" "cgroup_id" "\([^"]*\)".*/\1/p' "$momo_init")
hijack_cgroup_default=$(sed -n "s/.*cgroup_id = .*?? '\([^']*\)'.*/\1/p" "$hijack_ut")
[ "$init_cgroup_default" = "0x07250725" ] && [ "$init_cgroup_default" = "$hijack_cgroup_default" ] ||
	fail "cgroup_id default mismatch: init=$init_cgroup_default hijack=$hijack_cgroup_default"
printf 'PASS momo.init ensure_cache_dir, env handling, and cgroup_id defaults\n'
