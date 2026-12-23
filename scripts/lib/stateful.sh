# shellcheck shell=bash
# lib/stateful.sh — sourced by ci/deploy-env.sh and k8s-env.sh: the guard that stops an upgrade before it would
# replace the database. Kubernetes leaves the data of a renamed or removed StatefulSet or PersistentVolumeClaim in
# the old volume and starts an empty one. Needs yq (pinned) and jq. It sees one release: another release name is a
# new install, with nothing to compare.
#
# stateful::allow_ok: true when ALLOW_STATEFUL_REMOVAL is empty or one object name, or several separated by
#   commas (never a pattern); else prints why (not the value) and returns 1.
# stateful::check OLD NEW NAMESPACE RELEASE (OLD, NEW: manifest files; NAMESPACE: of an object that names none):
#   1, with the reason on stderr, when NEW lacks a StatefulSet or PersistentVolumeClaim of OLD (by kind, namespace
#   and name) or a claim template of a StatefulSet, unless ALLOW_STATEFUL_REMOVAL names the object; 1 too for a
#   name there that matches nothing lost, and for a manifest it cannot read or that holds a List. Only kinds and
#   names are printed: a manifest can hold Secrets.
# It prints with log_err and log_info of lib/common.sh; a CI script sets STATEFUL_ANNOTATE=1 after sourcing, for
# workflow annotations and plain lines instead.
STATEFUL_ANNOTATE=""
stateful::error() {
  if [[ -n "${STATEFUL_ANNOTATE}" ]]; then echo "::error::$*" >&2; else log_err "$*"; fi
}
stateful::note() {
  if [[ -n "${STATEFUL_ANNOTATE}" ]]; then echo "$*"; else log_info "$*"; fi
}

stateful::allow_ok() {
  local name='[a-z0-9]([-a-z0-9.]*[a-z0-9])?'
  [[ -z "${ALLOW_STATEFUL_REMOVAL:-}" || "${ALLOW_STATEFUL_REMOVAL}" =~ ^${name}(,${name})*$ ]] || {
    stateful::error "ALLOW_STATEFUL_REMOVAL must be one object name, or several separated by commas (no spaces, no patterns)"
    return 1
  }
}

# stateful::objects WHICH FILE NAMESPACE RELEASE: one JSON line per StatefulSet and PersistentVolumeClaim, a
# StatefulSet with the names of its claim templates. A List is refused, as lib/manifest.sh does: its items are not
# documents of their own. yq's messages are dropped: they can quote the manifest.
stateful::objects() {
  local list
  list="$(yq -N 'select(.kind == "*List") | .kind' "$2" 2>/dev/null)" || {
    stateful::error "cannot read the $1 manifest of $4 (yq); nothing deployed"; return 1
  }
  [[ -z "${list}" ]] || {
    list="${list%%$'\n'*}"
    [[ "${list}" =~ ^[A-Za-z0-9]+$ ]] || list=List
    stateful::error "the $1 manifest of $4 holds a ${list}, whose items are not top-level documents; nothing deployed"
    return 1
  }
  NS="$3" yq -o=json -I=0 'select(.kind == "StatefulSet" or .kind == "PersistentVolumeClaim") |
    {"kind": .kind, "ns": (.metadata.namespace // strenv(NS)), "name": .metadata.name,
     "claims": [.spec.volumeClaimTemplates[].metadata.name]}' "$2" 2>/dev/null || {
    stateful::error "cannot read the $1 manifest of $4 (yq); nothing deployed"; return 1
  }
}

stateful::check() {
  local old new report line
  old="$(stateful::objects old "$1" "$3" "$4")" || return 1
  new="$(stateful::objects new "$2" "$3" "$4")" || return 1
  report="$(jq -n --slurpfile old <(printf '%s' "${old}") --slurpfile new <(printf '%s' "${new}") \
    --arg allow "${ALLOW_STATEFUL_REMOVAL:-}" '
    ($allow | split(",")) as $allowed
    | [ $old[] as $o
        | [ $new[] | select(.kind == $o.kind and .ns == $o.ns and .name == $o.name) ] as $n
        | (if $n == [] then [] else $o.claims - $n[0].claims end) as $claims
        | select($n == [] or $claims != [])
        | { name: $o.name,
            what: "\($o.kind) \($o.name) (namespace \($o.ns))",
            how: (if $n == [] then "the new manifest no longer has it. \($o.kind)s of the new manifest: " +
                    ([ $new[] | select(.kind == $o.kind) | .name ] | if . == [] then "none" else join(", ") end)
                  else "the new manifest no longer has its claim template \($claims | join(", ")). Its claim templates now: " +
                    ($n[0].claims | if . == [] then "none" else join(", ") end) end) } ] as $lost
    | { notes: [ $lost[] | select(.name | IN($allowed[])) | "allowed by ALLOW_STATEFUL_REMOVAL: \(.what) is removed" ],
        errors: ([ $lost[] | select(.name | IN($allowed[]) | not)
                   | "this deploy would lose \(.what): \(.how). Its data would be left behind in the old volume and an empty one started" ]
                 + [ ($allowed - [ $lost[].name ])[]
                   | "ALLOW_STATEFUL_REMOVAL names \(.), which this deploy does not remove" ]) }')" || return 1
  while IFS= read -r line; do stateful::note "${line}"; done < <(jq -r '.notes[]' <<<"${report}")
  [[ "$(jq '.errors | length' <<<"${report}")" != 0 ]] || return 0
  while IFS= read -r line; do stateful::error "${line}; nothing deployed"; done < <(jq -r '.errors[]' <<<"${report}")
  echo "To keep the old names, set fullnameOverride (object names) and nameOverride (selector labels) to the old ones in the values; to remove an object on purpose, set ALLOW_STATEFUL_REMOVAL to its exact name for this one deploy (wiki/operations-runbook.md#a-deploy-stops-before-it-would-lose-data)" >&2
  return 1
}
