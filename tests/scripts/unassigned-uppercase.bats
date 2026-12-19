#!/usr/bin/env bats
# -----------------------------------------------------------------------------
# unassigned-uppercase.bats — every upper-case variable a tracked script reads is assigned or declared in that script
# (shellcheck's optional check-unassigned-uppercase). The eight frozen infra/security scripts are left out.
# -----------------------------------------------------------------------------

bats_require_minimum_version 1.5.0

@test "no tracked script reads an upper-case variable it never assigns or declares" {
  local root frozen f
  root="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  frozen=" _helpers.sh sbom-generate.sh scan-vulnerabilities.sh scan-licenses.sh generate-vex.sh check-ci-hardening.sh tools-install.sh verify-image-digest.sh "
  files=()
  while IFS= read -r -d '' f; do
    if [[ "$f" == infra/security/*.sh && "$f" != infra/security/*/* && "$frozen" == *" ${f##*/} "* ]]; then continue; fi
    files+=("$f")
  done < <(git -C "$root" ls-files -z -- '*.sh')
  cd "$root"
  run -0 shellcheck -x -f gcc -i SC2154 -o check-unassigned-uppercase "${files[@]}"
  [ -z "$output" ]
}
