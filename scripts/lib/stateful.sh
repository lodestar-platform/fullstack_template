# shellcheck shell=bash
# lib/stateful.sh — sourced by ci/deploy-env.sh and k8s-env.sh: the guard that stops an upgrade before it would
# replace the database. Kubernetes leaves the data of a renamed or removed StatefulSet or PersistentVolumeClaim in
# the old volume and starts an empty one. It stops as well when a Deployment, StatefulSet or DaemonSet would change
# spec.selector, which Kubernetes refuses in the middle of an upgrade, or a Deployment or DaemonSet would be renamed.
# Needs yq (pinned) and jq. It sees one release: another release name is a new install, with nothing to compare.
#
# stateful::allow_ok: true when ALLOW_STATEFUL_REMOVAL is empty or one object name, or several separated by
#   commas, and ALLOW_SERVICE_ACCOUNT_CHANGE is empty or one name (never a pattern); else prints why (not the value)
#   and returns 1.
# stateful::check OLD NEW NAMESPACE RELEASE (OLD, NEW: manifest files; NAMESPACE: of an object that names none):
#   1, with the reason on stderr, when NEW lacks a StatefulSet or PersistentVolumeClaim of OLD (by kind, namespace
#   and name) or a claim template of a StatefulSet, unless ALLOW_STATEFUL_REMOVAL names the object; 1 too for a
#   name there that matches nothing lost, and for a manifest it cannot read or that holds a List.
#   1 too when NEW changes spec.selector of a workload both hold (ALLOW_STATEFUL_REMOVAL does not lift this), or has a
#   Deployment or DaemonSet of the same component under another name (the variable, with the old name, lifts it). It
#   then prints the values that keep the old names (nameOverride, fullnameOverride, serviceAccount.name).
#   1 too when a workload both hold would run as another ServiceAccount (ALLOW_STATEFUL_REMOVAL does not lift this
#   either): ALLOW_SERVICE_ACCOUNT_CHANGE=<the new account> lifts this stop, and no other, when every changed workload
#   would run as that account; 1 too for a name there that no workload changes to.
#   For a preview release (<name>-pr-<N> in <name>-preview) it prints no values: remove the preview and make it again.
#   Only kinds, object names, selector labels and ServiceAccount names are printed: a manifest can hold Secrets.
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
  [[ -z "${ALLOW_SERVICE_ACCOUNT_CHANGE:-}" || "${ALLOW_SERVICE_ACCOUNT_CHANGE}" =~ ^${name}$ ]] || {
    stateful::error "ALLOW_SERVICE_ACCOUNT_CHANGE must be one ServiceAccount name (no list, no pattern)"
    return 1
  }
}

# stateful::objects WHICH FILE NAMESPACE RELEASE: one JSON line per StatefulSet, PersistentVolumeClaim, Deployment
# and DaemonSet: a StatefulSet with the names of its claim templates, a workload with its selector, component and
# ServiceAccount. A List is refused, as lib/manifest.sh does: its items are not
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
  NS="$3" yq -o=json -I=0 'select(.kind == "StatefulSet" or .kind == "PersistentVolumeClaim" or .kind == "Deployment" or .kind == "DaemonSet") |
    {"kind": .kind, "ns": (.metadata.namespace // strenv(NS)), "name": .metadata.name,
     "claims": [.spec.volumeClaimTemplates[].metadata.name], "selector": .spec.selector,
     "component": .spec.template.metadata.labels."app.kubernetes.io/component",
     "account": .spec.template.spec.serviceAccountName}' "$2" 2>/dev/null || {
    stateful::error "cannot read the $1 manifest of $4 (yq); nothing deployed"; return 1
  }
}

stateful::check() {
  local old new report line preview=""
  # A pull request preview (deploy-env.sh): it is removed and made again, never kept on old names.
  [[ "$3" != *-preview || ! "$4" =~ -pr-[0-9]+$ ]] || preview=1
  old="$(stateful::objects old "$1" "$3" "$4")" || return 1
  new="$(stateful::objects new "$2" "$3" "$4")" || return 1
  report="$(jq -n --slurpfile old <(printf '%s' "${old}") --slurpfile new <(printf '%s' "${new}") \
    --arg allow "${ALLOW_STATEFUL_REMOVAL:-}" \
    --arg account "${ALLOW_SERVICE_ACCOUNT_CHANGE:-}" --arg preview "${preview}" '
    def safe: if . == null then "none"
      elif type == "string" and test("^[A-Za-z0-9._/-]{1,253}$") then . else "(not shown)" end;
    def workload: .kind | IN("Deployment", "StatefulSet", "DaemonSet");
    def data: .kind | IN("StatefulSet", "PersistentVolumeClaim");
    def at($o): select(.kind == $o.kind and .ns == $o.ns and .name == $o.name);
    def what: "\(.kind) \(.name | safe) (namespace \(.ns | safe))";
    ($allow | split(",")) as $allowed
    # A workload of the old manifest with the one that replaces it: the same name, else the same component.
    | [ $old[] | select(workload) as $o
        | ([ $new[] | at($o) ][0]
            // [ $new[] | select(.kind == $o.kind and .ns == $o.ns and $o.component != null and .component == $o.component)
                 | select(.name as $n | [ $old[] | select(.kind == $o.kind and .ns == $o.ns) | .name ] | index($n) | not) ][0]) as $n
        | select($n != null) | {o: $o, n: $n} ] as $pairs
    | [ $old[] | select(data) as $o
        | [ $new[] | at($o) ] as $n
        | (if $n == [] then [] else $o.claims - $n[0].claims end) as $claims
        | select($n == [] or $claims != [])
        | { name: $o.name,
            what: ($o | what),
            why: "this deploy would lose \($o | what): \(if $n == [] then
                    "the new manifest no longer has it. \($o.kind)s of the new manifest: " +
                      ([ $new[] | select(.kind == $o.kind) | .name | safe ] | if . == [] then "none" else join(", ") end)
                  else "the new manifest no longer has its claim template \($claims | map(safe) | join(", ")). Its claim templates now: " +
                    ($n[0].claims | if . == [] then "none" else map(safe) | join(", ") end) end). Its data would be left behind in the old volume and an empty one started" } ] as $lost
    | [ $pairs[] | select(.o.kind != "StatefulSet" and .o.name != .n.name)
        | { name: .o.name, what: (.o | what),
            why: "this deploy would rename \(.o | what) to \(.n.name | safe)" } ] as $renamed
    | [ $pairs[] | select(.o.name == .n.name and .o.selector != .n.selector)
        | (.o.selector.matchLabels // {}) as $a | (.n.selector.matchLabels // {}) as $b
        | ([ ($a + $b) | keys[] | select($a[.] != $b[.]) | "\(safe): \($a[.] | safe) -> \($b[.] | safe)" ]
            + (if .o.selector.matchExpressions != .n.selector.matchExpressions then ["matchExpressions differ"] else [] end)) as $diff
        | ($a["app.kubernetes.io/name"]) as $name
        | "this deploy would change spec.selector of \(.o | what), which Kubernetes does not let change (\($diff | join(", ")))" +
            (if $preview == "" and $name != null and $name != $b["app.kubernetes.io/name"] then ". To keep it, set nameOverride: \($name | safe)" else "" end) ] as $changed
    # Cloud bindings and RBAC name the ServiceAccount: a workload that keeps its name keeps its account.
    | [ $pairs[] | select(.o.name == .n.name and (.o.account // "default") != (.n.account // "default")) ] as $moved
    | ($account != "" and $moved != [] and all($moved[]; (.n.account // "default") == $account)) as $lifted
    | [ $moved[] | select($lifted | not)
        | (.o.account // "default" | safe) as $a | (.n.account // "default" | safe) as $b
        | "this deploy would change the ServiceAccount of \(.o | what) (\($a) -> \($b)), which cloud bindings and RBAC name" +
            (if $preview == "" then ". To keep it, set serviceAccount.name: \($a); to change it on purpose, set ALLOW_SERVICE_ACCOUNT_CHANGE=\($b) for this one deploy" else "" end) ] as $accounts
    | [ $moved[] | select($lifted)
        | "allowed by ALLOW_SERVICE_ACCOUNT_CHANGE: \(.o | what) now runs as another ServiceAccount (\(.o.account // "default" | safe) -> \($account))" ] as $switched
    | (if $account != "" and all($moved[]; (.n.account // "default") != $account)
       then ["ALLOW_SERVICE_ACCOUNT_CHANGE names \($account), which no workload of this deploy changes to"] else [] end) as $unused
    # The values that give the old names again, read off each pair that differs.
    | ([ $pairs[] | .o.selector.matchLabels["app.kubernetes.io/name"] as $v
         | select($v != null and $v != .n.selector.matchLabels["app.kubernetes.io/name"]) | "nameOverride: \($v | safe)" ]
       + [ $pairs[] | select(.o.name != .n.name and .o.component != null) | ("-" + .o.component) as $end
           | select(.o.name | endswith($end)) | "fullnameOverride: \(.o.name | rtrimstr($end) | safe)" ]
       + [ $pairs[] | select(($lifted | not) and .o.account != null and .o.account != .n.account) | "serviceAccount.name: \(.o.account | safe)" ]
       | unique) as $keep
    | ($lost + $renamed) as $gone
    | { notes: ([ $gone[] | select(.name | IN($allowed[])) | "allowed by ALLOW_STATEFUL_REMOVAL: \(.what) is removed" ]
                + $switched),
        errors: ([ $gone[] | select(.name | IN($allowed[]) | not) | .why ]
                 + $changed
                 + $accounts
                 + $unused
                 + [ ($allowed - [ $gone[].name ])[]
                   | "ALLOW_STATEFUL_REMOVAL names \(.), which this deploy does not remove" ]),
        keep: $keep }')" || return 1
  while IFS= read -r line; do stateful::note "${line}"; done < <(jq -r '.notes[]' <<<"${report}")
  [[ "$(jq '.errors | length' <<<"${report}")" != 0 ]] || return 0
  while IFS= read -r line; do stateful::error "${line}; nothing deployed"; done < <(jq -r '.errors[]' <<<"${report}")
  if [[ -n "${preview}" ]]; then
    echo "This is a pull request preview: remove this preview (take the preview label off the pull request) and make it again (add the label); its database is a throwaway one (wiki/ci-cd.md#pull-request-previews)" >&2
    return 1
  fi
  line="$(jq -r '.keep | join(", ")' <<<"${report}")"
  [[ -z "${line}" ]] || echo "To keep what runs today, set in each deployed environment's values.<env>.yaml (not in values.preview.yaml, whose releases share a namespace, nor in values.yaml, which previews read too): ${line}" >&2
  echo "To keep the old names, set fullnameOverride (object names) and nameOverride (selector labels) to the old ones in those files; to remove an object on purpose, set ALLOW_STATEFUL_REMOVAL to its exact name for this one deploy (wiki/operations-runbook.md#a-deploy-stops-before-it-would-lose-data)" >&2
  return 1
}
