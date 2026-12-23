# shellcheck shell=bash
# lib/kind-release.sh — sourced by scripts/kind-deploy.sh and scripts/ci/upgrade-proof.sh, after lib/kind.sh: what both
# do the same way to a release on a kind cluster.
# shellcheck disable=SC2154 # KIND_ROOT and CLUSTER come from lib/kind.sh; NAMESPACE, fullname and CHART from the caller
#   kind_release::load_image TREE ENTRY REF  build the image of one matrix ENTRY from TREE as the images job does,
#                        load it into CLUSTER and remove the local tag
#   kind_release::psql SQL   run SQL in the release's database: unaligned rows, no headers (reads NAMESPACE, fullname
#                        and CHART; calls the caller's kc)
#   kind_release::uids   the release's namespaces and the database's volumes, by uid (reads NAMESPACE; calls kcs)
kind_release::load_image() {
  (cd "$1" && bash "${KIND_ROOT}/scripts/ci/build-image.sh" "$2" "$3")
  kind load docker-image --name "${CLUSTER}" "$3"
  docker image rm "$3" >/dev/null
}
kind_release::psql() {
  kc -n "${NAMESPACE}-db" exec "${fullname}-postgresql-0" -- psql -X -q -t -A -v ON_ERROR_STOP=1 \
    -U "$(yq '.postgresql.auth.user' "${CHART}/values.yaml")" -d "$(yq '.postgresql.auth.database' "${CHART}/values.yaml")" -c "$1"
}
kind_release::uids() {
  kcs get namespace "${NAMESPACE}" "${NAMESPACE}-db" -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}{"\n"}{end}'
  local pv
  for pv in $(kcs -n "${NAMESPACE}-db" get pvc -o jsonpath='{.items[*].spec.volumeName}'); do
    kcs get pv "${pv}" -o jsonpath='{.metadata.name}={.metadata.uid}{"\n"}'
  done
}
