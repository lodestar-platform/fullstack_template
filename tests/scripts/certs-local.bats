#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# certs-local.bats — scripts/certs-local.sh against a stub kubectl: it applies its self-signed
# ClusterIssuer only when no ClusterIssuer of that name exists or the existing one carries the
# script's own managed-by label, and never overwrites another (an ACME issuer, say). No cluster
# is contacted.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)/scripts/certs-local.sh"
  B="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$B"
  export LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$LOG"
  # STUB_ISSUER is what `kubectl get clusterissuer` prints: empty (absent) or "<name>/<managed-by>".
  cat > "$B/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
case "$1 $2" in
  "get clusterissuer") printf '%s' "${STUB_ISSUER-}" ;;
  "apply -f") cat > /dev/null ;;
esac
exit 0
STUB
  chmod +x "$B/kubectl"
  export PATH="$B:$PATH"
}

@test "an absent issuer is applied" {
  run "$SCRIPT" --env dev --issuer selfsigned --timeout 1
  [ "$status" -eq 0 ]
  grep -q "^kubectl get clusterissuer selfsigned " "$LOG"
  [ "$(grep -c '^kubectl apply -f -' "$LOG")" -eq 2 ]   # the issuer, then the Certificate
}

@test "an issuer the script created is applied again" {
  STUB_ISSUER="selfsigned/certs-local.sh" run "$SCRIPT" --env dev --timeout 1
  [ "$status" -eq 0 ]
  [ "$(grep -c '^kubectl apply -f -' "$LOG")" -eq 2 ]
}

@test "an existing issuer the script did not create is refused, and nothing is applied" {
  STUB_ISSUER="letsencrypt-prod/" run "$SCRIPT" --env dev --issuer letsencrypt-prod
  [ "$status" -ne 0 ]
  [[ "$output" == *"ClusterIssuer letsencrypt-prod exists and is not managed by certs-local.sh"* ]]
  run ! grep -q '^kubectl apply' "$LOG"
}

@test "an existing issuer is used as is with --no-ca" {
  STUB_ISSUER="letsencrypt-prod/" run "$SCRIPT" --env dev --issuer letsencrypt-prod --no-ca --timeout 1
  [ "$status" -eq 0 ]
  run ! grep -q '^kubectl get clusterissuer' "$LOG"
  [ "$(grep -c '^kubectl apply -f -' "$LOG")" -eq 1 ]   # the Certificate only
}

@test "an empty host in the values is skipped, not written as a certificate name" {
  T="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$T/charts/your-service-name"
  cp -r "$(dirname "$SCRIPT")" "$T/scripts"
  cat > "$T/charts/your-service-name/values.dev.yaml" <<'YAML'
edge:
  hosts: {root: svc.example.test, api: ""}
  ingress: {tlsSecretName: svc-tls}
YAML
  run "$T/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hosts: svc.example.test (+ 127.0.0.1)"* ]]
  [[ "$output" != *"- "$'\n'* ]]
}

@test "a yq failure shows its cause as one warning and keeps the exit status and flow" {
  T="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$T/charts/your-service-name"
  cp -r "$(dirname "$SCRIPT")" "$T/scripts"
  printf 'edge: {}\n' > "$T/charts/your-service-name/values.dev.yaml"
  printf '#!/usr/bin/env bash\necho "Error: fx-yq-cause: bad file" >&2\nexit 7\n' > "$B/yq"
  chmod +x "$B/yq"
  run "$T/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "$status" -eq 7 ]
  [[ "$output" == *"⚠  yq failed on "*"values.dev.yaml: Error: fx-yq-cause: bad file"* ]]
}

@test "the hosts read shows its cause too; the flow still ends at 'no edge.hosts'" {
  T="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$T/charts/your-service-name"
  cp -r "$(dirname "$SCRIPT")" "$T/scripts"
  printf 'edge: {hosts: str}\n' > "$T/charts/your-service-name/values.dev.yaml"
  printf '#!/usr/bin/env bash\ncase "$*" in *to_entries*) echo "Error: fx-hosts-cause" >&2; exit 1 ;; esac\necho svc-tls\n' > "$B/yq"
  chmod +x "$B/yq"
  run "$T/scripts/certs-local.sh" --env dev --no-ca --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"⚠  yq failed on "*"values.dev.yaml: Error: fx-hosts-cause"* ]]
  [[ "$output" == *"❌ no edge.hosts in "* ]]
}
