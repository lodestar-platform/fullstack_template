# shellcheck shell=bash
# lib/manifest.sh — sourced by k8s-env.sh, ci/deploy-env.sh, ci/deploy-verify.sh, e2e.sh, kind-deploy.sh and
# ci/kind-forward.sh: the one reader of a Helm manifest
# (a release's stored one, or a render). Both decide from it what an upgrade would delete, so a
# manifest it cannot classify is an error, never one that holds nothing.
#
# manifest::lf: stdin to stdout with CRLF line ends made LF. Every manifest passes through it once,
#   where it is read, so no later parse sees a carriage return.
# manifest::objects NAMESPACE: stdin (a manifest) to one kind/namespace/name line per top-level
#   document, in document order: the namespace is "-" for a Namespace, and NAMESPACE where the
#   document has none. It reads lines, not YAML: a top-level "kind:" and the "name:" and "namespace:"
#   directly under a top-level "metadata:". Returns 1, with the reason on stderr (never a line of the
#   manifest, which may hold Secrets), for a document with content and no plain kind, two kinds,
#   a List, or a Namespace, PersistentVolumeClaim or Secret without a plain name.
# manifest::require_bootstrap OLD_FILE NEW_FILE NAMESPACE RELEASE: the release's stored manifest and the render
#   of the upgrade. Returns 1 when the upgrade would delete a Namespace, Role or RoleBinding of the release:
#   one of the stored manifest that the render lacks (same kind, namespace and name) and that has no
#   helm.sh/resource-policy: keep, as in a chart from before the admin bootstrap. Returns 2 when it cannot
#   tell (a file it cannot classify, or yq fails). Either way one sentence is on stdout and the caller
#   changes nothing. Needs the pinned yq (lib/yq.sh).
# manifest::has_component COMPONENT: stdin (a manifest); true when an object carries the label
#   app.kubernetes.io/component: COMPONENT (the way the chart marks the frontend, the WAF and the rest).
manifest::lf() { sed $'s/\r$//'; }
manifest::objects() {
  awk -v dflt="${1-}" '
    function fail(why) {
      printf "manifest: document %d (ending at line %d): %s\n", doc, NR, why > "/dev/stderr"
      bad = 1; exit 1
    }
    function value(   v) { # the scalar after the key, without a comment or one pair of quotes
      v = $0; sub(/^ *[a-z]+:[ \t]*/, "", v); sub(/[ \t]+#.*$/, "", v); sub(/[ \t]+$/, "", v)
      if (v ~ /^".*"$/ || v ~ /^\047.*\047$/) v = substr(v, 2, length(v) - 2)
      return v
    }
    function flush(   plain) {
      if (!content) return
      plain = "^[A-Za-z0-9._-]+$"
      if (kind !~ /^[A-Za-z0-9]+$/) fail("no plain top-level kind")
      if (kind ~ /List$/) fail("a " kind ", whose items are not top-level documents")
      if (kind ~ /^(Namespace|PersistentVolumeClaim|Secret)$/ && (name !~ plain || (ns != "" && ns !~ plain)))
        fail("a " kind " without a plain metadata.name (and namespace)")
      print kind "/" (kind == "Namespace" ? "-" : (ns == "" ? dflt : ns)) "/" name
      content = nk = nm = nn = nns = inmeta = 0; kind = name = ns = ""
    }
    /^---[ \t]+[^# \t]/ { doc++; fail("content on a document start line") }
    /^---([ \t]|$)/ { flush(); next }
    /^[ \t]*(#|$)/ { next }
    !content { content = 1; doc++ }
    /^kind:([ \t]|$)/ { if (nk++) fail("two top-level kinds"); kind = value(); next }
    /^metadata:([ \t]|$)/ { if (nm++) fail("two top-level metadata keys"); inmeta = 1; indent = 0; next }
    /^[^ ]/ { inmeta = 0; next }
    inmeta && match($0, /^ +/) {
      if (!indent) indent = RLENGTH
      if (RLENGTH != indent) next
      if ($0 ~ /^ +name:([ \t]|$)/) { if (nn++) fail("two metadata.name keys"); name = value() }
      if ($0 ~ /^ +namespace:([ \t]|$)/) { if (nns++) fail("two metadata.namespace keys"); ns = value() }
    }
    END { if (!bad) flush() }
  '
}
manifest::require_bootstrap() {
  local old="$1" new="$2" ns="$3" release="$4" held rendered kept obj name gone="" doomed=""
  local cannot="cannot tell whether upgrading release ${release} in ${ns} would delete its Namespaces, Roles or RoleBindings"
  held="$(manifest::lf <"${old}" | manifest::objects "${ns}")" || {
    echo "${cannot}: cannot classify its stored manifest (above); nothing was changed"; return 2
  }
  rendered="$(manifest::lf <"${new}" | manifest::objects "${ns}")" || {
    echo "${cannot}: cannot classify the new render (above); nothing was changed"; return 2
  }
  while IFS= read -r obj; do
    case "${obj}" in Namespace/* | Role/* | RoleBinding/*) ;; *) continue ;; esac
    grep -qxF -- "${obj}" <<<"${rendered}" || gone+="${obj}"$'\n'
  done <<<"${held}"
  [[ -n "${gone}" ]] || return 0
  # yq's message is dropped: it can quote a line of the manifest, which may hold Secrets.
  # shellcheck disable=SC2016 # yq's expression, not the shell's
  kept="$(manifest::lf <"${old}" | MANIFEST_NS="${ns}" yq -N '
    select(.kind == "Namespace" or .kind == "Role" or .kind == "RoleBinding")
    | select(.metadata.annotations."helm.sh/resource-policy" == "keep")
    | .kind + "/" + (.metadata.namespace // strenv(MANIFEST_NS)) + "/" + .metadata.name
    | sub("^Namespace/[^/]+/", "Namespace/-/")' /dev/stdin 2>/dev/null)" || {
    echo "${cannot}: yq could not read its stored manifest; nothing was changed"; return 2
  }
  while IFS= read -r obj; do
    [[ -n "${obj}" ]] || continue
    ! grep -qxF -- "${obj}" <<<"${kept}" || continue
    name="${obj##*/}"
    [[ -n "${name}" ]] || {
      echo "${cannot}: a ${obj%%/*} without a plain name; nothing was changed"; return 2
    }
    doomed+="${doomed:+, }${obj%%/*} ${name}"
  done <<<"${gone}"
  [[ -z "${doomed}" ]] || {
    echo "release ${release} in ${ns}: this upgrade would delete ${doomed} (no resource-policy keep, as in a chart from before the admin bootstrap): update to the latest 4.x first and run its scripts/migrate-to-bootstrap.sh; nothing was changed"
    return 1
  }
}
manifest::has_component() { grep -Eq "^[[:space:]]*app\\.kubernetes\\.io/component:[[:space:]]*\"?$1\"?[[:space:]]*\$"; }
# manifest::fullname: stdin (a manifest); what the chart named the release's objects with (chart.fullname): the
#   name of the backend's Service without -backend. 1 when it has no such Service.
manifest::fullname() {
  awk '
    function take(   hit) {
      hit = !done && svc && back && name ~ /-backend$/
      if (hit) { sub(/-backend$/, "", name); print name; done = 1 }
      svc = back = meta = 0; name = ""
    }
    /^---([ \t]|$)/ { take(); next }
    /^kind:[ \t]*Service[ \t\r]*$/ { svc = 1 }
    /^metadata:/ { meta = 1; next }
    /^[^ #]/ { meta = 0 }
    meta && /^  name:[ \t]/ { name = $2; gsub(/["\047\r]/, "", name) }
    /^[ \t]+app\.kubernetes\.io\/component:[ \t]*"?backend"?[ \t\r]*$/ { back = 1 }
    END { take(); exit !done }
  '
}
