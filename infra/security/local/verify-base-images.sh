#!/usr/bin/env bash
# verify-base-images.sh — verify the vendor's keyless signature of every distroless base image the Dockerfiles
# pin by digest, before the build. A read: no push, no signing, no secret, no login (a public registry, Rekor, TUF).
#
# One source of digests: the `FROM <image>@sha256:<digest>` lines of the Dockerfiles. A gcr.io/distroless base is
# verified with cosign; a base listed in unsigned-base-images.tsv (with its reason) is skipped by name; any other
# base, an unpinned FROM and an unparsable FROM fail. The same rules apply to `COPY/ADD --from=<image>` and
# `RUN --mount=from=<image>`. An earlier stage's alias, a stage index and `scratch` are skipped, and so is
# `<stage>-${TARGETARCH}` when both <stage>-amd64 and <stage>-arm64 are earlier stages and no ARG gives TARGETARCH a value.
# Read like BuildKit: a line ending in one backslash continues on the next without a space (comment and empty lines
# inside are dropped); two backslashes do not continue; a byte order mark and the case of `--mount` keys are handled;
# heredoc bodies (<<E, <<-E, <<"E") of RUN, COPY and ADD are skipped. Messages name the first line of an instruction.
# Refused, as a policy failure with file, line and reason (never guessed): an `# escape=` other than the backslash,
# three or more trailing backslashes, a form feed or vertical tab in an instruction line, a quote or a backslash in a
# flag name or in the value of --from, from= or --platform, a heredoc that is not closed, and ONBUILD with a FROM,
# --from, from= or a heredoc. Change such a Dockerfile to the plain syntax.
#
# Usage: verify-base-images.sh [-h | --help] [--list] [--] [Dockerfile ...]
#   default files: every tracked Dockerfile (Dockerfile, Dockerfile.*, *.Dockerfile) outside tests/
# Env:   COSIGN (default cosign), BASE_IMAGES_UNSIGNED (default: the .tsv next to this script),
#        BASE_IMAGES_ATTEMPTS (a number from 1, default 3), BASE_IMAGES_BACKOFF (whole seconds, 0 or a number
#        without a leading zero, default 5; attempt n waits n times that). An empty value means the default.
# Exit codes:
#   0    every image is verified, or skipped because the unsigned list names it (--list: the list was printed)
#   1    a policy failure: a signature that does not verify, a base that is not pinned or not classified, an ARG that
#        sets TARGETARCH, a FROM that does not parse
#   2    misuse: an unknown option, or an ATTEMPTS or BACKOFF value that is not a number (nothing is read first)
#   3    something could not be checked: the registry or Sigstore is not reachable after every attempt, a Dockerfile is
#        missing or unreadable or has no FROM, no tracked Dockerfile exists, the unsigned list is missing or unreadable,
#        or the run ended before every file was checked ("the check did not finish")
#   127  cosign is missing while an image has to be verified (found before the first attempt)
#   A run with both a policy failure and an image that could not be checked exits 1 and names both numbers; the one
#   exception is a missing cosign, which stops the run at once with 127.
#   Every image the script finds is verified, listed in the unsigned file, or ends the run with an error. It reads the
#   common Dockerfile syntax, not all of BuildKit's: what it does not read is refused (see above).
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cosign_bin="${COSIGN:-cosign}"
unsigned_file="${BASE_IMAGES_UNSIGNED:-${here}/unsigned-base-images.tsv}"
attempts="${BASE_IMAGES_ATTEMPTS:-3}"
backoff="${BASE_IMAGES_BACKOFF:-5}"
# The distroless README: keyless signatures by this service account, issued by Google's OIDC.
identity="keyless@distroless.iam.gserviceaccount.com"
issuer="https://accounts.google.com"

# Misuse is refused before anything is read. The refused text is never printed back.
list=false
files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h | --help) sed -n '2,${/^#/!q;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; exit 0 ;;
    --list) list=true ;;
    --) shift; files+=("$@"); break ;;
    -?*) echo "::error::unknown option (see --help)" >&2; exit 2 ;;
    *) files+=("$1") ;;
  esac
  shift
done
# Up to nine digits keep attempt * backoff far from an arithmetic overflow. No leading zero: bash reads 08 as octal.
[[ "${attempts}" =~ ^[1-9][0-9]{0,8}$ ]] || { echo "::error::BASE_IMAGES_ATTEMPTS must be a whole number from 1" >&2; exit 2; }
[[ "${backoff}" =~ ^(0|[1-9][0-9]{0,8})$ ]] || { echo "::error::BASE_IMAGES_BACKOFF must be a whole number of seconds, 0 or more" >&2; exit 2; }

if [[ ${#files[@]} -eq 0 ]]; then
  root="$(cd "${here}/../../.." && pwd)"
  cd "${root}"
  # -z: git then prints a path with a letter outside ASCII as it is, not quoted.
  mapfile -d '' -t files < <(git ls-files -z -- '*Dockerfile*' \
    | grep -zE '(^|/)(Dockerfile(\..*)?|[^/]*\.Dockerfile)$' | grep -zEv '(^|/)tests/' || true)
  [[ ${#files[@]} -gt 0 ]] || { echo "::error::no tracked Dockerfile found, nothing could be checked" >&2; exit 3; }
fi

# failures: policy failures (exit 1). unchecked: images or files that could not be checked (exit 3).
failures=0 unchecked=0 verified=0 skipped=0
fail() { echo "::error::$*" >&2; failures=$((failures + 1)); }
cant() { echo "::error::$*" >&2; unchecked=$((unchecked + 1)); }

# Print "<file>\t<line number>\t<ref>" for every image a Dockerfile pulls: FROM, COPY/ADD --from and RUN --mount=...from=;
# "<file>\t<line number>\t!<instruction>" for a FROM that does not parse; "<file>\t<line number>\t~<reason>" for syntax
# that is not read (a policy failure). A stage alias, a stage index and `scratch` are skipped. Continued lines are
# joined first; the number is that of the instruction's first line.
# A quote or a backslash, in a flag name or in the value that names an image:
bad_re="[\"'\\\\]"
refuse() { printf '%s\t%s\t~%s\n' "${file}" "${first}" "$1"; }

parse() {
  local file="$1" raw joined="" n=0 first=0 froms=0 cont=false top=true full w w0 m hd_line=0
  local ws=$' \t' bom=$'\xEF\xBB\xBF' directive_re cont_re hd_re
  local -a hd=()
  local -A stages=()
  directive_re="^#[${ws}]*([A-Za-z][A-Za-z0-9]*)[${ws}]*=[${ws}]*(.*[^${ws}])[${ws}]*\$"
  cont_re="^(.*[^\\\\])?(\\\\+)[${ws}]*\$"
  hd_re="(^|[^<])<<(-?)(\"[A-Za-z_][A-Za-z0-9_]*\"|'[A-Za-z_][A-Za-z0-9_]*'|[A-Za-z_][A-Za-z0-9_]*)"
  [[ -r "${file}" ]] || return 1
  while IFS= read -r raw || [[ -n "${raw}" ]]; do
    n=$((n + 1))
    # Inside a heredoc: the body is skipped up to its closing word (<<- strips leading tabs).
    if [[ ${#hd[@]} -gt 0 ]]; then
      w="${raw}"
      if [[ "${hd[0]:0:1}" == "-" ]]; then w="${w#"${w%%[!$'\t']*}"}"; fi
      if [[ "${w}" == "${hd[0]:1}" ]]; then hd=("${hd[@]:1}"); fi
      continue
    fi
    if [[ "${n}" -eq 1 ]]; then raw="${raw#"${bom}"}"; fi
    # Parser directives are the comment lines of the form `# key=value` at the very top.
    if [[ "${top}" == true ]]; then
      if [[ "${raw}" =~ ${directive_re} ]]; then
        if [[ "${BASH_REMATCH[1],,}" == escape && "${BASH_REMATCH[2]}" != "\\" ]]; then
          first="${n}"; refuse "an escape directive other than the backslash is not read"
        fi
        continue
      fi
      top=false
    fi
    # A comment or an empty line, also inside a continued line, is dropped, as the builder does.
    if [[ "${raw}" =~ ^[${ws}]*(#.*)?$ ]]; then continue; fi
    if [[ "${cont}" == false ]]; then first="${n}"; fi
    if [[ "${raw}" == *[$'\f\v']* ]]; then refuse "a form feed or vertical tab in an instruction line is not read"; fi
    # One trailing backslash continues the line, without a space. Two do not. Three or more are not read.
    if [[ "${raw}" =~ ${cont_re} ]]; then
      case "${#BASH_REMATCH[2]}" in
        1) joined+="${BASH_REMATCH[1]}"; cont=true; continue ;;
        2) ;;
        *) refuse "a line ends in three or more backslashes, which is not read" ;;
      esac
    fi
    full="${joined}${raw}"
    joined="" cont=false
    parse_instruction "${full}"
    read -r w0 _ <<<"${full}" || true
    case "${w0,,}" in
      run | copy | add)
        w="${full}"
        while [[ "${w}" =~ ${hd_re} ]]; do
          m="${BASH_REMATCH[0]}"
          hd+=("${BASH_REMATCH[2]:-+}${BASH_REMATCH[3]//[\"\']/}")
          hd_line="${first}"
          w="${w#*"${m}"}"
        done ;;
    esac
  done <"${file}" || return 1
  if [[ "${cont}" == true ]]; then parse_instruction "${joined}"; fi
  if [[ ${#hd[@]} -gt 0 ]]; then first="${hd_line}"; refuse "a heredoc is not closed"; fi
  # A Dockerfile without any FROM names no image: that is an error, not a pass.
  if [[ "${froms}" -eq 0 ]]; then printf '%s\t%s\t?nofrom\n' "${file}" "${n}"; fi
}

# The leading --flags of FROM, COPY, ADD and RUN (the words of parse_instruction): refuse a quote or a backslash in a flag
# name, in the value of --from and --platform, and in the key or value of the from key of --mount.
check_flags() {
  local tok name val part key
  local -a parts
  for tok in "${words[@]:1}"; do
    [[ "${tok}" == --* ]] || break
    name="${tok%%=*}" val=""
    if [[ "${tok}" == *=* ]]; then val="${tok#*=}"; fi
    if [[ "${name}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in a flag name is not read"; continue; fi
    case "${name,,}" in
      --from | --platform)
        if [[ "${val}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in the value of ${name,,} is not read"; fi ;;
      --mount)
        IFS=, read -r -a parts <<<"${val}" || true
        for part in "${parts[@]}"; do
          key="${part%%=*}"
          if [[ "${key}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in a --mount key is not read"; continue; fi
          if [[ "${key,,}" == from && "${part}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in the from value of --mount is not read"; fi
        done ;;
    esac
  done
}

# One instruction of parse (its $file, $first and $stages).
parse_instruction() {
  local line="$1" tok ref i amd arm var alias low onbuild=false
  local -a words refs
  read -r -a words <<<"${line}"
  [[ ${#words[@]} -gt 0 ]] || return 0
  refs=() alias=""
  if [[ "${words[0],,}" == onbuild ]]; then
    tok="${words[1]:-}" low="${line,,}"
    if [[ "${tok,,}" == from || "${low}" == *from=* ]]; then refuse "ONBUILD with FROM, --from or from= is not read"; return 0; fi
    if [[ "${low}" == *'<<'* ]]; then refuse "ONBUILD with a heredoc is not read"; return 0; fi
    words=("${words[@]:1}") onbuild=true
    [[ ${#words[@]} -gt 0 ]] || return 0
  fi
  case "${words[0],,}" in from | run | copy | add) check_flags ;; esac
  if [[ "${onbuild}" == true ]]; then return 0; fi
  case "${words[0],,}" in
    arg)
      # A default for TARGETARCH would let `FROM <stage>-${TARGETARCH}` (below) name something else.
      for tok in "${words[@]:1}"; do
        if [[ "${tok}" == TARGETARCH=* ]]; then printf '%s\t%s\t!%s\n' "${file}" "${first}" "${line}"; fi
      done ;;
    from)
      froms=$((froms + 1))
      ref=""
      for tok in "${words[@]:1}"; do
        case "${tok}" in --*) continue ;; esac
        ref="${tok}"
        break
      done
      # The alias after AS (any case) names a stage that later instructions may use; it is registered after
      # this line's own ref is resolved, so a FROM can never name itself (FROM node AS node is an image).
      for ((i = 2; i < ${#words[@]}; i++)); do
        if [[ "${words[i]}" =~ ^[Aa][Ss]$ && -n "${words[i + 1]:-}" ]]; then alias="${words[i + 1],,}"; fi
      done
      # One variable is allowed, as `<stage>-${TARGETARCH}`, and only when both of its values (amd64, arm64)
      # name an earlier stage: the build then picks one of those stages, never an image.
      # shellcheck disable=SC2016 # the literal text ${TARGETARCH}, not an expansion
      var='${TARGETARCH}'
      amd="${ref//"${var}"/amd64}" arm="${ref//"${var}"/arm64}"
      if [[ "${ref}" =~ ^[a-z][a-z0-9_.-]*-\$\{TARGETARCH\}$ && -n "${stages[${amd,,}]:-}" && -n "${stages[${arm,,}]:-}" ]]; then
        ref=""
      elif [[ -z "${ref}" || "${ref}" == *'$'* ]]; then
        printf '%s\t%s\t!%s\n' "${file}" "${first}" "${line}"; ref=""
      fi
      if [[ -n "${ref}" ]]; then refs+=("${ref}"); fi ;;
    copy | add)
      for tok in "${words[@]:1}"; do
        if [[ "${tok,,}" == --from=* ]]; then refs+=("${tok#*=}"); fi
      done ;;
    run)
      for tok in "${words[@]:1}"; do
        if [[ "${tok,,}" == --mount=* && ",${tok#*=}," =~ ,[Ff][Rr][Oo][Mm]=([^,]+), ]]; then refs+=("${BASH_REMATCH[1]}"); fi
      done ;;
  esac
  for ref in "${refs[@]}"; do
    if [[ -n "${stages[${ref,,}]:-}" || "${ref}" == "scratch" || "${ref}" =~ ^[0-9]+$ ]]; then continue; fi
    printf '%s\t%s\t%s\n' "${file}" "${first}" "${ref}"
  done
  if [[ -n "${alias}" ]]; then stages["${alias}"]=1; fi
}

# Verify one ref with up to ${attempts} tries; sets $out to cosign's last output, $cosign_rc to its exit code and
# $attempts_made to the number of tries. Returns 0 when verified (a success on a later try counts).
# Returns 2, without another try, when the text names a wrong identity or a failed certificate (a signature that does not
# verify). `no matching signatures` and `no signatures found` can also follow a network error, so they are only noted:
# the tries go on, and the run ends with 2 if none succeeds, whatever the later texts say. Else 1.
# cosign must exist before the first call (see need_cosign): a missing binary is not a signature that failed.
# </dev/null: a wrapper that reads its input must not eat the rest of the images.
verify() {
  local ref="$1" n seen_sig=false sig_out="" sig_rc=0
  for ((n = 1; n <= attempts; n++)); do
    attempts_made="${n}"
    cosign_rc=0
    out="$("${cosign_bin}" verify --certificate-identity "${identity}" --certificate-oidc-issuer "${issuer}" "${ref}" 2>&1 >/dev/null </dev/null)" || cosign_rc=$?
    if [[ "${cosign_rc}" -eq 0 ]]; then return 0; fi
    # The signer chooses names in this text (a subject like tuf-demo), so a wrong signature is decided first.
    if grep -Eiq 'none of the expected identities|cert verification failed|no matching attestations' <<<"${out}"; then return 2; fi
    if grep -Eiq 'no matching signatures|no signatures found' <<<"${out}"; then
      if [[ "${seen_sig}" == false ]]; then sig_out="${out}" sig_rc="${cosign_rc}"; fi
      seen_sig=true
    fi
    if ((n < attempts)); then sleep "$((n * backoff))"; fi
  done
  # Keep the first no-signature text and code: the later texts are not the reason.
  if [[ "${seen_sig}" == true ]]; then out="${sig_out}" cosign_rc="${sig_rc}"; return 2; fi
  return 1
}

# repository -> 0 when listed in the data file, 1 when not; 2 when the list cannot be read (never "not listed").
is_unsigned() {
  [[ -f "${unsigned_file}" && -r "${unsigned_file}" ]] || return 2
  awk -F'\t' -v r="$1" '!/^#/ && $1 == r { found = 1 } END { exit !found }' "${unsigned_file}" || return $?
}

# Once, before the first attempt: say how to install cosign and stop with 127.
need_cosign() {
  command -v "${cosign_bin}" >/dev/null 2>&1 && return 0
  echo "::error::cosign is not installed or not executable, so no signature can be verified. Install the pinned one: scripts/tools.sh install cosign (then put .tools/bin on PATH), or set COSIGN to its path." >&2
  echo "base image verification stopped: cosign missing (${failures} policy failures and ${unchecked} images that could not be checked so far)" >&2
  exit 127
}

check_file() {
  local f="$1"
  [[ -f "${f}" ]] || { cant "${f}: no such Dockerfile"; return 0; }
  if ! parsed="$(parse "${f}")"; then cant "${f}: could not parse the Dockerfile"; return 0; fi
  [[ -n "${parsed}" ]] || return 0
  while IFS=$'\t' read -r file num ref; do
    if [[ "${ref}" == '?nofrom' ]]; then cant "${file}: no FROM found, so no image was checked"; continue; fi
    if [[ "${ref}" == '~'* ]]; then fail "${file}:${num}: not read, so not checked: ${ref#\~}"; continue; fi
    if [[ "${ref}" == '!ARG'* || "${ref}" == '!arg'* ]]; then fail "${file}:${num}: an ARG may not set TARGETARCH: ${ref#!}"; continue; fi
    if [[ "${ref}" == '!'* ]]; then fail "${file}:${num}: unparsable FROM: ${ref#!}"; continue; fi
    if [[ "${list}" == true ]]; then printf '%s\t%s\n' "${file}" "${ref}"; continue; fi
    if [[ ! "${ref}" =~ ^([^@]+)@sha256:[0-9a-f]{64}$ ]]; then fail "${file}:${num}: ${ref} is not pinned by digest"; continue; fi
    name="${BASH_REMATCH[1]}"
    if [[ ! "${name}" =~ ^[A-Za-z0-9._/:-]+$ ]]; then fail "${file}:${num}: ${ref} has a character an image name may not hold"; continue; fi
    # A tag is a colon in the last path component only (a registry port, host:5000/img, is not one).
    repo="${name}"
    if [[ "${name##*/}" == *:* ]]; then repo="${name%:*}"; fi
    if [[ "${repo}" == gcr.io/distroless/* ]]; then
      need_cosign
      vrc=0
      verify "${ref}" || vrc=$?
      if [[ "${vrc}" -eq 0 ]]; then
        echo "verified: ${ref}"
        verified=$((verified + 1))
      # Risk: only text that matches this pattern, after every attempt and when no attempt showed a wrong signature,
      # counts as "could not be reached" (exit 3). Anything else, an error text nobody has seen before included, is a
      # policy failure (exit 1). So an unknown error never reads as "try again", and the retry cannot hide a bad signature.
      elif [[ "${vrc}" -eq 1 ]] && grep -Eiq 'tuf|timeout|timed out|deadline exceeded|connection (refused|reset)|no such host|dial tcp|temporary failure|unexpected eof|tls|\b(429|500|502|503|504)\b|too many requests|rekor.*(unavailable|error)' <<<"${out}"; then
        cant "${file}:${num}: the signature of ${ref} could not be checked, the registry or Sigstore could not be reached (${attempts_made} attempts):"$'\n'"${out}"
      else
        fail "${file}:${num}: the signature of ${ref} did not verify (identity ${identity}, cosign exit ${cosign_rc}, ${attempts_made} of ${attempts} attempts):"$'\n'"${out}"
      fi
    else
      rc=0
      is_unsigned "${repo}" || rc=$?
      case "${rc}" in
        0) echo "skipped (no vendor signature, see $(basename "${unsigned_file}")): ${ref}"; skipped=$((skipped + 1)) ;;
        1) fail "${file}:${num}: ${ref} is neither distroless nor listed in $(basename "${unsigned_file}"): classify it" ;;
        *) cant "${file}:${num}: ${ref} could not be classified, the list of unsigned bases $(basename "${unsigned_file}") is missing or unreadable" ;;
      esac
    fi
  done <<<"${parsed}"
}

# files_done counts the files that were fully checked. If bash drops the loop on an error nobody foresaw (08 read as an
# octal number once did), the count is short and the run fails instead of ending in 0.
files_done=0
for f in "${files[@]}"; do
  check_file "${f}"
  files_done=$((files_done + 1))
done
if [[ "${files_done}" -ne "${#files[@]}" ]]; then cant "the check did not finish: ${files_done} of ${#files[@]} files were checked"; fi

if [[ "${failures}" -gt 0 || "${unchecked}" -gt 0 ]]; then
  msg=""
  if [[ "${failures}" -gt 0 ]]; then msg="policy failures: ${failures}"; fi
  if [[ "${unchecked}" -gt 0 ]]; then msg="${msg:+${msg}, }could not be checked: ${unchecked}"; fi
  echo "base image verification failed (${msg})" >&2
  # A policy failure wins over a check that could not be made (a missing cosign already stopped the run with 127).
  if [[ "${failures}" -gt 0 ]]; then exit 1; fi
  exit 3
fi
if [[ "${list}" != true ]]; then echo "base images: ${verified} verified, ${skipped} skipped by the unsigned list, ${#files[@]} files read"; fi
