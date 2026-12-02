#!/bin/bash
#
# Build the VCF on OPCP architecture document (.docx) from a template, with the
# values read on the platform (same logic as check_vcf_json_readiness.sh).
#
# Steps:
#   1. Prerequisites: jq, python3 + python-docx (for the rendering), template
#   2. JSON parameter file: valid JSON object; copied to the data dir with the
#      passwords masked (secrets never reach the data dir nor the document)
#   3. OpenStack (read-only commands):
#        - networks (all visible ones matching NETWORK_FILTER, plus the ones the
#          JSON references) and their subnets
#        - Ironic nodes, ports (MAC, PXE, switch / port from local_link_connection)
#          and port groups
#        - flavor_name and image_name
#   4. nog-cli (optional, read-only): VLAN configuration of every switch port
#      seen by Ironic (and NOG_EXTRA_PORTS):
#        nog-cli interfaces show --node <switch> '<port>' --vlan
#      plus the raw output of the NOG_COMMANDS subcommands
#   5. Consistency checks of the collected data
#   6. Rendering: the template is copied to the output document and refreshed:
#        - version date (cover page)
#        - §4.1 address plan          (table "Zone | CIDR | VLAN | Rôle")
#        - §5.3 VCF management domain (table "Réseau | VLAN | CIDR | Neutron")
#        - §3.4.3 server cabling      (table "Nœud | Rôle | ens1 ... | ens2 ...")
#        - §7 deployment parameters   (table "Paramètre | Valeur | Commentaire")
#        - §8 sizing, node counts in the summary
#        - §10.5 JSON parameter file  (management domain part, passwords masked)
#        - new annex sections: Ironic inventory, nog-cli switch data
#        - {{placeholders}} anywhere in the template: {{date}}, {{nodes_total}},
#          {{json.<field>}} (any non-password field of the JSON file)
#      The other sections (figures, TOR uplinks, services, points of attention)
#      are static text of the template: they are listed at the end for review.
#
# Usage (two hosts: collect on the OPCP controller, render on a laptop):
#   1. On the OPCP controller of the rack (bash, jq, openstack, nog-cli; no python):
#        ./build-architecture-document.sh --collect <parameters.json> [result.tar.gz]
#      steps 1-4, writes all the collected data in one result file
#      (default: ./archdoc-<host>-<date>-<time>.tar.gz)
#   2. Download the result file, then on the laptop (python3 + python-docx; no
#      platform command):
#        ./build-architecture-document.sh --render <result.tar.gz> <template.docx> [output.docx]
#      steps 5-6 (a data dir is also accepted instead of the .tar.gz)
#   Or both on the same host:
#        ./build-architecture-document.sh <parameters.json> <template.docx> [output.docx]
#
# Prerequisites: jq for every mode; openstack CLI (+ baremetal plugin) and OS_*
# credentials sourced for the collection; python3 with python-docx for the
# rendering (pip install python-docx).
#
# Environment (all optional):
#   OPENSTACK_CMD  openstack command, e.g.
#                  "kubectl -n keystone exec deploy/python-openstackclient -- openstack"
#   NOG_CMD        nog-cli command (same resolution as openstack: binary, alias, function)
#   NOG_SWITCH_MAP Ironic switch_info -> nog-cli node name, when they differ, e.g.
#                  "tor1a=opcp-mdc-tor1a-a70,tor1b=opcp-mdc-tor1b-a71"
#   NOG_EXTRA_PORTS switch ports not known by Ironic (uplinks, control plane, free
#                  ports), as <nog node>:<port>, e.g.
#                  "opcp-mdc-tor1a-a70:Ethernet9/3,opcp-mdc-tor1a-a70:Ethernet34"
#   NOG_AUTO       0 = do not query the Ironic switch ports with nog-cli (default 1)
#   NOG_COMMANDS   other nog-cli subcommands to run, separated by ';' (output in annex)
#   NETWORK_FILTER regex on network names to put in the address plan (default: all)
#   NODE_ROLES     node role overrides, e.g. "mgmt-5=Bootstrap,cs01=CloudStore"
#                  (by default the role is inferred from the node name)
#   WORK_DIR       data dir (default: ./archdoc-data-<date>-<time>; with --collect
#                  a temporary dir removed once the result file is written)
#
# The script never modifies the caller's environment nor the platform: it runs
# in its own process, only reads the OS_* variables and only runs read-only
# commands. It refuses to be sourced. The template is never modified.

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  echo "ERROR: do not source this script, run it: ./$(basename "${BASH_SOURCE[0]}")" >&2
  return 2
fi

set -u
umask 077   # the data dir holds platform inventory (MACs, switch ports)

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
PASSWORD_FIELDS=(appliance_password appliance_xapikey vcf_master_password esxi_root_password)
NOG_NAME="${NOG_NAME:-nog-cli}"
NETWORK_FILTER="${NETWORK_FILTER:-.*}"
# Ironic "list --long" outputs use display names ("Node UUID", "PXE boot enabled"):
# normalise the keys to snake_case.
NORM_KEYS='map(with_entries(.key |= (ascii_downcase | gsub("[^a-z0-9]+"; "_"))))'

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
  echo "  Mode     : $MODE"
  [ -n "$JSON_FILE" ] && echo "  JSON     : $JSON_FILE"
  [ -n "$INPUT" ]     && echo "  Input    : $INPUT"
  [ -n "$TEMPLATE" ]  && echo "  Template : $TEMPLATE"
  [ "$MODE" = all ]   && echo "  Data dir : $WORK_DIR"
  echo "  Output   : $OUTPUT"
  echo "  Checks   : $((OKS + WARNINGS + ERRORS)) total"
  echo "  ${GREEN}[ OK ]${RST}   : $OKS"
  echo "  ${YELLOW}[WARN]${RST}   : $WARNINGS"
  echo "  ${RED}[FAIL]${RST}   : $ERRORS"
  if [ "$MODE" = collect ]; then
    if [ "$ERRORS" -eq 0 ]; then
      echo "  ${GREEN}${BOLD}Platform data collected: $OUTPUT${RST}"
      echo "  Download it, then on the laptop: $(basename "$0") --render $(basename "$OUTPUT") <template.docx>"
      exit 0
    fi
    if [ -s "$OUTPUT" ]; then
      echo "  ${RED}${BOLD}Result file written but incomplete: fix the failures above and collect again.${RST}"
    else
      echo "  ${RED}${BOLD}Platform data NOT collected: fix the failures above.${RST}"
    fi
    exit 1
  fi
  if [ "$ERRORS" -eq 0 ]; then
    echo "  ${GREEN}${BOLD}Architecture document generated: $OUTPUT${RST}"
    echo "  Review the [WARN] lines and the static sections listed above before delivery."
    exit 0
  else
    echo "  ${RED}${BOLD}Architecture document NOT (fully) generated: fix the failures above.${RST}"
    exit 1
  fi
}

usage() {
  echo "Usage: $0 --collect <parameters.json> [result.tar.gz]        (on the OPCP controller)" >&2
  echo "       $0 --render <result.tar.gz|data dir> <template.docx> [output.docx]  (on a laptop)" >&2
  echo "       $0 <parameters.json> <template.docx> [output.docx]    (both on one host)" >&2
  exit 2
}

# ----------------------------------------------------------------------------
# Arguments
# ----------------------------------------------------------------------------
JSON_FILE=""; INPUT=""; TEMPLATE=""
TMP_DIRS=()
cleanup() { rm -f "${PY:-}"; [ "${#TMP_DIRS[@]}" -gt 0 ] && rm -rf "${TMP_DIRS[@]}"; }
trap cleanup EXIT
STAMP="$(date +%Y%m%d-%H%M%S)"
case "${1:-}" in
  --collect)
    MODE=collect
    shift
    [ $# -ge 1 ] && [ $# -le 2 ] || usage
    JSON_FILE="$1"
    OUTPUT="${2:-./archdoc-$(hostname -s 2>/dev/null || hostname)-$STAMP.tar.gz}"
    if [ -n "${WORK_DIR:-}" ]; then
      WORK_DIR="${WORK_DIR%/}"
    else
      tmp="$(mktemp -d "${TMPDIR:-/tmp}/build-archdoc.XXXXXX")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
      TMP_DIRS+=("$tmp")
      WORK_DIR="$tmp/archdoc-data-$STAMP"
    fi
    ;;
  --render|--render-only)
    MODE=render
    shift
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    INPUT="$1"
    WORK_DIR="$1"            # replaced by the extraction dir for a .tar.gz
    TEMPLATE="$2"
    OUTPUT="${3:-./Document-architecture-VCF-OPCP-$(date +%Y%m%d).docx}"
    ;;
  -*)
    usage
    ;;
  *)
    MODE=all
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    JSON_FILE="$1"
    WORK_DIR="${WORK_DIR:-./archdoc-data-$STAMP}"
    TEMPLATE="$2"
    OUTPUT="${3:-./Document-architecture-VCF-OPCP-$(date +%Y%m%d).docx}"
    ;;
esac

# ----------------------------------------------------------------------------
# Renderer (python3): "check <data dir>" (stdlib only) and
# "render <data dir> <template> <output>" (python-docx). It prints one
# "LEVEL|message" line per result, LEVEL in OK / WARN / FAIL / INFO.
# Not used (nor written) with --collect: the controller only runs bash commands.
# ----------------------------------------------------------------------------
PY=""
if [ "$MODE" != collect ]; then
PY="$(mktemp "${TMPDIR:-/tmp}/build-archdoc.XXXXXX.py")" || { echo "ERROR: mktemp failed" >&2; exit 2; }
cat > "$PY" <<'PYEOF'
import ast, copy, datetime, glob, json, os, re, sys, unicodedata

MASK = "********"
TODAY = datetime.date.today()
ROLE_RULES = [  # (regex on the lowercased node name, role)
    (r"cloudstore|(^|[^a-z])cs\d", "CloudStore"),
    (r"boot", "Bootstrap"),
    (r"mgmt|mgt|mng", "ESXi management"),
    (r"wld|workload", "ESXi workload"),
]
ROLE_ORDER = ["CloudStore", "ESXi management", "Bootstrap", "ESXi workload"]


def out(level, msg):
    print(f"{level}|{msg}", flush=True)


def load(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def as_obj(v):
    """Some clients return dict / list fields as their Python repr string."""
    if isinstance(v, str) and v.strip()[:1] in "{[":
        for parse in (json.loads, ast.literal_eval):
            try:
                return parse(v.strip())
            except Exception:
                pass
    return v


def as_list(v):
    v = as_obj(v)
    if v in (None, "", "None"):
        return []
    if isinstance(v, list):
        return v
    if isinstance(v, str):
        return [x.strip() for x in v.split(",") if x.strip()]
    return [v]


def nat(s):
    return [int(t) if t.isdigit() else t.lower() for t in re.split(r"(\d+)", s or "")]


def norm(s):
    s = unicodedata.normalize("NFKD", s or "").encode("ascii", "ignore").decode()
    return re.sub(r"\s+", " ", s).strip().lower()


def mac_int(mac):
    try:
        return int(re.sub(r"[^0-9a-fA-F]", "", mac or ""), 16)
    except ValueError:
        return None


def short_port(p):
    return re.sub(r"^Ethernet", "Eth", p or "")


class Data:
    def __init__(self, work):
        self.work = work
        self.params = load(self.f("params.json"), {}) or {}
        self.nets = self._by_id("networks", "id")
        self.subnets = self._by_id("subnets", "id")
        self.nodes = sorted(self._by_id("nodes", "uuid").values(),
                            key=lambda n: nat(n.get("name") or n.get("uuid")))
        self.ports = [self._port(p) for p in (load(self.f("ports.json"), []) or [])]
        self.pgs = {g.get("uuid"): g for g in (load(self.f("portgroups.json"), []) or [])}
        self.flavor = load(self.f("flavor.json"))
        self.image = load(self.f("image.json"))
        self.nog = sorted(glob.glob(self.f("nog", "*.txt")))
        self.role_override = {}
        for item in os.environ.get("NODE_ROLES", "").split(","):
            k, sep, v = item.partition("=")
            if sep and k.strip():
                self.role_override[k.strip()] = v.strip()

    def f(self, *p):
        return os.path.join(self.work, *p)

    def _by_id(self, sub, key):
        res = {}
        for path in glob.glob(self.f(sub, "*.json")):
            o = load(path)
            if isinstance(o, dict) and o.get(key):
                res[o[key]] = o
        return res

    @staticmethod
    def _port(p):
        llc = as_obj(p.get("local_link_connection")) or {}
        if not isinstance(llc, dict):
            llc = {}
        pxe = p.get("pxe_enabled", p.get("pxe_boot_enabled"))
        if isinstance(pxe, str):
            pxe = pxe.lower() == "true"
        pg = p.get("portgroup_uuid") or p.get("port_group_uuid")
        return {"uuid": p.get("uuid"), "mac": (p.get("address") or "").lower(),
                "node": p.get("node_uuid"), "pxe": bool(pxe),
                "switch": llc.get("switch_info") or llc.get("switch_id") or "",
                "port": llc.get("port_id") or "",
                "pg": None if pg in (None, "", "None") else pg}

    # --- networks -----------------------------------------------------------
    def net_by_name(self, name):
        m = [n for n in self.nets.values() if name and n.get("name") == name]
        return m[0] if len(m) == 1 else None

    def net_subnets(self, net):
        return [self.subnets[s] for s in as_list(net.get("subnets")) if s in self.subnets]

    @staticmethod
    def vlan(net):
        seg = net.get("provider:segmentation_id")
        if seg not in (None, "", "None"):
            return str(seg)
        return net.get("provider:network_type") or "—"

    @staticmethod
    def pools(sub):
        res = []
        for p in as_list(sub.get("allocation_pools")):
            p = as_obj(p)
            if isinstance(p, dict):
                res.append((p.get("start", ""), p.get("end", "")))
            else:
                a, _, b = str(p).partition("-")
                res.append((a.strip(), b.strip()))
        return res

    def subnet_desc(self, sub):
        parts = []
        if sub.get("gateway_ip") not in (None, "", "None"):
            parts.append(f"GW {sub['gateway_ip']}")
        pools = self.pools(sub)
        if pools:
            parts.append("pool " + ", ".join(f"{a}–{b}" for a, b in pools))
        dhcp = sub.get("enable_dhcp")
        parts.append("DHCP actif" if dhcp in (True, "True", "true") else "DHCP inactif")
        return " · ".join(parts)

    def role_networks(self):
        """Networks referenced by the JSON: (zone label, short label, ref, network, vlan, subnet)."""
        p = self.params
        res = []
        for zone, short, kind, ref, vlan_key, sub_key in [
            ("CLOUDSTORE (réseau client Neutron)", "CloudStore", "name", "customer_network_name", None, None),
            ("VCF-MGT (domaine mgmt)", "VCF-MGT", "name", "vcf_mgmt_network_name", "vcf_mgmt_network_vlan_id", "vcf_mgmt_subnet_name"),
            ("Overlay (domaine mgmt)", "Overlay", "id", "overlay_network_id", "overlay_vlan_id", "overlay_subnet_id"),
            ("vMotion (domaine mgmt)", "vMotion", "id", "vmotion_network_id", "vmotion_vlan_id", "vmotion_subnet_id"),
            ("vSAN (domaine mgmt)", "vSAN", "id", "vsan_network_id", "vsan_vlan_id", "vsan_subnet_id"),
            ("Réseau externe NSX T0", "Externe (NSX T0)", "id", "external_network_id", None, None),
        ]:
            refv = p.get(ref)
            net = self.net_by_name(refv) if kind == "name" else self.nets.get(refv)
            sub = None
            if net is not None:
                subs = self.net_subnets(net)
                want = p.get(sub_key) if sub_key else None
                m = [s for s in subs if want and want in (s.get("id"), s.get("name"))]
                sub = m[0] if m else (subs[0] if len(subs) == 1 else None)
            res.append({"zone": zone, "short": short, "ref": ref, "refv": refv, "net": net,
                        "vlan": p.get(vlan_key) if vlan_key else None, "sub": sub})
        return res

    # --- nodes --------------------------------------------------------------
    def role(self, node):
        name = node.get("name") or ""
        if name in self.role_override:
            return self.role_override[name]
        for pat, role in ROLE_RULES:
            if re.search(pat, name.lower()):
                return role
        return None

    def node_ports(self, node):
        ps = [p for p in self.ports if p["node"] == node.get("uuid")]
        return sorted(ps, key=lambda p: (nat(p["switch"]), nat(p["port"])))

    def switches(self):
        return sorted({p["switch"] for p in self.ports if p["switch"]}, key=nat)

    def nics(self, node):
        """(ens1, ens2): the PXE NIC and the other one. The 2 ports of a dual-port NIC
        have consecutive MACs; port groups are used when present."""
        ps = self.node_ports(node)
        pxe = [p for p in ps if p["pxe"]]
        if not pxe:
            return [], ps
        ref = pxe[0]
        if ref["pg"]:
            ens1 = [p for p in ps if p["pg"] == ref["pg"]]
        else:
            m = mac_int(ref["mac"])
            ens1 = [p for p in ps if p is ref or
                    (m is not None and mac_int(p["mac"]) is not None and abs(mac_int(p["mac"]) - m) <= 3)]
        return ens1, [p for p in ps if p not in ens1]

    def role_counts(self):
        counts = {r: 0 for r in ROLE_ORDER}
        for n in self.nodes:
            r = self.role(n)
            if r in counts:
                counts[r] += 1
        return counts


# ============================================================================
# check
# ============================================================================
def check(d):
    p = d.params
    if not p:
        out("FAIL", "params.json missing or empty in the data dir")
    for r in d.role_networks():
        if not r["refv"]:
            out("WARN", f"{r['ref']}: not set in the JSON file")
        elif r["net"] is None:
            out("FAIL", f"{r['ref']}: network '{r['refv']}' not found (or ambiguous) in the collected data")
        else:
            out("OK", f"{r['ref']}: network '{r['net'].get('name')}' (VLAN {d.vlan(r['net'])})")
            if r["vlan"] and d.vlan(r["net"]) not in (str(r["vlan"]), "—", "vlan"):
                out("WARN", f"{r['ref']}: VLAN {d.vlan(r['net'])} on the platform, JSON says {r['vlan']}")
    out("OK" if d.nets else "WARN", f"{len(d.nets)} network(s), {len(d.subnets)} subnet(s) for the address plan")

    if not d.nodes:
        out("WARN", "no Ironic node collected: cabling and sizing tables will not be updated")
    else:
        c = d.role_counts()
        out("OK", f"{len(d.nodes)} Ironic node(s): " + ", ".join(f"{v} {k}" for k, v in c.items()))
        unknown = [n.get("name") or n.get("uuid") for n in d.nodes if d.role(n) is None]
        if unknown:
            out("WARN", "role not inferred from the name for: " + ", ".join(unknown)
                + " (set NODE_ROLES=\"name=Role,...\")")
        for n in d.nodes:
            name = n.get("name") or n.get("uuid")
            ps = d.node_ports(n)
            if not ps:
                out("WARN", f"node {name}: no Ironic port")
                continue
            if not any(x["pxe"] for x in ps):
                out("WARN", f"node {name}: no PXE port, ens1 / ens2 not identified")
            for x in ps:
                if not (x["switch"] and x["port"]):
                    out("WARN", f"node {name}: port {x['mac']} has no switch / port in local_link_connection")
        sws = d.switches()
        if sws:
            out("OK", "switch(es) seen by Ironic: " + ", ".join(sws))
        else:
            out("WARN", "no switch found in the Ironic ports (local_link_connection empty)")
    out("OK" if d.flavor else "WARN", f"flavor '{p.get('flavor_name')}'" + ("" if d.flavor else " not collected"))
    out("OK" if d.image else "WARN", f"image '{p.get('image_name')}'" + ("" if d.image else " not collected"))
    out("INFO", f"{len(d.nog)} nog-cli output(s) collected")


# ============================================================================
# render
# ============================================================================
def render(d, template, output):
    try:
        import docx
        from docx.oxml.ns import qn
        from docx.table import Table
        from docx.text.paragraph import Paragraph
    except ImportError:
        out("FAIL", "python-docx not installed (pip install python-docx): document not generated")
        return

    doc = docx.Document(template)

    # --- docx helpers -------------------------------------------------------
    def set_par_text(par, text):
        runs = par.runs
        if not runs:
            par.add_run(text)
            return
        runs[0].text = text           # "\n" becomes a line break
        for r in runs[1:]:
            r._r.getparent().remove(r._r)

    def set_cell_text(cell, text):
        pars = cell.paragraphs
        for p in pars[1:]:
            p._p.getparent().remove(p._p)
        set_par_text(pars[0], text)

    def set_cell_lines(cell, lines, keep_from=None):
        """One paragraph per line (code blocks), first paragraph format kept;
        paragraphs from index keep_from on are kept as they are."""
        pars = cell.paragraphs
        proto = copy.deepcopy(pars[0]._p)
        cut = len(pars) if keep_from is None else keep_from
        tail = pars[cut:]
        for p in pars[:cut]:
            p._p.getparent().remove(p._p)
        for line in lines:
            np_ = copy.deepcopy(proto)
            if tail:
                tail[0]._p.addprevious(np_)
            else:
                cell._tc.append(np_)
            set_par_text(Paragraph(np_, cell), line)

    def rebuild_rows(table, rows, header=None):
        trs = [r._tr for r in table.rows]
        protos = [copy.deepcopy(tr) for tr in trs[1:3]] or [copy.deepcopy(trs[0])]
        if header:
            for cell, v in zip(table.rows[0].cells, header):
                set_cell_text(cell, v)
        for tr in trs[1:]:
            tr.getparent().remove(tr)
        for i, values in enumerate(rows):
            table._tbl.append(copy.deepcopy(protos[i % len(protos)]))
            for cell, v in zip(table.rows[-1].cells, values):
                set_cell_text(cell, v)

    def find_tables(*header):
        want = [norm(h) for h in header]
        for t in doc.tables:
            if t.rows and [norm(c.text) for c in t.rows[0].cells][:len(want)] == want:
                yield t

    def iter_pars(container):
        yield from container.paragraphs
        for t in container.tables:
            for row in t.rows:
                for cell in row.cells:
                    yield from iter_pars(cell)

    def all_pars():
        yield from iter_pars(doc)
        for s in doc.sections:
            for hf in (s.header, s.footer, s.first_page_header, s.first_page_footer,
                       s.even_page_header, s.even_page_footer):
                if not hf.is_linked_to_previous:
                    yield from iter_pars(hf)

    p = d.params

    # --- steps --------------------------------------------------------------
    def step_version():
        n = 0
        for t in doc.tables:
            for row in t.rows:
                for cell in row.cells:
                    if "VERSION" not in cell.text:
                        continue
                    for par in cell.paragraphs:
                        for r in par.runs:
                            new = re.sub(r"\d{2}/\d{2}/\d{4}", TODAY.strftime("%d/%m/%Y"), r.text)
                            if new != r.text:
                                r.text, n = new, n + 1
        out("OK" if n else "WARN", "cover page: version date " +
            (f"set to {TODAY:%d/%m/%Y}" if n else "not found (dd/mm/yyyy in the VERSION cell)"))

    def step_address_plan():
        tables = list(find_tables("Zone", "CIDR", "VLAN"))
        if not tables:
            return out("WARN", "§4.1 address plan: table 'Zone | CIDR | VLAN | Rôle' not found")
        keep_re = re.compile(os.environ.get("ADDRESS_PLAN_KEEP", r"OPCP MNGT"), re.I)
        roles = {r["net"]["id"]: r for r in d.role_networks() if r["net"] is not None}
        order = {r["net"]["id"]: i for i, r in enumerate(d.role_networks()) if r["net"] is not None}
        for t in tables:
            kept = [[c.text for c in row.cells] for row in t.rows[1:]
                    if keep_re.search(row.cells[0].text)]
            rows = []
            nets = sorted(d.nets.values(), key=lambda n: (order.get(n["id"], 99), nat(Data.vlan(n)), nat(n.get("name"))))
            for n in nets:
                subs = d.net_subnets(n)
                if not subs and n["id"] not in roles:
                    continue
                zone = roles[n["id"]]["zone"] if n["id"] in roles else n.get("name", "")
                if n["id"] in roles and n.get("name") and n["name"] not in zone:
                    zone += f" — {n['name']}"
                cidr = ", ".join(s.get("cidr", "") for s in subs) or "—"
                desc = " / ".join(d.subnet_desc(s) for s in subs) or "pas de subnet"
                if n["id"] in roles and roles[n["id"]]["ref"] == "vcf_mgmt_network_name" and p.get("vcf_mgmt_dhcp_ip"):
                    desc += f" · DHCP ESXi {p['vcf_mgmt_dhcp_ip']}"
                rows.append([zone, cidr, d.vlan(n), desc])
            rebuild_rows(t, kept + rows)
        out("OK", f"§4.1 address plan: {len(rows)} network(s) from Neutron"
            + (f", {len(kept)} row(s) kept from the template" if kept else ""))

    def step_mgmt_domain():
        tables = list(find_tables("Réseau", "VLAN", "CIDR", "Neutron"))
        if not tables:
            return out("WARN", "§5.3 management domain: table 'Réseau | VLAN | CIDR | Neutron' not found")
        rows = []
        for r in d.role_networks():
            if r["ref"] == "customer_network_name":
                continue
            n, s = r["net"], r["sub"]
            if n is None:
                rows.append([r["short"], str(r["vlan"] or "—"), "—", f"{r['refv'] or '—'} (introuvable)"])
                continue
            cidr = s.get("cidr", "—") if s else "—"
            if s and r["ref"] == "vcf_mgmt_network_name":
                pools = Data.pools(s)
                if pools:
                    cidr += " — pool " + ", ".join(f"{a}–{b}" for a, b in pools)
                if p.get("vcf_mgmt_dhcp_ip"):
                    cidr += f" — DHCP {p['vcf_mgmt_dhcp_ip']}"
            neutron = f"réseau {n.get('name')}" + (f", subnet {s.get('name')}" if s else "")
            rows.append([r["short"], d.vlan(n), cidr, neutron])
        # The first matching table is §5.3; §5.4 (workload) has the same header
        # but its networks are not in the management JSON file: left unchanged.
        rebuild_rows(tables[0], rows)
        out("OK", f"§5.3 management domain: {len(rows)} network(s)")
        if len(tables) > 1:
            out("WARN", "§5.4 workload domain: not in the management JSON file, table left unchanged")

    def step_cabling():
        tables = list(find_tables("Nœud", "Rôle"))
        if not tables:
            return out("WARN", "§3.4.3 cabling: table 'Nœud | Rôle | ...' not found")
        nodes = [n for n in d.nodes if d.node_ports(n)]
        if not nodes:
            return out("WARN", "§3.4.3 cabling: no Ironic node with ports, table left unchanged")
        sws = d.switches()

        def by_switch(ports, mark_pxe=False):
            cols = []
            for sw in sws:
                cols.append(", ".join(short_port(x["port"]) + (" (PXE)" if mark_pxe and x["pxe"] else "")
                                      for x in ports if x["switch"] == sw) or "—")
            return " / ".join(cols)

        rows = []
        for n in nodes:
            ens1, ens2 = d.nics(n)
            role = d.role(n) or n.get("resource_class") or "—"
            if ens1:
                rows.append([n.get("name") or n["uuid"], role, by_switch(ens1), by_switch(ens2) or "—"])
            else:
                rows.append([n.get("name") or n["uuid"], role, by_switch(d.node_ports(n), True), "PXE non identifié"])
        sw = " / ".join(sws) or "switch"
        rebuild_rows(tables[0], rows, header=["Nœud", "Rôle", f"ens1 (PXE)\n{sw}", f"ens2\n{sw}"])
        out("OK", f"§3.4.3 cabling: {len(rows)} node(s), switches {sw}")

    def step_parameters():
        tables = list(find_tables("Paramètre", "Valeur"))
        if not tables:
            return out("WARN", "§7 parameters: table 'Paramètre | Valeur | Commentaire' not found")
        mapping = {"image esxi (glance)": "image_name", "flavor": "flavor_name",
                   "vcf_deployer": "vcf_deployer_url", "vcf_subdomain": "vcf_subdomain",
                   "ntp vcf": "ntp_server", "clusterissuer keycloak": "keycloak_clusterissuer",
                   "esxi_setup_script": "esxi_setup_script"}
        n = 0
        for row in tables[0].rows[1:]:
            key = mapping.get(norm(row.cells[0].text))
            if not key or len(row.cells) < 2:
                continue
            v = p.get(key)
            set_cell_text(row.cells[1], "Non renseigné" if v in (None, "") else str(v))
            n += 1
            if key == "flavor_name" and d.flavor and len(row.cells) > 2:
                fl = d.flavor
                props = as_obj(fl.get("properties")) or {}
                if isinstance(props, str):
                    props = dict(re.findall(r"([\w:]+)='([^']*)'", props))
                parts = [f"{fl.get('ram')} Mo RAM", f"{fl.get('disk')} Go disque", f"{fl.get('vcpus')} vCPU"]
                if props.get("architecture") == "bare_metal":
                    parts.append("bare metal")
                parts += [f"trait {k.split(':', 1)[1]} requis" for k, v in props.items()
                          if k.startswith("trait:") and v == "required"]
                set_cell_text(row.cells[2], " · ".join(parts) + " (voir annexe)")
        out("OK" if n else "WARN", f"§7 parameters: {n} value(s) updated from the JSON file")

    def step_sizing():
        c = d.role_counts()
        total = sum(c.values())
        if not total:
            return out("WARN", "§8 sizing: no node role inferred, counts left unchanged")
        cs, m, b, w = (c[r] for r in ROLE_ORDER)
        keys = [("cloudstore", "CloudStore"), ("bootstrap", "Bootstrap"),
                ("workload", "ESXi workload"), ("management", "ESXi management")]
        for t in find_tables("Rôle", "Nombre"):
            for row in t.rows[1:]:
                label = norm(row.cells[0].text)
                for k, role in keys:
                    if k in label:
                        cell = row.cells[1]
                        old = cell.text.strip()   # keep the suffix, e.g. "4 ESXi"
                        set_cell_text(cell, re.sub(r"^\d+", str(c[role]), old)
                                      if re.match(r"\d", old) else str(c[role]))
                        break
        for par in iter_pars(doc):
            txt = par.text
            if re.search(r"Total\s*:\s*[\d\s+]+=\s*\d+", txt):
                set_par_text(par, re.sub(r"Total\s*:\s*[\d\s+]+=\s*\d+",
                                         f"Total : {cs} + {m} + {b} + {w} = {total}", txt))
            elif norm(txt).startswith("noeuds bare metal"):
                set_par_text(par, f"nœuds bare metal : {cs} CloudStore, {m} ESXi management, "
                                  f"{b} bootstrap, {w} ESXi workload")
                prev = par._p.getprevious()
                if prev is not None and prev.tag == qn("w:p"):
                    pp = Paragraph(prev, par._parent)
                    if pp.text.strip().isdigit():
                        set_par_text(pp, str(total))
        out("OK", f"§8 sizing: {cs} CloudStore + {m} management + {b} bootstrap + {w} workload = {total}")

    def step_json_annex():
        for t in doc.tables:
            if len(t.rows) == 1 and len(t.columns) == 1 and '"vcf_mgmt_network_name"' in t.cell(0, 0).text:
                cell = t.cell(0, 0)
                pars = cell.paragraphs
                idx = next((i for i, x in enumerate(pars) if norm(x.text).replace(" ", "").startswith("#workload")), None)
                lines = ["# MANAGEMENT DOMAIN"] + json.dumps(p, indent=1, ensure_ascii=False).splitlines()
                if idx is not None:
                    lines.append("")
                set_cell_lines(cell, lines, keep_from=idx)
                return out("OK", "§10.5 JSON file: management domain part replaced (passwords masked)")
        out("WARN", "§10.5 JSON file: code block with the JSON parameters not found")

    def code_proto():
        for t in doc.tables:
            if len(t.rows) == 1 and len(t.columns) == 1 and "openstack " in t.cell(0, 0).text:
                return t._tbl
        return None

    def upsert_code_section(title_, lines):
        proto = code_proto()
        tbl = None
        for par in doc.paragraphs:
            if par.text.strip() == title_:
                nxt = par._p.getnext()
                if nxt is not None and nxt.tag == qn("w:tbl"):
                    tbl = nxt
                elif proto is not None:
                    tbl = copy.deepcopy(proto)
                    par._p.addnext(tbl)
                break
        else:
            h = doc.add_paragraph(title_)
            try:
                h.style = doc.styles["Heading 2"]
            except KeyError:
                pass
            doc.add_paragraph("")
            if proto is not None:
                tbl = copy.deepcopy(proto)
                h._p.addnext(tbl)
        if tbl is None:   # no code block style in the template: plain paragraphs
            for line in lines:
                doc.add_paragraph(line)
            return
        set_cell_lines(Table(tbl, doc._body).cell(0, 0), lines)

    def columns(rows):
        w = [max(len(str(r[i])) for r in rows) for i in range(len(rows[0]))]
        return ["  ".join(str(v).ljust(w[i]) for i, v in enumerate(r)).rstrip() for r in rows]

    def step_inventory():
        if not d.nodes:
            return out("WARN", "annex: no Ironic node, inventory not added")
        rows = [["Nœud", "Rôle", "État", "Classe", "MAC", "Switch", "Port", "PXE", "Port group"]]
        for n in d.nodes:
            ps = d.node_ports(n) or [None]
            for x in ps:
                pg = d.pgs.get(x["pg"], {}).get("name") or (x["pg"] or "")[:8] if x else ""
                rows.append([n.get("name") or n["uuid"], d.role(n) or n.get("resource_class") or "—",
                             n.get("provision_state") or "", n.get("resource_class") or "",
                             x["mac"] if x else "—", x["switch"] if x else "", x["port"] if x else "",
                             ("oui" if x["pxe"] else "") if x else "", pg or ""])
        upsert_code_section("10.6 Inventaire Ironic (nœuds et ports switch)",
                            [f"# collecté le {TODAY:%d/%m/%Y} : openstack baremetal node / port list"] + columns(rows))
        out("OK", f"annex 10.6: Ironic inventory ({len(d.nodes)} node(s), {len(d.ports)} port(s))")

    def step_nog():
        if not d.nog:
            return out("INFO", "annex: no nog-cli output, section 10.7 not added")
        lines = []
        for path in d.nog:
            with open(path, encoding="utf-8", errors="replace") as f:
                content = f.read().splitlines()
            if len(content) > 400:
                content = content[:400] + [f"... ({len(content) - 400} lignes tronquées)"]
            lines += content + [""]
        upsert_code_section("10.7 Données switch (nog-cli)", lines[:-1])
        out("OK", f"annex 10.7: {len(d.nog)} nog-cli output(s)")

    def step_placeholders():
        values = {"date": TODAY.strftime("%d/%m/%Y"), "nodes_total": str(len(d.nodes)),
                  "switches": ", ".join(d.switches())}
        values.update({f"json.{k}": str(v) for k, v in p.items() if v != MASK})
        pat = re.compile(r"\{\{\s*([\w.\-]+)\s*\}\}")
        n, unknown = 0, set()
        for par in all_pars():
            txt = par.text
            if "{{" not in txt:
                continue
            new = pat.sub(lambda m: values[m.group(1)] if m.group(1) in values
                          else (unknown.add(m.group(1)) or m.group(0)), txt)
            if new != txt:
                set_par_text(par, new)
                n += 1
        if n:
            out("OK", f"{n} paragraph(s) with {{{{placeholders}}}} filled")
        if unknown:
            out("WARN", "unknown placeholder(s): " + ", ".join(sorted(unknown)))

    for fn in (step_version, step_address_plan, step_mgmt_domain, step_cabling, step_parameters,
               step_sizing, step_json_annex, step_inventory, step_nog, step_placeholders):
        try:
            fn()
        except Exception as e:  # one broken table must not prevent the others
            out("FAIL", f"{fn.__name__[5:]}: {type(e).__name__}: {e}")
    doc.save(output)
    out("OK", f"document written: {output}")
    out("INFO", "static sections, review manually: sommaire, figures 1-2, §1-2, §3.1-3.4.2 "
                "(control plane, TOR uplinks, port modes), §5.1-5.2, §5.4, §6 services, §9 points d'attention")


if __name__ == "__main__":
    mode, work = sys.argv[1], sys.argv[2]
    data = Data(work)
    if mode == "check":
        check(data)
    else:
        render(data, sys.argv[3], sys.argv[4])
PYEOF
fi

# run_py <args...>: run the renderer and turn its "LEVEL|message" lines into ok/warn/ko
run_py() {
  local line lvl msg
  while IFS= read -r line; do
    lvl="${line%%|*}"; msg="${line#*|}"
    case "$lvl" in
      OK) ok "$msg" ;; WARN) warn "$msg" ;; FAIL) ko "$msg" ;; INFO) info "$msg" ;;
      *) echo "         $line" ;;
    esac
  done < <(python3 "$PY" "$@" 2>&1)
}

# ----------------------------------------------------------------------------
# 1. Prerequisites
# ----------------------------------------------------------------------------
title "Prerequisites"
command -v jq >/dev/null 2>&1 || { echo "ERROR: 'jq' not found in PATH" >&2; exit 2; }
ok "jq found"
CAN_RENDER=1
if [ "$MODE" = collect ]; then
  command -v tar >/dev/null 2>&1 || { echo "ERROR: 'tar' not found in PATH" >&2; exit 2; }
  ok "tar found (collect mode: no python needed on this host)"
else
  if ! command -v python3 >/dev/null 2>&1; then
    CAN_RENDER=0
    ko "python3 not found: document cannot be generated on this host"
  elif ! python3 -c 'import docx' >/dev/null 2>&1; then
    CAN_RENDER=0
    ko "python-docx not installed (pip install python-docx): document cannot be generated on this host"
  else
    ok "python3 and python-docx found"
  fi
  if [ "$MODE" = render ] && [ "$CAN_RENDER" -eq 0 ]; then
    summary_and_exit
  fi
  if [ ! -r "$TEMPLATE" ]; then
    ko "template '$TEMPLATE' not found or not readable"
    summary_and_exit
  elif ! head -c 2 "$TEMPLATE" | grep -q '^PK'; then
    ko "template '$TEMPLATE' is not a .docx file"
    summary_and_exit
  fi
  ok "template '$TEMPLATE' found"
  if [ "$(readlink -f "$OUTPUT")" = "$(readlink -f "$TEMPLATE")" ]; then
    ko "output '$OUTPUT' is the template itself: choose another output file"
    summary_and_exit
  fi
fi
[ -e "$OUTPUT" ] && warn "output '$OUTPUT' already exists, it will be overwritten"

if [ "$MODE" = render ]; then
  # ------------------------------------------------------------------------
  # Result file of --collect (.tar.gz) or data dir
  # ------------------------------------------------------------------------
  title "Collected data file"
  if [ -f "$INPUT" ]; then
    if ! listing="$(tar -tzf "$INPUT" 2>/dev/null)"; then
      ko "'$INPUT' is not a .tar.gz result file of --collect"
      summary_and_exit
    fi
    if printf '%s\n' "$listing" | grep -qE '(^/|(^|/)\.\.(/|$))'; then
      ko "'$INPUT' contains absolute or '..' paths: refused"
      summary_and_exit
    fi
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/build-archdoc.XXXXXX")" || { ko "mktemp failed"; summary_and_exit; }
    TMP_DIRS+=("$tmp")
    if ! tar -xzf "$INPUT" -C "$tmp" --no-same-owner 2>/dev/null; then
      ko "cannot extract '$INPUT'"
      summary_and_exit
    fi
    WORK_DIR="$(dirname "$(find "$tmp" -maxdepth 2 -name params.json | head -n1)")"
  fi
  if [ ! -r "$WORK_DIR/params.json" ]; then
    ko "'$INPUT' is not a result file / data dir of this script (no params.json)"
    summary_and_exit
  fi
  ok "collected data found in '$INPUT' (no platform command in render mode)"
  if [ -r "$WORK_DIR/manifest.txt" ]; then
    sed 's/^/  [INFO] /' "$WORK_DIR/manifest.txt"
  fi
else
  # --------------------------------------------------------------------------
  # 2. JSON parameter file
  # --------------------------------------------------------------------------
  title "JSON parameter file"
  if [ ! -r "$JSON_FILE" ]; then
    ko "file '$JSON_FILE' not found or not readable"
    summary_and_exit
  fi
  if ! jq -e 'type == "object"' "$JSON_FILE" >/dev/null 2>&1; then
    ko "file '$JSON_FILE' is not a valid JSON object (run check_vcf_json_readiness.sh)"
    summary_and_exit
  fi
  ok "file '$JSON_FILE' is a valid JSON object"
  if ! mkdir -p "$WORK_DIR"/{networks,subnets,nodes,nog}; then
    ko "cannot create data dir '$WORK_DIR'"
    summary_and_exit
  fi
  # passwords masked: the secrets never reach the data dir nor the document
  jq --args 'with_entries(.key as $k
               | if ($ARGS.positional | index($k)) != null then .value = "********" else . end)' \
     "${PASSWORD_FIELDS[@]}" < "$JSON_FILE" > "$WORK_DIR/params.json"
  ok "parameters copied to '$WORK_DIR/params.json' (passwords masked)"

  # get <field> -> value as a string ("" if absent or null)
  get() { jq -r --arg k "$1" 'if .[$k] == null then "" else .[$k] | tostring end' "$JSON_FILE"; }

  # ------------------------------------------------------------------------
  # CLI resolution: binary in PATH, or (e.g. on OPCP hosts) an alias / function
  # of the interactive shell wrapping "kubectl exec ... -- <cli>".
  # ------------------------------------------------------------------------
  OS_CMD=()
  NOG_CMD_ARR=()

  # Drop TTY/stdin flags of a kubectl exec wrapper: a TTY merges stderr into the
  # JSON output (and adds CRs), and -i would swallow the stdin of the script.
  # strip_kubectl_tty <array variable name>
  strip_kubectl_tty() {
    local -n _cmd="$1"
    local w out=() in_exec=0
    for w in "${_cmd[@]}"; do
      [ "$w" = "exec" ] && in_exec=1
      [ "$w" = "--" ] && in_exec=0
      if [ "$in_exec" -eq 1 ]; then
        case "$w" in -i|-t|-it|-ti|--stdin|--tty|--stdin=true|--tty=true) continue ;; esac
      fi
      out+=("$w")
    done
    _cmd=("${out[@]}")
  }

  # resolve_cli <cli name> <override command> <array variable name>
  resolve_cli() {
    local _name="$1" _override="$2" def val
    local -n _arr="$3"
    _arr=()
    if [ -n "$_override" ]; then
      eval "_arr=($_override)"
    elif type -P "$_name" >/dev/null 2>&1; then
      _arr=("$_name")
      return 0
    else
      def="$(bash -ic "alias $_name" 2>/dev/null </dev/null | grep -m1 "^alias $_name=")"
      if [ -n "$def" ]; then
        eval "val=${def#alias "$_name"=}"   # unquote the alias value
        eval "_arr=($val)"
      else
        # Keep only the function body (rc files may print banners on stdout).
        def="$(bash -ic "declare -f $_name" 2>/dev/null </dev/null | sed -n "/^$_name ()/,\$p")"
        if [ -n "$def" ] && eval "$def" 2>/dev/null; then
          info "using '$_name' shell function from the interactive shell"
          _arr=("$_name")
          return 0
        fi
        return 1
      fi
    fi
    [ "${#_arr[@]}" -gt 0 ] || return 1
    strip_kubectl_tty "$3"
    info "using $_name command: ${_arr[*]}"
  }
  ostk()    { "${OS_CMD[@]}" "$@"; }
  nog_cli() { "${NOG_CMD_ARR[@]}" "$@"; }

  # os_json <output file> <openstack args...>: run with -f json, keep valid JSON only
  os_json() {
    local f="$1" data
    shift
    data="$(ostk "$@" -f json 2>/dev/null </dev/null)" || return 1
    printf '%s\n' "$data" | jq -e . >/dev/null 2>&1 || return 1
    printf '%s\n' "$data" > "$f"
  }

  # --------------------------------------------------------------------------
  # 3. OpenStack data
  # --------------------------------------------------------------------------
  title "OpenStack data"
  if ! resolve_cli openstack "${OPENSTACK_CMD:-}" OS_CMD; then
    ko "'openstack' not found (set OPENSTACK_CMD), no platform data collected"
    summary_and_exit
  fi
  if ! ostk token issue -f value -c id >/dev/null 2>&1 </dev/null; then
    ko "cannot authenticate to OpenStack (source your openrc file), no platform data collected"
    summary_and_exit
  fi
  ok "authenticated to OpenStack"

  # --- networks and subnets
  echo "  -- networks / subnets"
  if os_json "$WORK_DIR/network-list.json" network list; then
    mapfile -t net_ids < <(jq -r --arg re "$NETWORK_FILTER" \
      '.[] | select((.Name // "") | test($re)) | .ID' "$WORK_DIR/network-list.json")
    # the networks referenced by the JSON file are always collected
    for f in external_network_id overlay_network_id vmotion_network_id vsan_network_id; do
      v="$(get "$f")"; [ -n "$v" ] && net_ids+=("$v")
    done
    for f in customer_network_name vcf_mgmt_network_name; do
      v="$(get "$f")"; [ -z "$v" ] && continue
      while IFS= read -r id; do net_ids+=("$id"); done \
        < <(jq -r --arg n "$v" '.[] | select(.Name == $n) | .ID' "$WORK_DIR/network-list.json")
    done
    mapfile -t net_ids < <(printf '%s\n' "${net_ids[@]}" | grep . | sort -u)
    nn=0; ns=0
    for id in "${net_ids[@]}"; do
      if os_json "$WORK_DIR/networks/$id.json" network show "$id"; then
        nn=$((nn + 1))
      else
        warn "network $id: 'network show' failed"
        continue
      fi
      while IFS= read -r sid; do
        [ -z "$sid" ] && continue
        if os_json "$WORK_DIR/subnets/$sid.json" subnet show "$sid"; then
          ns=$((ns + 1))
        else
          warn "subnet $sid of network $id: 'subnet show' failed"
        fi
      done < <(jq -r '.subnets | if type == "array" then .[] elif type == "string" then split(",")[]
                      else empty end | gsub("\\s"; "")' "$WORK_DIR/networks/$id.json")
    done
    ok "$nn network(s) and $ns subnet(s) collected (filter '$NETWORK_FILTER')"
  else
    ko "'openstack network list' failed"
  fi

  # --- Ironic nodes, ports, port groups
  echo "  -- Ironic nodes / ports"
  if os_json "$WORK_DIR/node-list.json" baremetal node list; then
    nb=0
    while IFS= read -r uuid; do
      [ -z "$uuid" ] && continue
      if os_json "$WORK_DIR/nodes/$uuid.json" baremetal node show "$uuid"; then
        nb=$((nb + 1))
      else
        warn "node $uuid: 'baremetal node show' failed"
      fi
    done < <(jq -r '.[] | .UUID // .uuid' "$WORK_DIR/node-list.json")
    ok "$nb Ironic node(s) collected"
  else
    ko "'openstack baremetal node list' failed (baremetal plugin missing or admin rights needed)"
  fi
  if os_json "$WORK_DIR/ports.raw.json" baremetal port list --long; then
    jq "$NORM_KEYS" "$WORK_DIR/ports.raw.json" > "$WORK_DIR/ports.json"
    ok "$(jq length "$WORK_DIR/ports.json") Ironic port(s) collected"
  else
    ko "'openstack baremetal port list --long' failed: no cabling information"
  fi
  if os_json "$WORK_DIR/portgroups.raw.json" baremetal port group list --long; then
    jq "$NORM_KEYS" "$WORK_DIR/portgroups.raw.json" > "$WORK_DIR/portgroups.json"
    ok "$(jq length "$WORK_DIR/portgroups.json") Ironic port group(s) collected"
  else
    warn "'openstack baremetal port group list --long' failed: port groups ignored"
  fi

  # --- flavor / image
  echo "  -- flavor / image"
  flavor="$(get flavor_name)"
  if [ -n "$flavor" ] && os_json "$WORK_DIR/flavor.json" flavor show "$flavor"; then
    ok "flavor '$flavor' collected"
  else
    warn "flavor '$flavor' not found: flavor details not updated"
  fi
  image="$(get image_name)"
  if [ -n "$image" ] && os_json "$WORK_DIR/image.json" image show "$image"; then
    ok "image '$image' collected"
  else
    warn "image '$image' not found"
  fi

  # --------------------------------------------------------------------------
  # 4. nog-cli (optional)
  # --------------------------------------------------------------------------
  title "Switch data (nog-cli, optional)"
  if ! resolve_cli "$NOG_NAME" "${NOG_CMD:-}" NOG_CMD_ARR; then
    info "'$NOG_NAME' not found (set NOG_CMD): switch data taken from Ironic only"
  elif [ "${NOG_AUTO:-1}" = "0" ] && [ -z "${NOG_COMMANDS:-}" ]; then
    info "NOG_AUTO=0 and NOG_COMMANDS empty: no switch data collected with $NOG_NAME"
  else
    # 1) VLAN configuration of every switch port seen by Ironic (+ NOG_EXTRA_PORTS):
    #    nog-cli interfaces show --node <switch> '<port>' --vlan
    declare -A sw_map=()
    IFS=',' read -ra pairs <<< "${NOG_SWITCH_MAP:-}"
    for pr in "${pairs[@]}"; do
      [[ "$pr" == *=* ]] && sw_map["${pr%%=*}"]="${pr#*=}"
    done
    iface_list="$(
      if [ -r "$WORK_DIR/ports.json" ]; then
        jq -r '.[] | .local_link_connection
               | (if type == "string" then (try fromjson catch {}) else . end) // {}
               | select(type == "object")
               | [(.switch_info // .switch_id // ""), (.port_id // "")] | @tsv' "$WORK_DIR/ports.json"
      fi
      IFS=',' read -ra extra <<< "${NOG_EXTRA_PORTS:-}"
      for e in "${extra[@]}"; do
        [[ "$e" == *:* ]] && printf '%s\t%s\n' "${e%%:*}" "${e#*:}"
      done
    )"
    [ "${NOG_AUTO:-1}" = "0" ] && iface_list=""
    # Ironic switch names -> nog-cli node names, then sort by switch and port
    iface_list="$(printf '%s\n' "$iface_list" | while IFS=$'\t' read -r sw port; do
                    [ -n "$sw" ] && [ -n "$port" ] && printf '%s\t%s\n' "${sw_map[$sw]:-$sw}" "$port"
                  done)"
    declare -A sw_ok=() sw_ko=()
    i=0; nok=0; nko=0
    while IFS=$'\t' read -r sw port; do
      [ -z "$sw" ] || [ -z "$port" ] && continue
      # a switch failing on its first 2 ports is unknown to nog-cli: skip its other ports
      if [ "${sw_ko[$sw]:-0}" -ge 2 ] && [ "${sw_ok[$sw]:-0}" -eq 0 ]; then
        sw_ko[$sw]=$((sw_ko[$sw] + 1))
        continue
      fi
      i=$((i + 1))
      f="$WORK_DIR/nog/$(printf '%03d' "$i")-${sw//[^A-Za-z0-9._-]/_}-${port//[^A-Za-z0-9._-]/_}.txt"
      if res="$(nog_cli interfaces show --node "$sw" "$port" --vlan 2>&1 </dev/null)"; then
        { echo "\$ $NOG_NAME interfaces show --node $sw '$port' --vlan"
          printf '%s\n' "$res" | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r$//'; } > "$f"
        nok=$((nok + 1)); sw_ok[$sw]=$((${sw_ok[$sw]:-0} + 1))
      else
        nko=$((nko + 1)); sw_ko[$sw]=$((${sw_ko[$sw]:-0} + 1))
        warn "$NOG_NAME interfaces show --node $sw '$port' --vlan failed: $(printf '%s' "$res" | head -n1)"
      fi
    done < <(printf '%s\n' "$iface_list" | grep . | sort -u -t$'\t' -k1,1 -k2,2V)
    for sw in "${!sw_ko[@]}"; do
      if [ "${sw_ok[$sw]:-0}" -eq 0 ] && [ "${sw_ko[$sw]}" -gt 2 ]; then
        warn "switch '$sw': $((sw_ko[$sw] - 2)) other port(s) skipped after 2 failures"
      fi
    done
    if [ "$i" -eq 0 ]; then
      warn "no switch port from Ironic nor NOG_EXTRA_PORTS: no interface collected with $NOG_NAME"
    elif [ "$nok" -gt 0 ]; then
      ok "$NOG_NAME: VLAN configuration of $nok switch port(s) collected"
    fi
    [ "$nko" -gt 0 ] && [ -z "${NOG_SWITCH_MAP:-}" ] && \
      info "if Ironic switch names differ from nog-cli node names, set NOG_SWITCH_MAP=\"tor1a=opcp-mdc-tor1a-a70,...\""

    # 2) free-form read-only subcommands (NOG_COMMANDS)
    IFS=';' read -ra nog_cmds <<< "${NOG_COMMANDS:-}"
    for c in "${nog_cmds[@]}"; do
      c="$(echo "$c" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
      [ -z "$c" ] && continue
      i=$((i + 1))
      eval "nog_args=($c)"
      f="$WORK_DIR/nog/$(printf '%03d' "$i")-cmd.txt"
      if res="$(nog_cli "${nog_args[@]}" 2>&1 </dev/null)"; then
        { echo "\$ $NOG_NAME $c"; printf '%s\n' "$res" | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g; s/\r$//'; } > "$f"
        ok "$NOG_NAME $c: $(wc -l < "$f") line(s) collected"
      else
        ko "$NOG_NAME $c failed: $(printf '%s' "$res" | head -n1)"
      fi
    done
  fi
fi

# ----------------------------------------------------------------------------
# Collect mode: one result file with all the collected data, no python
# ----------------------------------------------------------------------------
if [ "$MODE" = collect ]; then
  title "Result file"
  cnt() { find "$WORK_DIR/$1" -maxdepth 1 -name "$2" 2>/dev/null | wc -l; }
  {
    echo "collected_at: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "collected_on: $(hostname 2>/dev/null)"
    echo "json_file: $(basename "$JSON_FILE")"
    echo "openstack_cmd: ${OS_CMD[*]:-}"
    echo "nog_cmd: ${NOG_CMD_ARR[*]:-}"
    echo "networks: $(cnt networks '*.json'), subnets: $(cnt subnets '*.json'), nodes: $(cnt nodes '*.json'),"\
         "ports: $(jq length "$WORK_DIR/ports.json" 2>/dev/null || echo 0), nog-cli outputs: $(cnt nog '*.txt')"
  } > "$WORK_DIR/manifest.txt"
  if tar -czf "$OUTPUT" -C "$(dirname "$WORK_DIR")" "$(basename "$WORK_DIR")" 2>/dev/null; then
    ok "result file written: $OUTPUT ($(du -h "$OUTPUT" | cut -f1); passwords masked, no secret inside)"
  else
    ko "cannot write result file '$OUTPUT'"
  fi
  summary_and_exit
fi

# ----------------------------------------------------------------------------
# 5. Consistency of the collected data
# ----------------------------------------------------------------------------
title "Collected data"
run_py check "$WORK_DIR"

# ----------------------------------------------------------------------------
# 6. Document
# ----------------------------------------------------------------------------
title "Document"
if [ "$CAN_RENDER" -eq 0 ]; then
  ko "document not generated (python3 / python-docx missing). Data kept in '$WORK_DIR'; on a host with python-docx run:"
  echo "         $0 --render $WORK_DIR <template.docx> [output.docx]"
  echo "         (next time: '$0 --collect' here, '$0 --render' on the laptop)"
  summary_and_exit
fi
run_py render "$WORK_DIR" "$TEMPLATE" "$OUTPUT"

summary_and_exit
