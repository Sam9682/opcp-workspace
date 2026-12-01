#!/bin/bash
#
# Pre-deployment readiness check of an OpenStack environment for a VCF
# deployment via CloudStore.
#
# Checks performed (for the project chosen interactively):
#   1. >= 8 baremetal nodes owned by the project (5 VCF management + 3 VCF workload)
#   2. Baremetal nodes: owner = project, no instance, no VIF attached, no port group,
#      not in maintenance, provision state "available", trait CUSTOM_VCF present
#   3. Networks / subnets created by create_openstack_resources_for_cloudstore.sh:
#        - exist, owned by the project (CLOUDSTORE is shared and not project-owned)
#        - subnets exist and belong to the project
#        - VCF-MGT subnet is a /22 (a.b.c.0/22) with allocation pool
#          a.b.(c+2).1 - a.b.(c+3).250; every other subnet is a /24
#        - no port attached (DHCP ports are tolerated and reported; ports on the
#          shared CLOUDSTORE network are only a warning since it is in use)
#        - no IPv4 range overlap between any of their subnets (CLOUDSTORE included)
#   4. VCF image: selected interactively, must belong to the project or be public
#
# Prerequisites: openstack CLI (+ baremetal plugin), jq, OS_* credentials sourced.
# Usage: ./check_openstack_vcf_readiness.sh
#
# The script never modifies the caller's environment: it runs in its own process
# and only reads the OS_* variables. It refuses to be sourced, which would leak its
# variables/functions (and an "openstack" function) into the current shell.

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  echo "ERROR: do not source this script, run it: ./$(basename "${BASH_SOURCE[0]}")" >&2
  return 2
fi

set -u

# ----------------------------------------------------------------------------
# Configuration (must match create_openstack_resources_for_cloudstore.sh)
# ----------------------------------------------------------------------------
MGMT_NODES_REQUIRED=5
WKLD_NODES_REQUIRED=3
MIN_NODES=$((MGMT_NODES_REQUIRED + WKLD_NODES_REQUIRED))

VCF_TRAIT="CUSTOM_VCF"               # trait required on every baremetal node

CS_NETWORK_NAME="CLOUDSTORE"          # shared network, not owned by the project
MGMT_NETWORK_NAME="VCF-MGT"           # VCF management domain network
MGMT_PREFIX=22                        # VCF-MGT subnet: a.b.c.0/22,
                                      #   allocation pool a.b.(c+2).1 - a.b.(c+3).250
OTHER_PREFIX=24                       # every other subnet: /24
PROJECT_NETWORKS=(
  "VCF-MGT"
  "VCF-Overlay-MD"
  "VCF-Vmotion-MD"
  "VCF-Vsan-MD"
  "VCF-Overlay-WKLD"
  "VCF-Vmotion-WKLD"
  "VCF-Vsan-WKLD"
  "Extnet"
)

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

# ----------------------------------------------------------------------------
# Prerequisites
# ----------------------------------------------------------------------------
# The openstack CLI may be a binary in PATH, or (e.g. on OPCP hosts) an alias /
# function of the interactive shell wrapping "kubectl exec ... -- openstack".
# Aliases and functions are not inherited by scripts, so resolve them here.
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
    # Ask the user's interactive shell how it defines "openstack".
    def="$(bash -ic 'alias openstack' 2>/dev/null | grep -m1 '^alias openstack=')"
    if [ -n "$def" ]; then
      eval "val=${def#alias openstack=}"   # unquote the alias value
      eval "OS_CMD=($val)"
    else
      # Keep only the function body (rc files may print banners on stdout).
      def="$(bash -ic 'declare -f openstack' 2>/dev/null </dev/null | sed -n '/^openstack ()/,$p')"
      if [ -n "$def" ] && eval "$def" 2>/dev/null; then
        echo "Using 'openstack' shell function from the interactive shell."
        return 0
      fi
      return 1
    fi
  fi
  [ "${#OS_CMD[@]}" -gt 0 ] || return 1
  strip_kubectl_tty
  echo "Using openstack command: ${OS_CMD[*]}"
  openstack() { "${OS_CMD[@]}" "$@"; }
}

if ! resolve_openstack; then
  echo "ERROR: 'openstack' not found (no binary in PATH, no alias/function in the interactive shell)." >&2
  echo "       Set OPENSTACK_CMD, e.g.: OPENSTACK_CMD='kubectl -n <ns> exec <pod> -- openstack' $0" >&2
  exit 2
fi
command -v jq >/dev/null 2>&1 || { echo "ERROR: 'jq' not found in PATH" >&2; exit 2; }
if ! openstack token issue -f value -c id >/dev/null 2>&1; then
  echo "ERROR: cannot authenticate to OpenStack. Source your openrc file first." >&2
  exit 2
fi
if ! openstack baremetal node list >/dev/null 2>&1; then
  echo "ERROR: 'openstack baremetal' commands failed (plugin missing or insufficient rights)." >&2
  exit 2
fi

# ----------------------------------------------------------------------------
# Generic interactive chooser: choose "<prompt>" <array name of "id|label">
# Result in $CHOICE (the id)
# ----------------------------------------------------------------------------
choose() {
  local prompt="$1"; local -n _items="$2"
  local i=1 sel
  for item in "${_items[@]}"; do
    printf "  %2d) %s\n" "$i" "${item#*|}"
    i=$((i + 1))
  done
  while true; do
    read -r -p "$prompt [1-${#_items[@]}]: " sel
    if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#_items[@]}" ]; then
      CHOICE="${_items[$((sel - 1))]%%|*}"
      CHOICE_LABEL="${_items[$((sel - 1))]#*|}"
      return 0
    fi
    echo "  Invalid selection."
  done
}

# ----------------------------------------------------------------------------
# 1. Project selection
# ----------------------------------------------------------------------------
title "Project selection"
mapfile -t PROJECT_ITEMS < <(openstack project list -f json | jq -r '.[] | "\(.ID)|\(.Name) (\(.ID))"')
if [ "${#PROJECT_ITEMS[@]}" -eq 0 ]; then
  echo "ERROR: no project visible." >&2
  exit 2
fi
choose "Select the project used for the VCF deployment" PROJECT_ITEMS
PROJECT_ID="$CHOICE"
PROJECT_NAME="$(openstack project show "$PROJECT_ID" -f value -c name)"
echo "Selected project: ${BOLD}${PROJECT_NAME}${RST} ($PROJECT_ID)"

# ----------------------------------------------------------------------------
# 2. Baremetal nodes
# ----------------------------------------------------------------------------
title "Baremetal nodes"
NODES_JSON="$(openstack baremetal node list --long -f json)"

# Field names differ slightly between releases: use fallbacks.
OWNED_NODES="$(echo "$NODES_JSON" | jq -c --arg p "$PROJECT_ID" '
  [ .[] | select((.owner // .Owner // "") == $p) ]')"
OWNED_COUNT="$(echo "$OWNED_NODES" | jq 'length')"

if [ "$OWNED_COUNT" -ge "$MIN_NODES" ]; then
  ok "$OWNED_COUNT baremetal node(s) owned by project (required: $MIN_NODES = $MGMT_NODES_REQUIRED mgmt + $WKLD_NODES_REQUIRED workload)"
else
  ko "only $OWNED_COUNT baremetal node(s) owned by project (required: $MIN_NODES = $MGMT_NODES_REQUIRED mgmt + $WKLD_NODES_REQUIRED workload)"
fi

# Nodes with a different owner: report them (they must not be counted).
echo "$NODES_JSON" | jq -r --arg p "$PROJECT_ID" '
  .[] | select((.owner // .Owner // "") != $p)
  | "\(.name // .Name // .uuid // .UUID)|\(.owner // .Owner // "")"' | while IFS='|' read -r n o; do
    if [ -z "$o" ]; then
      info "node '$n' has no owner (not usable by this project)"
    else
      info "node '$n' belongs to another project ($o)"
    fi
  done

# Per-node checks on owned nodes.
while IFS= read -r node; do
  [ -z "$node" ] && continue
  uuid="$(echo "$node" | jq -r '.uuid // .UUID')"
  name="$(echo "$node" | jq -r '.name // .Name // .uuid // .UUID')"
  inst="$(echo "$node" | jq -r '.instance_uuid // ."Instance UUID" // ""')"
  prov="$(echo "$node" | jq -r '.provision_state // ."Provisioning State" // ""')"
  maint="$(echo "$node" | jq -r '.maintenance // .Maintenance // false')"
  echo "  -- node $name ($uuid)"

  ok "owner is the selected project"

  if [ -n "$inst" ] && [ "$inst" != "null" ]; then
    ko "node $name has instance assigned: $inst"
  else
    ok "no instance assigned"
  fi

  if [ "$prov" = "available" ]; then
    ok "provision state: available"
  else
    ko "node $name provision state is '$prov' (expected 'available')"
  fi

  if [ "$maint" = "true" ] || [ "$maint" = "True" ]; then
    ko "node $name is in maintenance mode"
  fi

  vifs="$(openstack baremetal node vif list "$uuid" -f json 2>/dev/null | jq 'length' 2>/dev/null || echo 0)"
  if [ "${vifs:-0}" -gt 0 ]; then
    ko "node $name has $vifs VIF(s) attached"
  else
    ok "no VIF attached"
  fi

  pgs="$(openstack baremetal port group list --node "$uuid" -f json 2>/dev/null | jq 'length' 2>/dev/null || echo 0)"
  if [ "${pgs:-0}" -gt 0 ]; then
    ko "node $name has $pgs baremetal port group(s) defined"
  else
    ok "no baremetal port group"
  fi

  # Trait check (output is [{"Traits": "X"}, ...] or a list of strings depending on release)
  if traits_json="$(openstack baremetal node trait list "$uuid" -f json 2>/dev/null)"; then
    if echo "$traits_json" | jq -e --arg t "$VCF_TRAIT" \
        'any(.[]; (if type == "object" then (.Traits // .traits // "") else . end) == $t)' >/dev/null 2>&1; then
      ok "trait $VCF_TRAIT present"
    else
      ko "node $name is missing trait $VCF_TRAIT"
    fi
  else
    ko "node $name: unable to list traits"
  fi
done < <(echo "$OWNED_NODES" | jq -c '.[]')

# ----------------------------------------------------------------------------
# 3. Networks and subnets
# ----------------------------------------------------------------------------
title "Networks and subnets"

# ipv4_to_int <a.b.c.d> -> prints the integer value, returns 1 if invalid
ipv4_to_int() {
  local IFS=. a b c d o
  read -r a b c d <<< "$1"
  for o in "$a" "$b" "$c" "$d"; do
    [[ "$o" =~ ^[0-9]+$ ]] && [ "$o" -le 255 ] || return 1
  done
  echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

# int_to_ipv4 <int> -> prints a.b.c.d
int_to_ipv4() {
  echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"
}

# check_subnet_format <network name> <subnet name> <subnet show JSON>
# VCF-MGT: /22 with allocation pool a.b.(c+2).1 - a.b.(c+3).250; others: /24.
check_subnet_format() {
  local net="$1" sname="$2" sd="$3" cidr prefix addr ip
  cidr="$(echo "$sd" | jq -r '.cidr // ""')"
  prefix="${cidr#*/}"; addr="${cidr%/*}"

  if [ "$net" != "$MGMT_NETWORK_NAME" ]; then
    if [ "$prefix" = "$OTHER_PREFIX" ]; then
      ok "subnet '$sname' is a /$OTHER_PREFIX"
    else
      ko "subnet '$sname' ($cidr) must be a /$OTHER_PREFIX"
    fi
    return
  fi

  # Management domain subnet
  if [ "$prefix" != "$MGMT_PREFIX" ]; then
    ko "management subnet '$sname' ($cidr) must be a /$MGMT_PREFIX (allocation pool not checked)"
    return
  fi
  if ! ip="$(ipv4_to_int "$addr")"; then
    ko "management subnet '$sname' has an invalid CIDR '$cidr'"
    return
  fi
  ok "management subnet '$sname' is a /$MGMT_PREFIX"

  local base exp_start exp_end pools npools
  base=$(( ip & ~((1 << (32 - MGMT_PREFIX)) - 1) & 0xFFFFFFFF ))
  exp_start="$(int_to_ipv4 $(( base + 2 * 256 + 1 )))"
  exp_end="$(int_to_ipv4 $(( base + 3 * 256 + 250 )))"

  # allocation_pools is a list of {start,end} or, on older clients, "start-end" strings
  pools="$(echo "$sd" | jq -r '
    (.allocation_pools // []) | (if type == "array" then . else [.] end) | .[]
    | if type == "object" then "\(.start)-\(.end)"
      else (tostring | split(",")[] | gsub("^\\s+|\\s+$"; "")) end')"
  npools="$(printf '%s\n' "$pools" | grep -c .)"
  if [ "$npools" -eq 1 ] && [ "$pools" = "$exp_start-$exp_end" ]; then
    ok "allocation pool is $exp_start - $exp_end"
  else
    ko "management subnet '$sname' allocation pool is '$(echo $pools)' (expected $exp_start-$exp_end)"
  fi
}

# check_network <name> <project_owned: yes|no>
check_network() {
  local name="$1" owned="$2"
  local nets nid nproj nshared nstatus
  echo "  -- network $name"

  nets="$(openstack network list --name "$name" -f json)"
  case "$(echo "$nets" | jq 'length')" in
    0) ko "network '$name' not found"; return ;;
    1) ;;
    *) ko "several networks named '$name' found, ambiguous"; return ;;
  esac
  nid="$(echo "$nets" | jq -r '.[0].ID')"
  local details
  details="$(openstack network show "$nid" -f json)"
  nproj="$(echo "$details" | jq -r '.project_id // ""')"
  nshared="$(echo "$details" | jq -r '.shared // false')"
  nstatus="$(echo "$details" | jq -r '.status // ""')"

  if [ "$owned" = "yes" ]; then
    if [ "$nproj" = "$PROJECT_ID" ]; then
      ok "network belongs to the selected project"
    else
      ko "network '$name' belongs to project '${nproj:-none}' instead of $PROJECT_ID"
    fi
  else
    if [ "$nshared" = "true" ] || [ "$nshared" = "True" ]; then
      ok "network is shared"
    else
      ko "network '$name' is not shared"
    fi
  fi
  [ "$nstatus" = "ACTIVE" ] || warn "network status is '$nstatus'"

  # Subnets
  local subnets_json scount
  subnets_json="$(openstack subnet list --network "$nid" -f json)"
  scount="$(echo "$subnets_json" | jq 'length')"
  if [ "$scount" -eq 0 ]; then
    ko "network '$name' has no subnet"
  else
    while IFS= read -r sid; do
      local sd sname sproj
      sd="$(openstack subnet show "$sid" -f json)"
      sname="$(echo "$sd" | jq -r '.name')"
      sproj="$(echo "$sd" | jq -r '.project_id // ""')"
      SUBNET_RECORDS+=("$name|$sname|$(echo "$sd" | jq -r '.cidr // ""')")
      if [ "$owned" = "yes" ]; then
        if [ "$sproj" = "$PROJECT_ID" ]; then
          ok "subnet '$sname' ($(echo "$sd" | jq -r '.cidr')) belongs to the selected project"
        else
          ko "subnet '$sname' belongs to project '${sproj:-none}' instead of $PROJECT_ID"
        fi
      else
        ok "subnet '$sname' ($(echo "$sd" | jq -r '.cidr')) exists (shared network, owner not checked)"
      fi
      check_subnet_format "$name" "$sname" "$sd"
    done < <(echo "$subnets_json" | jq -r '.[].ID')
  fi

  # Ports: none allowed except DHCP agent ports (created automatically with DHCP-enabled subnets)
  local ports_json total dhcp other
  ports_json="$(openstack port list --network "$nid" --long -f json)"
  total="$(echo "$ports_json" | jq 'length')"
  dhcp="$(echo "$ports_json" | jq '[.[] | select(."Device Owner" == "network:dhcp")] | length')"
  other=$((total - dhcp))
  if [ "$other" -eq 0 ]; then
    ok "no port attached to the network"
    [ "$dhcp" -gt 0 ] && info "$dhcp DHCP port(s) present (normal)"
  elif [ "$owned" = "no" ]; then
    # Shared CLOUDSTORE network is already in use: attached ports are expected.
    warn "shared network '$name' has $other port(s) attached (expected, network in use):"
    echo "$ports_json" | jq -r '.[] | select(."Device Owner" != "network:dhcp")
      | "         - \(.ID) owner=\(."Device Owner") device=\(."Device ID")"'
  else
    ko "network '$name' has $other port(s) attached:"
    echo "$ports_json" | jq -r '.[] | select(."Device Owner" != "network:dhcp")
      | "         - \(.ID) owner=\(."Device Owner") device=\(."Device ID")"'
  fi
}

SUBNET_RECORDS=()   # "network|subnet|cidr", filled by check_network
check_network "$CS_NETWORK_NAME" "no"
for net in "${PROJECT_NETWORKS[@]}"; do
  check_network "$net" "yes"
done

# ----------------------------------------------------------------------------
# 3b. Subnet range overlap
# ----------------------------------------------------------------------------
title "Subnet range overlap"

# cidrs_overlap <cidr1> <cidr2> -> 0 if the IPv4 ranges overlap
# Two ranges overlap iff they share the same prefix on the shortest of both masks.
cidrs_overlap() {
  local n1="${1%/*}" l1="${1#*/}" n2="${2%/*}" l2="${2#*/}" i1 i2 m
  i1="$(ipv4_to_int "$n1")" || return 2
  i2="$(ipv4_to_int "$n2")" || return 2
  m=$(( l1 < l2 ? l1 : l2 ))
  [ $(( i1 >> (32 - m) )) -eq $(( i2 >> (32 - m) )) ]
}

V4_RECORDS=()
for rec in "${SUBNET_RECORDS[@]}"; do
  cidr="${rec##*|}"
  if [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/([0-9]|[12][0-9]|3[0-2])$ ]]; then
    V4_RECORDS+=("$rec")
  elif [[ "$cidr" == *:* ]]; then
    info "subnet '$(echo "$rec" | cut -d'|' -f2)' ($cidr) is IPv6, not checked for overlap"
  else
    warn "subnet '$(echo "$rec" | cut -d'|' -f2)' has an invalid or empty CIDR '$cidr', not checked for overlap"
  fi
done

OVERLAPS=0
for ((i = 0; i < ${#V4_RECORDS[@]}; i++)); do
  IFS='|' read -r net_a sub_a cidr_a <<< "${V4_RECORDS[$i]}"
  for ((j = i + 1; j < ${#V4_RECORDS[@]}; j++)); do
    IFS='|' read -r net_b sub_b cidr_b <<< "${V4_RECORDS[$j]}"
    if cidrs_overlap "$cidr_a" "$cidr_b"; then
      ko "subnet '$sub_a' ($cidr_a, network $net_a) overlaps subnet '$sub_b' ($cidr_b, network $net_b)"
      OVERLAPS=$((OVERLAPS + 1))
    fi
  done
done
if [ "${#V4_RECORDS[@]}" -eq 0 ]; then
  warn "no IPv4 subnet found, overlap check skipped"
elif [ "$OVERLAPS" -eq 0 ]; then
  ok "no overlap between the ${#V4_RECORDS[@]} IPv4 subnet(s) of the checked networks"
fi

# Port groups / ports owned by the project that are not on the expected networks are
# not in scope; report any leftover port of the project for information.
LEFTOVER="$(openstack port list --project "$PROJECT_ID" -f value -c ID 2>/dev/null | wc -l)"
[ "$LEFTOVER" -gt 0 ] && info "the project owns $LEFTOVER port(s) in total (see network checks above for conflicts)"

# ----------------------------------------------------------------------------
# 4. VCF image
# ----------------------------------------------------------------------------
title "VCF image"
mapfile -t IMAGE_ITEMS < <(openstack image list -f json -c ID -c Name -c Status |
  jq -r '.[] | "\(.ID)|\(.Name) [\(.Status)] (\(.ID))"')
if [ "${#IMAGE_ITEMS[@]}" -eq 0 ]; then
  ko "no image visible"
else
  # Offer images matching "vcf|esx" first; fall back on the full list.
  mapfile -t VCF_ITEMS < <(printf '%s\n' "${IMAGE_ITEMS[@]}" | grep -iE 'vcf|esx|vmware' || true)
  if [ "${#VCF_ITEMS[@]}" -gt 0 ]; then
    echo "Images matching VCF/ESXi:"
    choose "Select the VCF image" VCF_ITEMS
  else
    echo "No image name matches VCF/ESXi, listing all images:"
    choose "Select the VCF image" IMAGE_ITEMS
  fi
  IMAGE_ID="$CHOICE"
  IMG="$(openstack image show "$IMAGE_ID" -f json)"
  iowner="$(echo "$IMG" | jq -r '.owner // .owner_id // ""')"
  istatus="$(echo "$IMG" | jq -r '.status // ""')"
  ivis="$(echo "$IMG" | jq -r '.visibility // ""')"
  echo "  -- image $CHOICE_LABEL (visibility: $ivis)"
  if [ "$iowner" = "$PROJECT_ID" ]; then
    ok "image belongs to the selected project"
  elif [ "$ivis" = "public" ]; then
    ok "image is public (owner '${iowner:-unknown}'), usable by the selected project"
  else
    ko "image owner is '${iowner:-unknown}' instead of $PROJECT_ID"
  fi
  [ "$istatus" = "active" ] && ok "image status: active" || ko "image status is '$istatus' (expected 'active')"
fi

# ----------------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------------
title "Summary"
echo "  Project : $PROJECT_NAME ($PROJECT_ID)"
echo "  Checks  : $((OKS + WARNINGS + ERRORS)) total"
echo "  ${GREEN}[ OK ]${RST}  : $OKS"
echo "  ${YELLOW}[WARN]${RST}  : $WARNINGS"
echo "  ${RED}[FAIL]${RST}  : $ERRORS"
if [ "$ERRORS" -eq 0 ]; then
  echo "  ${GREEN}${BOLD}Environment is READY for the VCF deployment via CloudStore.${RST}"
  exit 0
else
  echo "  ${RED}${BOLD}Environment is NOT ready: fix the failures above.${RST}"
  exit 1
fi
