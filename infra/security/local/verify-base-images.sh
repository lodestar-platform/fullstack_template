#!/usr/bin/env bash
# verify-base-images.sh — verify the vendor's keyless signature of every distroless base image the Dockerfiles
# pin by digest, before the build. A read: no push, no signing, no secret, no login (a public registry, Rekor, TUF).
#
# One source of digests: the `FROM <image>@sha256:<digest>` lines of the Dockerfiles. A gcr.io/distroless base is
# verified with cosign; a base listed in unsigned-base-images.tsv (with its reason) is skipped by name; any other
# base, an unpinned FROM and an unparsable FROM fail. The same rules apply to `COPY/ADD --from=<image>` and
# `RUN --mount=from=<image>`. An earlier stage's alias, a stage index and `scratch` are skipped, and so is
# `<stage>-${TARGETARCH}` when both <stage>-amd64 and <stage>-arm64 are earlier stages and no ARG gives TARGETARCH a value.
# Read like BuildKit, byte by byte (LC_ALL=C): Windows line ends and a byte order mark are skipped; one trailing
# backslash continues a line without a space (two or more do not); heredoc bodies (`<<E`, `<<-E`, `<<"E"`) of RUN, COPY and
# ADD are skipped; `--mount` keys are read in any case. Refused (exit 1, file, line, reason): a control character or a
# non-ASCII first byte in an instruction line; `# escape=` other than the backslash; a `<<` that is not a plain heredoc
# word, or a heredoc line with an open quote or a `${` that is not `${NAME}`; a flag with a quote or backslash that is not a
# whole quoted part, or a second `from` key in one --mount; ONBUILD with FROM, --from or a from key; a `# syntax=` image
# that is not pinned and verified or listed; and a line inside a heredoc or a continued line that looks like a base image.
#
# Usage: verify-base-images.sh [-h | --help] [--list] [--] [Dockerfile ...]
#   default files: every tracked Dockerfile (Dockerfile, Dockerfile.*, *.Dockerfile) outside tests/
# Env:   COSIGN (default cosign), BASE_IMAGES_UNSIGNED (default: the .tsv next to this script),
#        BASE_IMAGES_ATTEMPTS (a number from 1, default 3), BASE_IMAGES_BACKOFF (whole seconds, 0 or a number
#        without a leading zero, default 5; attempt n waits n times that). An empty value means the default.
# Exit codes:
#   0    every image is verified, or skipped because the unsigned list names it (--list: the list was printed)
#   1    a policy failure: a signature that does not verify, a base that is not pinned or not classified, an ARG that
#        sets TARGETARCH, a FROM that does not parse, Dockerfile syntax that is refused (see above)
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
refused=false
refuse() { printf '%s\t%s\t~%s\n' "${file}" "${first}" "$1"; refused=true; }

# True (0) when the text ends inside an open quote.
quote_open() {
  local s="$1" i c q=""
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    if [[ -n "${q}" ]]; then
      if [[ "${c}" == "${q}" ]]; then q=""; elif [[ "${q}" == '"' && "${c}" == "\\" ]]; then i=$((i + 1)); fi
    elif [[ "${c}" == "'" || "${c}" == '"' ]]; then q="${c}"
    elif [[ "${c}" == "\\" ]]; then i=$((i + 1))
    fi
  done
  [[ -n "${q}" ]]
}

# Three nets that do not depend on what the parser believes. Each is a guarantee, whatever state the parser is in:
#  1. looks_like_image / net: a line that is read as a heredoc body or as the continuation of another line, and that could
#     name a base image, is never skipped in silence: it is refused.
#  2. pend_words: a `<<` that was not taken as a heredoc, with a later line that is exactly its word, is refused (BuildKit
#     may read that `<<` as a heredoc, and then the lines in between are not instructions).
#  3. dangling: a FROM after a line that ends in a backslash or a backtick that was not taken as continued is refused
#     (BuildKit may read that line as continued, and then the FROM is not an instruction).
#
# True (0) when a line could name a base image: the first word (after white space and non-ASCII bytes) is FROM and the first
# word after it that is not a flag holds a `/`, `:`, `@` or `$`; or it is COPY, ADD, RUN or ONBUILD with a `from=` value
# like that. Quotes and backslashes are dropped first. In a heredoc body (second argument true) a line with `--from=` or
# `--mount=...from=`, and a FROM, COPY, ADD, RUN or ONBUILD line that ends in a backslash or a backtick, are refused too.
looks_like_image() {
  local l="$1" body="${2:-false}" lo=$'\x80' hi=$'\xff' kw r2 w end_re
  local IFS=$' \t\f\v'
  local -a ws
  end_re="[\\\\\`][[:space:]${lo}-${hi}]*\$"
  if [[ "${body}" == true ]]; then
    w="${l//[\"\'\\]/}" w="${w,,}"
    if [[ "${w}" == *--from=* || "${w}" == *--mount=*from=* ]]; then return 0; fi
  fi
  [[ "${l}" =~ ^[[:space:]${lo}-${hi}]*([A-Za-z]+)(.*)$ ]] || return 1
  kw="${BASH_REMATCH[1],,}" r2="${BASH_REMATCH[2]//[\"\'\\]/}"
  case "${kw}" in from | copy | add | run | onbuild) ;; *) return 1 ;; esac
  if [[ "${body}" == true && "${l}" =~ ${end_re} ]]; then return 0; fi
  case "${kw}" in
    from)
      read -r -a ws <<<"${r2}" || true
      for w in "${ws[@]}"; do
        case "${w}" in --*) continue ;; esac
        [[ "${w}" == *[/:@$]* ]]
        return
      done
      return 1 ;;
    *) [[ "${r2,,}" =~ from=[^[:space:],]*[/:@$] ]] ;;
  esac
}
net() {
  local first="${n}"
  if looks_like_image "$1" "${2:-false}"; then
    refuse "this line looks like a base image inside a heredoc or a continued line: write it as its own instruction, or build that text another way"
  fi
}

# The `<<` of one RUN, COPY, ADD or ONBUILD line (not `<<<`) that were not queued as heredocs: remember the word after
# each (blanks and `-` skipped, quotes dropped) with the line; the main loop refuses a later line that is exactly it.
# $2 is the number of queued heredocs before this line.
pend_words() {
  local s="$1" b="$2" i=0 pre p rest word k queued
  while [[ "${s:i}" == *'<<'* ]]; do
    pre="${s:i}"; pre="${pre%%<<*}"; p=$((i + ${#pre}))
    i=$((p + 2))
    if [[ "${s:i:1}" == '<' ]]; then while [[ "${s:i:1}" == '<' ]]; do i=$((i + 1)); done; continue; fi
    rest="${s:i}"; rest="${rest#"${rest%%[![:blank:]-]*}"}"
    word="${rest%%[[:blank:]]*}" word="${word//[\"\']/}"
    [[ -n "${word}" ]] || continue
    queued=false
    for ((k = b; k < ${#hd[@]}; k++)); do if [[ "${hd[k]:1}" == "${word}" ]]; then queued=true; fi; done
    if [[ "${queued}" == false ]]; then pend_w+=("${word}") pend_l+=("${first}"); fi
  done
}

# The heredocs of one RUN, COPY or ADD line (or ONBUILD of one): queue each end word in $hd ("-" or "+" for <<-, then the
# word). A `<<` followed by a blank, the end of the line or `<` opens nothing. Any other `<<` opens a heredoc for BuildKit,
# or may: it is accepted only as a word of its own, `[0-9]*<<-?NAME`, and is refused otherwise. On a line with a heredoc
# an open quote anywhere and a `${` that is not a plain `${NAME}` are refused (BuildKit may drop the heredoc silently).
scan_heredocs() {
  local s="$1" i=0 len p pre nxt ws we word name mark json=false before="${#hd[@]}" t
  local wre="^[0-9]*<<(-?)([A-Za-z0-9_.-]+|\"[A-Za-z0-9_.-]+\"|'[A-Za-z0-9_.-]+')\$"
  local jre='^[[:blank:]]*[A-Za-z]+([[:blank:]]+--[^[:blank:]]+)*[[:blank:]]+\[[[:blank:]]*("|\])'
  len="${#s}"
  if [[ "${s}" =~ ${jre} ]]; then json=true; fi
  while [[ "${s:i}" == *'<<'* ]]; do
    pre="${s:i}"; pre="${pre%%<<*}"; p=$((i + ${#pre}))
    nxt="${s:p+2:1}"
    if [[ "${nxt}" == '<' ]]; then
      i=$((p + 2)); while [[ "${s:i:1}" == '<' ]]; do i=$((i + 1)); done; continue
    fi
    if [[ -z "${nxt}" ]]; then i=$((p + 2)); continue; fi
    if [[ "${nxt}" == [[:blank:]] || ( "${nxt}" == '-' && "${s:p+3:1}" == [[:blank:]] ) ]]; then
      # Outside quotes, BuildKit versions read `<< E` differently. Inside quotes it is text.
      if quote_open "${s:0:p}"; then i=$((p + 2)); continue; fi
      refuse "BuildKit versions read this differently: write <<EOF without a blank"
      return 0
    fi
    if [[ "${nxt}" == '-' && "${#s}" -le $((p + 3)) ]]; then i=$((p + 3)); continue; fi
    ws="${p}"
    while [[ "${ws}" -gt 0 && "${s:ws-1:1}" != [[:blank:]] ]]; do ws=$((ws - 1)); done
    we=$((p + 2))
    while [[ "${we}" -lt "${len}" && "${s:we:1}" != [[:blank:]] ]]; do we=$((we + 1)); done
    word="${s:ws:we-ws}"
    name="" mark=""
    if [[ "${json}" == false && "${word}" =~ ${wre} ]]; then name="${BASH_REMATCH[2]//[\"\']/}" mark="${BASH_REMATCH[1]:-+}"; fi
    if [[ "${name}" =~ [A-Za-z0-9_] ]] && ! quote_open "${s:0:ws}"; then
      hd+=("${mark}${name}")
      hd_line="${first}"
      i="${we}"
    else
      refuse "<< here is not read as a heredoc for certain: put the text into a script file, or write the heredoc word by itself, as <<EOF"
      return 0
    fi
  done
  if [[ ${#hd[@]} -gt "${before}" ]]; then
    if [[ "${s}" =~ \\[[:blank:]] ]]; then refuse "a line with a heredoc and a backslash before a blank is not read: delete the backslash or move the text into a script file"; return 0; fi
    if quote_open "${s}"; then refuse "a line with a heredoc and an open quote is not read: close the quote or move the text into a script file"; return 0; fi
    t="${s}"
    while [[ "${t}" =~ \$\{[A-Za-z_][A-Za-z0-9_]*\} ]]; do t="${t/"${BASH_REMATCH[0]}"/}"; done
    # shellcheck disable=SC2016 # the literal text ${
    if [[ "${t}" == *'${'* ]]; then refuse "a line with a heredoc and a \${ that is not a plain \${NAME} is not read: write \${NAME} or move the text into a script file"; return 0; fi
  fi
}

parse() {
  local LC_ALL=C file="$1" raw joined="" n=0 first=0 froms=0 cont=false instr_seen=false full w w0 hd_line=0 v ctl_re
  local bom=$'\xEF\xBB\xBF' esc_re syn_re cont_re tab=$'\t' sp=$'[:space:]\x80-\xff' hi=$'\x80'
  local -a hd=() pend_w=() pend_l=()
  local -A stages=()
  local dangling=false hb k t
  # After the `#`, a byte from 80 to FF counts as a blank (a pasted no-break space is invisible).
  esc_re="^[[:space:]]*#[${sp}]*[Ee][Ss][Cc][Aa][Pp][Ee][${sp}]*=[${sp}]*(.*[^${sp}])?[${sp}]*\$"
  syn_re="^[[:space:]]*#[${sp}]*[Ss][Yy][Nn][Tt][Aa][Xx][${sp}]*=[${sp}]*(.*[^${sp}])?[${sp}]*\$"
  cont_re='^(.*[^\\])?(\\+)[[:blank:]]*$'
  ctl_re='[[:cntrl:]]'
  [[ -r "${file}" ]] || return 1
  # tr: bash drops a NUL byte; a byte that is a control character is refused below.
  while IFS= read -r raw || [[ -n "${raw}" ]]; do
    n=$((n + 1))
    # Windows line ends: every CR at the end of a line goes, heredoc bodies included.
    while [[ "${raw}" == *$'\r' ]]; do raw="${raw%$'\r'}"; done
    # A word of a `<<` that was not taken as a heredoc, alone on a later line.
    t="${raw#"${raw%%[![:blank:]]*}"}" t="${t%"${t##*[![:blank:]]}"}"
    for k in "${!pend_w[@]}"; do
      if [[ -n "${pend_w[k]}" && "${t}" == "${pend_w[k]}" ]]; then
        first="${n}"; refuse "line ${pend_l[k]} has a << whose word <<${pend_w[k]} is not read as a heredoc here, but BuildKit may read it as one, and this line is that word: write the text without <<"
        pend_w[k]=""
      fi
    done
    # Inside a heredoc: the body is skipped up to its closing word (<<- strips leading tabs).
    if [[ ${#hd[@]} -gt 0 ]]; then
      w="${raw}"
      if [[ "${hd[0]:0:1}" == "-" ]]; then w="${w#"${w%%[!"${tab}"]*}"}"; fi
      if [[ "${w}" == "${hd[0]:1}" ]]; then hd=("${hd[@]:1}"); else net "${raw}" true; fi
      continue
    fi
    if [[ "${n}" -eq 1 ]]; then raw="${raw#"${bom}"}"; fi
    # A comment line (also inside a continued line) is dropped. Before the first instruction it may be a directive.
    if [[ "${raw}" =~ ^[[:blank:]]*# ]]; then
      if [[ "${instr_seen}" == false ]]; then
        if [[ "${raw}" =~ ${esc_re} ]]; then
          v="${BASH_REMATCH[1]}"
          first="${n}"
          if [[ "${v}" != "\\" ]]; then refuse "an escape directive other than the backslash is not read: remove the line, the backslash is the default"; fi
        elif [[ "${raw}" =~ ${syn_re} ]]; then
          v="${BASH_REMATCH[1]}"
          first="${n}"
          if [[ -z "${v}" ]]; then refuse "an empty syntax directive is not read: remove the line"; else printf '%s\t%s\t@%s\n' "${file}" "${n}" "${v}"; fi
        fi
      fi
      continue
    fi
    if [[ "${raw}" =~ ^[[:blank:]]*$ ]]; then continue; fi
    if [[ "${cont}" == false ]]; then first="${n}"; fi
    instr_seen=true
    if [[ "${raw//"${tab}"/}" =~ ${ctl_re} ]]; then refuse "a control character (CR, form feed, vertical tab, NUL) in an instruction line is not read: delete it"; fi
    # Outside a continuation a line starts with a letter after blanks (a comment and an empty line are handled above).
    if [[ "${raw}" =~ ^[[:blank:]]*[${hi}-$'\xff'] ]]; then
      refuse "a line that starts with a non-ASCII byte is not read: delete the invisible character, often a pasted no-break space"
    elif [[ "${cont}" == false && ! "${raw}" =~ ^[[:blank:]]*[A-Za-z] ]]; then
      refuse "an instruction line must start with a letter: fix or remove the line"
    fi
    # A continuation line is never skipped in silence: it may not look like a base image of its own.
    if [[ "${cont}" == true ]]; then net "${raw}"; fi
    # A FROM after a line that ends in a backslash or a backtick that was not taken as continued.
    if [[ "${cont}" == false && "${dangling}" == true && "${raw,,}" =~ ^[[:space:]${hi}-$'\xff']*from([^a-z]|$) ]]; then
      refuse "this FROM follows a line that ends in a backslash or a backtick that is not read as a continuation, and BuildKit may read it as one: end that line differently"
    fi
    dangling=false
    # Exactly one trailing backslash continues the line, without a space. Two or more do not.
    if [[ "${raw}" =~ ${cont_re} && "${#BASH_REMATCH[2]}" -eq 1 ]]; then
      joined+="${BASH_REMATCH[1]}"; cont=true; continue
    fi
    if [[ "${raw}" =~ [\\\`][[:space:]${hi}-$'\xff']*$ ]]; then dangling=true; fi
    full="${joined}${raw}"
    joined="" cont=false
    parse_instruction "${full}"
    read -r w0 _ <<<"${full}" || true
    hb="${#hd[@]}" w=""
    case "${w0,,}" in
      run | copy | add) w="${full}" ;;
      onbuild)
        w="${full#"${full%%[![:blank:]]*}"}" w="${w#*[[:blank:]]}"
        read -r w0 _ <<<"${w}" || true
        case "${w0,,}" in run | copy | add) ;; *) w="" ;; esac ;;
    esac
    if [[ -n "${w}" ]]; then scan_heredocs "${w}"; pend_words "${w}" "${hb}"; fi
  done < <(tr '\0' '\001' <"${file}")
  # The status of tr: if it died half way, the rest of the file was not read.
  wait "$!" || return 1
  if [[ "${cont}" == true ]]; then parse_instruction "${joined}"; fi
  if [[ ${#hd[@]} -gt 0 ]]; then first="${hd_line}"; refuse "<<${hd[0]:1} is read as a heredoc and no line ${hd[0]:1} follows: add the end line, or write the text without <<"; fi
  # A Dockerfile without any FROM names no image: that is an error, not a pass (unless a refusal already failed it).
  if [[ "${froms}" -eq 0 && "${refused}" == false ]]; then printf '%s\t%s\t?nofrom\n' "${file}" "${n}"; fi
}

# The leading --flags of FROM, COPY, ADD and RUN (the words of parse_instruction): a flag word must be ASCII and hold
# only whole quoted parts without a backslash; a quote or a backslash in a flag name, in the value of --from and
# --platform, and in the key or the from value of --mount is refused, and so is a second from key in one --mount.
check_flags() {
  local tok name val part key nfrom flag_re hi=$'\x80'
  local -a parts
  flag_re='^([^"'"'"'\\]|"[^"'"'"'\\]*"|'"'"'[^"'"'"'\\]*'"'"')*$'
  for tok in "${words[@]:1}"; do
    [[ "${tok}" == --* ]] || break
    name="${tok%%=*}" val=""
    if [[ "${tok}" == *=* ]]; then val="${tok#*=}"; fi
    if [[ "${tok}" =~ [${hi}-$'\xff'] ]]; then refuse "a flag with a non-ASCII byte is not read: delete the invisible character, often a pasted no-break space"; continue; fi
    if [[ ! "${tok}" =~ ${flag_re} ]]; then refuse "a flag with an open quote, a backslash or a quote inside a quote is not read: write the flag without quotes"; continue; fi
    if [[ "${name}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in a flag name is not read: write the flag name without quotes"; continue; fi
    case "${name,,}" in
      --from | --platform)
        if [[ "${val}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in the value of ${name,,} is not read: write the value without quotes"; fi ;;
      --mount)
        IFS=, read -r -a parts <<<"${val}" || true
        nfrom=0
        for part in "${parts[@]}"; do
          key="${part%%=*}"
          if [[ "${key}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in a --mount key is not read: write the key without quotes"; continue; fi
          if [[ "${key,,}" == from ]]; then
            nfrom=$((nfrom + 1))
            if [[ "${part}" =~ ${bad_re} ]]; then refuse "a quote or a backslash in the from value of --mount is not read: write the value without quotes"; fi
          fi
        done
        if [[ "${nfrom}" -gt 1 ]]; then refuse "a second from key in one --mount is not read: keep one from key"; fi ;;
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
  case "${words[0],,}" in
    add | arg | cmd | copy | entrypoint | env | expose | from | healthcheck | label | maintainer | onbuild | run | shell | stopsignal | user | volume | workdir) ;;
    *) refuse "the first word of this line is not an instruction: fix or remove the line"; return 0 ;;
  esac
  # Non-ASCII bytes: anywhere in FROM and ARG; at the start of a word up to the first word that is not a flag in the others.
  case "${words[0],,}" in
    from | arg)
      if [[ "${line}" =~ [$'\x80'-$'\xff'] ]]; then refuse "a non-ASCII byte in this ${words[0]^^} line is not read: delete the invisible character, often a pasted no-break space"; fi ;;
    run | copy | add | onbuild)
      for ((i = 1; i < ${#words[@]}; i++)); do
        if [[ "${words[i]}" =~ ^[$'\x80'-$'\xff'] ]]; then refuse "a word that starts with a non-ASCII byte is not read: delete the invisible character, often a pasted no-break space"; break; fi
        if [[ "${words[i]}" != --* && ( "${words[0],,}" != onbuild || i -gt 1 ) ]]; then break; fi
      done ;;
  esac
  if [[ "${words[0],,}" == onbuild ]]; then
    tok="${words[1]:-}"
    if [[ "${tok,,}" == from ]]; then refuse "ONBUILD FROM is not read: write the instruction into the child Dockerfile"; return 0; fi
    words=("${words[@]:1}") onbuild=true
    [[ ${#words[@]} -gt 0 ]] || return 0
  fi
  case "${words[0],,}" in from | run | copy | add) check_flags ;; esac
  if [[ "${onbuild}" == true ]]; then
    # Only a --from flag and a from key of --mount count here.
    for tok in "${words[@]:1}"; do
      [[ "${tok}" == --* ]] || break
      low="${tok,,}"
      if [[ "${low}" == --from || "${low}" == --from=* || ( "${low}" == --mount=* && ",${low#*=}," == *,from=* ) ]]; then
        refuse "ONBUILD with --from or a from key of --mount is not read: write the instruction into the child Dockerfile"; break
      fi
    done
    return 0
  fi
  case "${words[0],,}" in
    arg)
      # A default for TARGETARCH would let `FROM <stage>-${TARGETARCH}` (below) name something else.
      for tok in "${words[@]:1}"; do
        if [[ "${tok}" == TARGETARCH=* ]]; then
          printf '%s\t%s\t!%s\n' "${file}" "${first}" "${line}"
        elif [[ "${tok}" == *TARGETARCH=* ]]; then
          refuse "TARGETARCH= in an ARG is read only at the start of a word: write it as its own word"
        fi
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
      if [[ -n "${alias}" && ! "${alias}" =~ ^[a-z][a-z0-9_.-]*$ ]]; then refuse "a stage name must be letters, digits, _, . and -, starting with a letter: rename the stage"; alias=""; fi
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
    hint=""
    if [[ "${ref}" == '@'* ]]; then ref="${ref#@}"; hint=" (a # syntax= line: BuildKit pulls and runs this image to read the file; remove the line, BuildKit has the standard syntax built in)"; fi
    if [[ "${list}" == true ]]; then printf '%s\t%s\n' "${file}" "${ref}"; continue; fi
    if [[ ! "${ref}" =~ ^([^@]+)@sha256:[0-9a-f]{64}$ ]]; then fail "${file}:${num}: ${ref} is not pinned by digest${hint}"; continue; fi
    name="${BASH_REMATCH[1]}"
    if [[ ! "${name}" =~ ^[A-Za-z0-9._/:-]+$ ]]; then fail "${file}:${num}: ${ref} has a character an image name may not hold${hint}"; continue; fi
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
        1) fail "${file}:${num}: ${ref} is neither distroless nor listed in $(basename "${unsigned_file}"): classify it${hint}" ;;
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
