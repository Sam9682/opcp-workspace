#!/bin/bash
#
# Readiness check of the VCF deployment JSON parameter file used by CloudStore.
#
# Checks performed:
#   1. File exists and is valid JSON (a single object)
#   2. Field names: every expected field is present and not empty;
#      unknown fields (typos) are reported
#   3. Format of values: IPv4 addresses, CIDRs, VLAN ids (1-4094), UUIDs
#   4. Passwords (appliance_password, appliance_xapikey, vcf_master_password,
#      esxi_root_password) have at least 15 characters (values are never printed)
#   5. OpenStack (read-only commands):
#        - customer_network_name and external_network_id exist
#        - VCF-MGT: vcf_mgmt_network_name exists, its VLAN = vcf_mgmt_network_vlan_id,
#          vcf_mgmt_subnet_name exists on that network, vcf_mgmt_dhcp_ip is the
#          first IP of its allocation_pools
#        - overlay / vmotion / vsan: <x>_network_id exists, its VLAN = <x>_vlan_id,
#          <x>_subnet_id exists, belongs to <x>_network_id, CIDR = <x>_subnet_range
#        - flavor_name exists
#
# Prerequisites: jq; for step 5: openstack CLI and OS_* credentials sourced.
# Usage: ./check_vcf_json_readiness.sh <parameters.json>
#
# The script never modifies the caller's environment: it runs in its own process
# and only reads the OS_* variables. It refuses to be sourced.

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  echo "ERROR: do not source this script, run it: ./$(basename "${BASH_SOURCE[0]}")" >&2
  return 2
fi

set -u

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
EXPECTED_FIELDS=(
  appliance_password appliance_xapikey bootstrap_dns_server
  customer_network_dhcp_ip customer_network_name debug dns_create_records
  dns_server dns_zone esxi_install_timeout esxi_root_password esxi_setup_script
  external_network_id flavor_name image_name keycloak_clusterissuer
  keycloak_request_cpu keycloak_request_memory lacp ntp_server
  openstack_auth_type openstack_endpoint_type openstack_identity_api_version
  overlay_network_id overlay_subnet_id overlay_subnet_range overlay_vlan_id
  pairing_source vcf_deployer_ip vcf_deployer_url vcf_master_password
  vcf_mgmt_dhcp_ip vcf_mgmt_network_name vcf_mgmt_network_vlan_id
  vcf_mgmt_subnet_name vcf_subdomain vmotion_network_id vmotion_subnet_id
  vmotion_subnet_range vmotion_vlan_id vsan_network_id vsan_subnet_id
  vsan_subnet_range vsan_vlan_id
)
PASSWORD_FIELDS=(appliance_password appliance_xapikey vcf_master_password esxi_root_password)
PASSWORD_MIN_LEN=15
IP_FIELDS=(bootstrap_dns_server customer_network_dhcp_ip dns_server ntp_server
           vcf_deployer_ip vcf_mgmt_dhcp_ip)
CIDR_FIELDS=(overlay_subnet_range vmotion_subnet_range vsan_subnet_range)
VLAN_FIELDS=(vcf_mgmt_network_vlan_id overlay_vlan_id vmotion_vlan_id vsan_vlan_id)
UUID_FIELDS=(external_network_id overlay_network_id overlay_subnet_id
             vmotion_network_id vmotion_subnet_id vsan_network_id vsan_subnet_id)

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [ -t 1 ]; then
  RED=$'\e[31m'; GREEN=$'\e[32m'; YELLOW=$'\e[33m'; BOLD=$'\e[1m'; RST=$'\e[0m'
else
  RED=""; GREEN=""; YELLOW=""; BOLD=""; RST=""
fi
OKS=0
ERRORS=0
WARNINGS=0
ok()   { echo "  ${GREEN}[ OK ]${RST} $*"; OKS=$((OKS + 1)); }
ko()   { echo "  ${RED}[FAIL]${RST} $*"; ERRORS=$((ERRORS + 1)); }
warn() { echo "  ${YELLOW}[WARN]${RST} $*"; WARNINGS=$((WARNINGS + 1)); }
info() { echo "  [INFO] $*"; }
title() { echo; echo "${BOLD}== $* ==${RST}"; }

summary_and_exit() {
  title "Summary"
  echo "  File    : $JSON_FILE"
  echo "  Checks  : $((OKS + WARNINGS + ERRORS)) total"
  echo "  ${GREEN}[ OK ]${RST}  : $OKS"
  echo "  ${YELLOW}[WARN]${RST}  : $WARNINGS"
  echo "  ${RED}[FAIL]${RST}  : $ERRORS"
  if [ "$ERRORS" -eq 0 ]; then
    echo "  ${GREEN}${BOLD}JSON parameter file is READY for the VCF deployment.${RST}"
    exit 0
  else
    echo "  ${RED}${BOLD}JSON parameter file is NOT ready: fix the failures above.${RST}"
    exit 1
  fi
}

# ----------------------------------------------------------------------------
# Arguments / prerequisites
# ----------------------------------------------------------------------------
if [ $# -ne 1 ]; then
  echo "Usage: $0 <parameters.json>" >&2
  exit 2
fi
JSON_FILE="$1"
command -v jq >/dev/null 2>&1 || { echo "ERROR: 'jq' not found in PATH" >&2; exit 2; }

# get <field> -> value as a string ("" if absent or null)
# (not "// \"\"": that would also turn a boolean false into "")
get() { jq -r --arg k "$1" 'if .[$k] == null then "" else .[$k] | tostring end' "$JSON_FILE"; }

# ----------------------------------------------------------------------------
# 1. File
# ----------------------------------------------------------------------------
title "JSON file"
if [ ! -r "$JSON_FILE" ]; then
  ko "file '$JSON_FILE' not found or not readable"
  summary_and_exit
fi
if ! jq -e 'type == "object"' "$JSON_FILE" >/dev/null 2>&1; then
  ko "file '$JSON_FILE' is not a valid JSON object"
  jq empty "$JSON_FILE" 2>&1 | sed 's/^/         /'
  summary_and_exit
fi
ok "file '$JSON_FILE' is a valid JSON object"

# ----------------------------------------------------------------------------
# 2. Field names
# ----------------------------------------------------------------------------
title "Field names"
for f in "${EXPECTED_FIELDS[@]}"; do
  if ! jq -e --arg k "$f" 'has($k)' "$JSON_FILE" >/dev/null; then
    ko "missing field '$f'"
  elif [ -z "$(get "$f")" ]; then
    ko "field '$f' is empty or null"
  else
    ok "field '$f' present"
  fi
done
while IFS= read -r k; do
  [ -z "$k" ] && continue
  warn "unknown field '$k' (typo?)"
done < <(jq -r --args 'keys[] as $k | select(($ARGS.positional | index($k)) == null) | $k' \
           "${EXPECTED_FIELDS[@]}" < "$JSON_FILE")   # with --args, the file must come on stdin

# ----------------------------------------------------------------------------
# 3. Value formats
# ----------------------------------------------------------------------------
title "Value formats"

is_ipv4() {
  local IFS=. o a b c d
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  read -r a b c d <<< "$1"
  for o in "$a" "$b" "$c" "$d"; do [ "$o" -le 255 ] || return 1; done
}

for f in "${IP_FIELDS[@]}"; do
  v="$(get "$f")"; [ -z "$v" ] && continue
  is_ipv4 "$v" && ok "$f = $v is a valid IPv4 address" || ko "$f = '$v' is not a valid IPv4 address"
done
for f in "${CIDR_FIELDS[@]}"; do
  v="$(get "$f")"; [ -z "$v" ] && continue
  # ${v%/*} / ${v#*/} rather than BASH_REMATCH, which is_ipv4 overwrites
  if [[ "$v" =~ ^[^/]+/[0-9]+$ ]] && is_ipv4 "${v%/*}" && [ "${v#*/}" -le 32 ]; then
    ok "$f = $v is a valid CIDR"
  else
    ko "$f = '$v' is not a valid IPv4 CIDR"
  fi
done
for f in "${VLAN_FIELDS[@]}"; do
  v="$(get "$f")"; [ -z "$v" ] && continue
  if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ] && [ "$v" -le 4094 ]; then
    ok "$f = $v is a valid VLAN id"
  else
    ko "$f = '$v' is not a valid VLAN id (1-4094)"
  fi
done
for f in "${UUID_FIELDS[@]}"; do
  v="$(get "$f")"; [ -z "$v" ] && continue
  if [[ "$v" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
    ok "$f is a valid UUID"
  else
    ko "$f = '$v' is not a valid UUID"
  fi
done
# VLAN ids must be distinct
dups="$(for f in "${VLAN_FIELDS[@]}"; do get "$f"; done | grep . | sort | uniq -d | tr '\n' ' ')"
[ -z "$dups" ] && ok "VLAN ids are all distinct" || ko "duplicated VLAN id(s): $dups"

# ----------------------------------------------------------------------------
# 4. Passwords (values never displayed)
# ----------------------------------------------------------------------------
title "Passwords"
for f in "${PASSWORD_FIELDS[@]}"; do
  v="$(get "$f")"
  len=${#v}
  if [ "$len" -ge "$PASSWORD_MIN_LEN" ]; then
    ok "$f has $len characters (min $PASSWORD_MIN_LEN)"
  else
    ko "$f has only $len characters (min $PASSWORD_MIN_LEN)"
  fi
done

# ----------------------------------------------------------------------------
# 5. OpenStack resources
# ----------------------------------------------------------------------------
title "OpenStack resources"

# The openstack CLI may be a binary in PATH, or (e.g. on OPCP hosts) an alias /
# function of the interactive shell wrapping "kubectl exec ... -- openstack".
# Override with: OPENSTACK_CMD="kubectl -n openstack exec deploy/osc -- openstack" ./script
OS_CMD=()

# Drop TTY/stdin flags of a kubectl exec wrapper: a TTY merges stderr into the JSON
# output (and adds CRs), and -i would swallow the stdin of the script's read loops.
strip_kubectl_tty() {
  local w out=() in_exec=0
  for w in "${OS_CMD[@]}"; do
    [ "$w" = "exec" ] && in_exec=1
    [ "$w" = "--" ] && in_exec=0
    if [ "$in_exec" -eq 1 ]; then
      case "$w" in -i|-t|-it|-ti|--stdin|--tty|--stdin=true|--tty=true) continue ;; esac
    fi
    out+=("$w")
  done
  OS_CMD=("${out[@]}")
}

resolve_openstack() {
  local def val
  if [ -n "${OPENSTACK_CMD:-}" ]; then
    eval "OS_CMD=($OPENSTACK_CMD)"
  elif type -P openstack >/dev/null 2>&1; then
    return 0
  else
    def="$(bash -ic 'alias openstack' 2>/dev/null </dev/null | grep -m1 '^alias openstack=')"
    if [ -n "$def" ]; then
      eval "val=${def#alias openstack=}"   # unquote the alias value
      eval "OS_CMD=($val)"
    else
      # Keep only the function body (rc files may print banners on stdout).
      def="$(bash -ic 'declare -f openstack' 2>/dev/null </dev/null | sed -n '/^openstack ()/,$p')"
      if [ -n "$def" ] && eval "$def" 2>/dev/null; then
        info "using 'openstack' shell function from the interactive shell"
        return 0
      fi
      return 1
    fi
  fi
  [ "${#OS_CMD[@]}" -gt 0 ] || return 1
  strip_kubectl_tty
  info "using openstack command: ${OS_CMD[*]}"
  openstack() { "${OS_CMD[@]}" "$@"; }
}

if ! resolve_openstack; then
  ko "'openstack' not found (set OPENSTACK_CMD), OpenStack checks skipped"
  summary_and_exit
fi
if ! openstack token issue -f value -c id >/dev/null 2>&1; then
  ko "cannot authenticate to OpenStack (source your openrc file), OpenStack checks skipped"
  summary_and_exit
fi

# check_vlan <label> <network show JSON> <expected vlan>
check_vlan() {
  local label="$1" nd="$2" exp="$3" seg
  [ -z "$exp" ] && return
  seg="$(echo "$nd" | jq -r '."provider:segmentation_id" // ""')"
  if [ -z "$seg" ] || [ "$seg" = "None" ]; then
    warn "$label: VLAN id not visible (admin rights needed), expected $exp not verified"
  elif [ "$seg" = "$exp" ]; then
    ok "$label: VLAN id is $seg"
  else
    ko "$label: VLAN id is $seg, JSON says $exp"
  fi
}

# check_network_by_id <label> <network id> -> sets NET_JSON ("" if not found)
check_network_by_id() {
  local label="$1" nid="$2"
  NET_JSON=""
  [ -z "$nid" ] && { ko "$label: no network id in JSON"; return 1; }
  if NET_JSON="$(openstack network show "$nid" -f json 2>/dev/null)"; then
    ok "$label: network $nid exists ('$(echo "$NET_JSON" | jq -r '.name')')"
  else
    NET_JSON=""
    ko "$label: network $nid not found"
    return 1
  fi
}

# check_network_by_name <label> <network name> -> sets NET_JSON ("" if not found)
check_network_by_name() {
  local label="$1" name="$2" nets n
  NET_JSON=""
  [ -z "$name" ] && { ko "$label: no network name in JSON"; return 1; }
  nets="$(openstack network list --name "$name" -f json 2>/dev/null || echo '[]')"
  n="$(echo "$nets" | jq 'length')"
  case "$n" in
    0) ko "$label: network '$name' not found"; return 1 ;;
    1) ;;
    *) ko "$label: $n networks named '$name' found, ambiguous"; return 1 ;;
  esac
  NET_JSON="$(openstack network show "$(echo "$nets" | jq -r '.[0].ID')" -f json)"
  ok "$label: network '$name' exists ($(echo "$NET_JSON" | jq -r '.id'))"
}

# check_mgmt_dhcp_ip <subnet id> <subnet name>
# vcf_mgmt_dhcp_ip must be the first IP of the subnet allocation_pools
# (lowest pool start when there are several pools).
check_mgmt_dhcp_ip() {
  local sid="$1" sname="$2" sd first exp
  exp="$(get vcf_mgmt_dhcp_ip)"
  if ! sd="$(openstack subnet show "$sid" -f json 2>/dev/null)"; then
    ko "vcf_mgmt_dhcp_ip: cannot read subnet '$sname', allocation_pools not verified"
    return
  fi
  # allocation_pools is a list of {start,end} objects, or a "start-end[,...]"
  # string with older clients: normalise to the list of pool start IPs.
  first="$(echo "$sd" | jq -r '
      .allocation_pools
      | if type == "array" then .[] | (if type == "object" then .start else tostring | split("-")[0] end)
        elif type == "string" then split(",")[] | split("-")[0]
        else empty end
      | gsub("\\s"; "")' \
    | grep . | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | head -n1)"
  if [ -z "$first" ]; then
    ko "vcf_mgmt_dhcp_ip: subnet '$sname' has no allocation_pools"
  elif [ "$exp" = "$first" ]; then
    ok "vcf_mgmt_dhcp_ip: $exp is the first IP of '$sname' allocation_pools"
  else
    ko "vcf_mgmt_dhcp_ip: JSON says '$exp' but the first IP of '$sname' allocation_pools is $first"
  fi
}

# --- Customer (CLOUDSTORE) and external networks
echo "  -- customer / external networks"
check_network_by_name "customer_network_name" "$(get customer_network_name)"
check_network_by_id "external_network_id" "$(get external_network_id)"

# --- VCF management network (by name)
echo "  -- VCF management network"
if check_network_by_name "vcf_mgmt_network_name" "$(get vcf_mgmt_network_name)"; then
  check_vlan "vcf_mgmt_network_name" "$NET_JSON" "$(get vcf_mgmt_network_vlan_id)"
  mgmt_nid="$(echo "$NET_JSON" | jq -r '.id')"
  sname="$(get vcf_mgmt_subnet_name)"
  if [ -z "$sname" ]; then
    ko "vcf_mgmt_subnet_name: no subnet name in JSON"
  else
    subnets="$(openstack subnet list --network "$mgmt_nid" --name "$sname" -f json 2>/dev/null || echo '[]')"
    n="$(echo "$subnets" | jq 'length')"
    case "${n:-0}" in
      0) ko "vcf_mgmt_subnet_name: subnet '$sname' not found on network '$(get vcf_mgmt_network_name)'" ;;
      1) ok "vcf_mgmt_subnet_name: subnet '$sname' exists on network '$(get vcf_mgmt_network_name)'"
         check_mgmt_dhcp_ip "$(echo "$subnets" | jq -r '.[0].ID')" "$sname" ;;
      *) ko "vcf_mgmt_subnet_name: $n subnets named '$sname' on the network, ambiguous" ;;
    esac
  fi
fi

# --- overlay / vmotion / vsan (by id)
for x in overlay vmotion vsan; do
  echo "  -- $x network"
  nid="$(get "${x}_network_id")"
  if check_network_by_id "${x}_network_id" "$nid"; then
    check_vlan "${x}_network_id" "$NET_JSON" "$(get "${x}_vlan_id")"
  fi
  sid="$(get "${x}_subnet_id")"
  if [ -z "$sid" ]; then
    ko "${x}_subnet_id: no subnet id in JSON"
    continue
  fi
  if ! sd="$(openstack subnet show "$sid" -f json 2>/dev/null)"; then
    ko "${x}_subnet_id: subnet $sid not found"
    continue
  fi
  ok "${x}_subnet_id: subnet $sid exists ('$(echo "$sd" | jq -r '.name')')"
  snet="$(echo "$sd" | jq -r '.network_id')"
  if [ "$snet" = "$nid" ]; then
    ok "${x}_subnet_id: subnet belongs to ${x}_network_id"
  else
    ko "${x}_subnet_id: subnet belongs to network $snet, not ${x}_network_id ($nid)"
  fi
  scidr="$(echo "$sd" | jq -r '.cidr')"
  exp="$(get "${x}_subnet_range")"
  if [ "$scidr" = "$exp" ]; then
    ok "${x}_subnet_range: matches subnet CIDR $scidr"
  else
    ko "${x}_subnet_range: JSON says '$exp' but subnet CIDR is $scidr"
  fi
done

# --- Flavor
echo "  -- flavor"
flavor="$(get flavor_name)"
if [ -z "$flavor" ]; then
  ko "flavor_name: no flavor name in JSON"
elif openstack flavor show "$flavor" -f json >/dev/null 2>&1; then
  ok "flavor_name: flavor '$flavor' exists"
else
  ko "flavor_name: flavor '$flavor' not found"
fi

summary_and_exit
