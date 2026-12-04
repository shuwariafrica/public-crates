#!/usr/bin/env bash
# Targets: bash 5.3 on ubuntu-26.04 and Git Bash on windows-2025-vs2026, run in a project's
# workspace. Runs `cargo semver-checks` over the workspace's publishable crates that crates.io
# holds a version of, each against the project's own release of the version cargo semver-checks
# would choose from crates.io's index: the tag v<version>, fetched from the project and verified as
# crate-admit verifies a release's tag, compared by --baseline-rev at its commit. The baseline is
# built from the tag's tree, so crates.io is never asked to resolve the project's own crates, and a
# release is compared with as soon as it is tagged. Names in the run's summary each crate it skips
# for having no version to compare with.
#   semver-checks.sh <projects.json> <repository>
# Environment: GIT_BASE, the server the project is fetched from; GITHUB_STEP_SUMMARY.
# Needs cargo, git, gpg, jq and curl, and keys/ beside projects.json. Exits with cargo
# semver-checks' status; 1 when crates.io's index or the project cannot be read, or the release's
# tag or its commit's abbreviation is refused.
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH

die() {
  printf 'semver-checks: %s\n' "$1" >&2
  exit 1
}

# jq's key for a semantic version's precedence (SemVer 2.0.0, section 11): numbers compare as
# numbers, a version with a pre-release sorts before the same without, numeric identifiers before
# alphanumeric ones. Build metadata is ignored.
readonly SEMVER_JQ='
  def semver: capture("^(?<ma>0|[1-9][0-9]*)\\.(?<mi>0|[1-9][0-9]*)\\.(?<pa>0|[1-9][0-9]*)(-(?<pre>[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*))?(\\+[0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*)?$")
    | [(.ma | tonumber), (.mi | tonumber), (.pa | tonumber),
       (if .pre == null then [1] else [0] + [.pre | split(".")[] | if test("^[0-9]+$") then [0, tonumber] else [1, .] end] end)];
'

# The crate's file in crates.io's sparse index (cargo's registry index format).
index_path() {
  local name=${1,,}
  case ${#name} in
    1) printf '1/%s\n' "${name}" ;;
    2) printf '2/%s\n' "${name}" ;;
    3) printf '3/%s/%s\n' "${name:0:1}" "${name}" ;;
    *) printf '%s/%s/%s\n' "${name:0:2}" "${name:2:2}" "${name}" ;;
  esac
}

# The crate's index file, one JSON line per published version; nothing where crates.io holds none.
# Any answer but 200 or 404 is an index not read.
index_file() {
  local path status body=${WORK}/index
  path=$(index_path "$1")
  status=$(curl --silent --show-error --output "${body}" --write-out '%{http_code}' "https://index.crates.io/${path}")
  case ${status} in
    200) cat -- "${body}" ;;
    404) ;;
    *) die "crates.io index answered ${status} for $1" ;;
  esac
}

# baseline <current version>, the index file on standard input: the version cargo semver-checks
# chooses as its baseline, the highest at or below the current one that is neither yanked nor a
# pre-release, else the highest at or below it. Nothing where none is.
baseline() {
  jq -b -r -n --arg current "$1" "${SEMVER_JQ}"'
    ($current | semver) as $c
    | [inputs | {vers, yanked, key: (.vers | semver)} | select(.key <= $c)] | sort_by(.key)
    | ((map(select(.key[3] == [1] and (.yanked | not))) | last) // last) | .vers // empty'
}

# The project's tag signers' certificates from keys/, alone, in the run's own home; each must hold
# its own fingerprint.
keyring() {
  local keys=$1 signers signer listed
  # Made private at its making: on Windows, setting the mode after it fails.
  (umask 077 && mkdir -- "${GNUPGHOME}")
  printf 'weak-digest SHA1\n' >"${GNUPGHOME}/gpg.conf"
  signers=$(jq -b -r '.tag_signers[]' <<<"${PROJECT}")
  [[ -n ${signers} ]] || die "the project lists no tag signer"
  while IFS= read -r signer; do
    [[ ${signer} =~ ^[0-9A-F]{40}$ ]] || die "the tag signer ${signer} is not a v4 fingerprint"
    [[ -f ${keys}/${signer}.asc ]] || die "public-crates holds no keys/${signer}.asc"
    gpg --batch --quiet --import "${keys}/${signer}.asc" 2>/dev/null || die "keys/${signer}.asc does not import"
    listed=$(gpg --batch --with-colons --list-keys -- "${signer}" 2>/dev/null || true) # absent is answered below
    listed=$(awk -F: '$1 == "pub" {want = 1; next} $1 == "fpr" && want {print $10; want = 0}' <<<"${listed}")
    grep -qxF -- "${signer}" <<<"${listed}" || die "keys/${signer}.asc holds no certificate of ${signer}"
  done <<<"${signers}"
}

# release <tag>: the tag fetched from the project into refs/semver-baseline/<tag>, verified, and its
# commit printed. The tag object's header, git's own (`object`, `type`, `tag` in that order, each
# once, up to the first empty line), names the tag and a commit; it is signed once, and gpg's
# status for it holds a GOODSIG and a VALIDSIG whose primary is one of the project's tag signers.
release() {
  local tag=$1 ref=refs/semver-baseline/$1 answer rc=0 kind object text header first named fields
  local markers offset status signatures result validsig signer primary signers commit
  local -a parts
  answer=$(git fetch --quiet --no-tags --depth=1 -- "${GIT_BASE}/${REPOSITORY}" "+refs/tags/${tag}:${ref}" 2>&1) || rc=$?
  ((rc == 0)) || die "the release's tag ${tag} cannot be fetched from ${REPOSITORY}: ${answer//$'\n'/ }"
  kind=$(git cat-file -t "${ref}")
  [[ ${kind} == tag ]] || die "${tag} names a ${kind}, not a signed tag object"
  object=$(git rev-parse "${ref}")
  text=$(git cat-file tag "${object}")
  header=$(sed -n '/^$/q;p' <<<"${text}")
  first=$(sed -n 1p <<<"${header}")
  [[ ${first} =~ ^object\ ([0-9a-f]{40})$ ]] || die "${tag}'s header is not git's"
  commit=${BASH_REMATCH[1]}
  kind=$(sed -n '2s/^type //p' <<<"${header}")
  named=$(sed -n '3s/^tag //p' <<<"${header}")
  fields=$(grep -cE '^(object|type|tag) ' <<<"${header}" || true) # 0 is answered below
  if [[ -z ${kind} || -z ${named} ]] || ((fields != 3)); then
    die "${tag}'s header is not git's"
  fi
  [[ ${named} == "${tag}" ]] || die "the tag object fetched as ${tag} is ${named}"
  [[ ${kind} == commit ]] || die "${tag} tags a ${kind}"
  # git takes the signature from the last line that opens one of the forms it knows.
  markers=$(grep -E '^-----BEGIN (PGP SIGNATURE|PGP MESSAGE|SIGNED MESSAGE|SSH SIGNATURE)-----' <<<"${text}" || true) # none when unsigned
  [[ -n ${markers} ]] || die "${tag} is not signed"
  [[ ${markers##*$'\n'} == -----BEGIN\ PGP* ]] || die "${tag}'s signature is not one OpenPGP signature"
  # Split where git splits it, at the last line that opens a signature, and checked by this run's
  # own gpg and home: on Windows, git hands the gpg it starts a home it cannot read. gpg's status is
  # the verdict, since its exit is 0 for a key since expired.
  git cat-file tag "${object}" >"${WORK}/tag"
  offset=$(LC_ALL=C grep -b -E '^-----BEGIN (PGP SIGNATURE|PGP MESSAGE|SIGNED MESSAGE|SSH SIGNATURE)-----' "${WORK}/tag" | tail -n 1)
  offset=${offset%%:*}
  head -c "${offset}" "${WORK}/tag" >"${WORK}/tag.payload"
  tail -c "+$((offset + 1))" "${WORK}/tag" >"${WORK}/tag.sig"
  answer=$(gpg --batch --keyid-format=long --status-fd=1 --verify "${WORK}/tag.sig" "${WORK}/tag.payload" 2>&1 || true)
  status=$(grep '^\[GNUPG:\] ' <<<"${answer}" || true) # none when gpg did not run
  [[ -n ${status} ]] || die "gpg gave no status for ${tag}'s signature: ${answer//$'\n'/ }"
  signatures=$(grep -c '^\[GNUPG:\] NEWSIG' <<<"${status}" || true) # 0 is answered here
  ((signatures == 1)) || die "${tag}'s signature is not one OpenPGP signature"
  # Neither line is there for a signature gpg cannot parse, and VALIDSIG only where it verifies.
  result=$(grep -m1 -E '^\[GNUPG:\] (GOODSIG|EXPSIG|EXPKEYSIG|REVKEYSIG|BADSIG|ERRSIG) ' <<<"${status}" || true)
  validsig=$(grep -m1 '^\[GNUPG:\] VALIDSIG ' <<<"${status}" || true)
  read -ra parts <<<"${validsig}"
  signer=${parts[2]:-}
  primary=${parts[11]:-}
  read -ra parts <<<"${result}"
  case ${parts[1]:-} in
    ERRSIG)
      # ERRSIG <key id> <algorithm> <hash> <class> <time> <code> [<fingerprint>]; code 9 is no key.
      [[ ${parts[7]:-} != 9 ]] || die "no tag signer of the project made ${tag}'s signature (issuer ${parts[8]:-${parts[2]:-}})"
      die "${tag}'s signature by ${parts[8]:-${parts[2]:-}} is refused: gpg cannot check it (code ${parts[7]:-}, hash algorithm ${parts[4]:-})"
      ;;
    BADSIG) die "${tag}'s signature by ${parts[2]:-} does not verify" ;;
    GOODSIG) ;;
    EXPSIG) die "${tag}'s signature by ${signer} has expired" ;;
    EXPKEYSIG) die "${signer}, which signed ${tag}, has expired" ;;
    REVKEYSIG) die "${signer}, which signed ${tag}, is revoked" ;;
    *) die "${tag}'s signature is not one OpenPGP signature" ;;
  esac
  ! grep -q '^\[GNUPG:\] KEYREVOKED' <<<"${status}" || die "${signer}, which signed ${tag}, is revoked"
  signers=$(jq -b -r '.tag_signers[]' <<<"${PROJECT}")
  if [[ -z ${primary} ]] || ! grep -qxF -- "${primary}" <<<"${signers}"; then
    die "${primary:-${signer}}, which signed ${tag}, is not one of the project's tag signers"
  fi
  printf '%s\n' "${commit}"
}

# handed <commit>: the verified commit as cargo semver-checks is handed it, twelve characters long,
# since it names each baseline's build directory after the revision as given and Windows' linker
# refuses a path past 260 characters. Refused unless it names that commit in this repository: git
# takes a ref of that name before the abbreviation.
handed() {
  local commit=$1 short=${1:0:12} named rc=0
  named=$(git rev-parse --verify --quiet "${short}^{commit}" 2>/dev/null) || rc=$?
  if ((rc != 0)) || [[ ${named} != "${commit}" ]]; then
    die "${short} does not name ${commit} alone in this repository"
  fi
  printf '%s\n' "${short}"
}

cleanup() {
  local ref
  for ref in "${REFS[@]}"; do
    git update-ref -d "${ref}" 2>/dev/null || true # gone already is the state wanted
  done
  gpgconf --homedir "${GNUPGHOME}" --kill all 2>/dev/null || true # no agent was started
  rm -rf -- "${WORK}"
}

main() {
  (($# == 2)) || die "usage: semver-checks.sh <projects.json> <repository>"
  local catalogue=$1 summary=${GITHUB_STEP_SUMMARY:-/dev/null} metadata lines name version index chosen commit rev base
  local status=0
  local -a crates=() args=() versions=() names=()
  local -A groups=()
  REPOSITORY=$2
  [[ -n ${GIT_BASE:-} ]] || die "GIT_BASE names no server to fetch the project from"
  PROJECT=$(jq -b -c --arg repository "${REPOSITORY}" '[.projects[] | select(.repository == $repository)]
    | if length == 1 then .[0] else error("\(length) projects are \($repository)") end' "${catalogue}") ||
    die "projects.json holds no one project ${REPOSITORY}"
  REFS=()
  # cargo semver-checks builds each baseline beneath the target directory, so the run gives it one
  # with a short path of its own: under RUNNER_TEMP where a runner gives one, whose Windows form
  # (D:\a\_temp) Git Bash's own paths do not take.
  base=${RUNNER_TEMP:-}
  if [[ -n ${base} ]]; then
    if command -v cygpath >/dev/null 2>&1; then
      base=$(cygpath -u "${base}")
    fi
    WORK=$(mktemp -d -p "${base}")
  else
    WORK=$(mktemp -d)
  fi
  export GNUPGHOME=${WORK}/gnupg
  trap '((BASHPID == '"${BASHPID}"')) && cleanup' EXIT
  metadata=$(cargo metadata --no-deps --locked --format-version 1)
  # -b: a Windows jq ends each line with CRLF otherwise, and the CR stays in the value it reads.
  lines=$(jq -b -r '.workspace_members as $members | .packages[]
    | select(.id as $id | $members | index($id))
    | select(.publish == null or (.publish | index("crates-io")))
    | "\(.name) \(.version)"' <<<"${metadata}")
  [[ -z "${lines}" ]] || mapfile -t crates <<<"${lines}"
  for name in "${crates[@]}"; do
    version=${name#* }
    name=${name%% *}
    index=$(index_file "${name}")
    chosen=
    [[ -z ${index} ]] || chosen=$(baseline "${version}" <<<"${index}")
    if [[ -n ${chosen} ]]; then
      [[ -v groups[${chosen}] ]] || versions+=("${chosen}")
      groups[${chosen}]+=" ${name}"
    elif [[ -z ${index} ]]; then
      printf 'cargo semver-checks: %s skipped, no version of it on crates.io\n' "${name}" | tee -a "${summary}"
    else
      printf 'cargo semver-checks: %s skipped, no version of it on crates.io at or below %s\n' "${name}" "${version}" |
        tee -a "${summary}"
    fi
  done
  if ((${#versions[@]} == 0)); then
    printf 'cargo semver-checks: no crate of the workspace has a version on crates.io to compare with\n' | tee -a "${summary}"
    return 0
  fi
  keyring "$(dirname -- "${catalogue}")/keys"
  for version in "${versions[@]}"; do
    REFS+=("refs/semver-baseline/v${version}")
    commit=$(release "v${version}")
    rev=$(handed "${commit}")
    args=()
    read -ra names <<<"${groups[${version}]}"
    for name in "${names[@]}"; do
      args+=(--package "${name}")
    done
    printf '+ cargo semver-checks %s --baseline-rev %s (v%s)\n' "${args[*]}" "${rev}" "${version}"
    CARGO_TARGET_DIR=${WORK}/target cargo semver-checks "${args[@]}" --baseline-rev "${rev}" || status=$?
  done
  return "${status}"
}

if ! (return 0 2>/dev/null); then
  main "$@"
  exit
fi
