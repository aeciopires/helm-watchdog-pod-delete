#!/usr/bin/env bash
#-----------------------------------------------------------------------------------------
# Release helper of helm-watchdog-pod-delete.
#
# The file VERSION (root of the repository) is the single source of the chart version.
# CHANGELOG.md is the single source of the changes. Everything else is generated:
#
#   - Chart.yaml: version, artifacthub.io/prerelease, artifacthub.io/changes and
#     artifacthub.io/images (from appVersion and image.repository of values.yaml).
#   - CHANGELOG.md: the [Unreleased] section becomes "## [VERSION] - YYYY-MM-DD".
#
# Usage (normally through the Makefile):
#   scripts/release.sh bump <major|minor|patch|x.y.z>  # write a new version in VERSION
#   scripts/release.sh prepare                         # apply VERSION to Chart.yaml and CHANGELOG.md
#   scripts/release.sh changes [x.y.z]                 # print artifacthub.io/changes of a version
#   scripts/release.sh check [TAG]                     # fail if anything is out of sync
#
# Requires: bash, awk, yq v4 (mikefarah).
#-----------------------------------------------------------------------------------------
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHART_NAME="${CHART_NAME:-helm-watchdog-pod-delete}"
VERSION_FILE="${ROOT_DIR}/VERSION"
CHART_FILE="${ROOT_DIR}/charts/${CHART_NAME}/Chart.yaml"
VALUES_FILE="${ROOT_DIR}/charts/${CHART_NAME}/values.yaml"
CHANGELOG="${ROOT_DIR}/CHANGELOG.md"
SEMVER_REGEX='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'

fail() { echo "[FAIL] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }

read_version() {
  [[ -f "${VERSION_FILE}" ]] || fail "${VERSION_FILE} not found"
  local version
  version="$(tr -d '[:space:]' < "${VERSION_FILE}")"
  [[ "${version}" =~ ${SEMVER_REGEX} ]] || fail "VERSION '${version}' is not a valid SemVer 2.0.0"
  echo "${version}"
}

is_prerelease() { [[ "${1%%+*}" == *-* ]]; }

changelog_has_section() {
  grep -qF "## [${1}]" "${CHANGELOG}"
}

# Number of entries ("- ...") in the [Unreleased] section.
unreleased_entries() {
  awk '
    /^## \[Unreleased\]/ { in_section = 1; next }
    in_section && /^## \[/ { exit }
    in_section && /^- / { count++ }
    END { print count + 0 }' "${CHANGELOG}"
}

# Print artifacthub.io/changes (YAML list) generated from the CHANGELOG.md section of a version.
# Keep a Changelog headings are mapped to the kinds supported by Artifact Hub
# (https://artifacthub.io/docs/topics/annotations/helm/): added, changed, deprecated,
# removed, fixed and security. "Breaking changes" is mapped to "changed".
# Markdown (backticks and bold) is removed, because Artifact Hub shows plain text.
generate_changes() {
  local version="$1"
  changelog_has_section "${version}" || fail "CHANGELOG.md has no section '## [${version}]'"
  awk -v version="${version}" '
    function flush() {
      if (desc == "") return
      gsub(/`|\*\*/, "", desc)
      gsub(/\\/, "\\\\", desc)
      gsub(/"/, "\\\"", desc)
      printf "- kind: %s\n  description: \"%s\"\n", kind, desc
      desc = ""
    }
    index($0, "## [" version "]") == 1 { in_section = 1; next }
    !in_section { next }
    /^## \[/ { exit }
    /^### / {
      flush()
      heading = tolower(substr($0, 5))
      sub(/[[:space:]]+$/, "", heading)
      if (heading ~ /^(added|changed|deprecated|removed|fixed|security)$/) kind = heading
      else if (heading ~ /^breaking/) kind = "changed"
      else { printf "[FAIL] Unknown heading \"### %s\" in CHANGELOG.md section [%s]\n", substr($0, 5), version > "/dev/stderr"; failed = 1; exit 1 }
      next
    }
    /^- / {
      flush()
      if (kind == "") { printf "[FAIL] Entry without \"### <kind>\" heading in CHANGELOG.md section [%s]\n", version > "/dev/stderr"; failed = 1; exit 1 }
      desc = substr($0, 3)
      next
    }
    # Continuation lines (wrapped text or nested lists) are appended to the current entry.
    /^[[:space:]]+[^[:space:]]/ && desc != "" {
      line = $0
      sub(/^[[:space:]]+(- )?/, "", line)
      desc = desc " " line
      next
    }
    END { if (!failed) flush() }' "${CHANGELOG}"
}

expected_image() {
  local repository app_version
  repository="$(yq '.image.repository' "${VALUES_FILE}")"
  app_version="$(yq '.appVersion' "${CHART_FILE}")"
  # Images without registry are pulled from Docker Hub.
  [[ "${repository%%/*}" == *.* ]] || repository="docker.io/${repository}"
  echo "${repository}:${app_version}"
}

expected_images_annotation() {
  printf -- '- name: kubectl\n  image: %s\n' "$(expected_image)"
}

annotation() {
  KEY="$1" yq '.annotations[strenv(KEY)] // ""' "${CHART_FILE}"
}

cmd_bump() {
  local part="${1:-}" current major minor patch new
  current="$(read_version)"
  IFS=. read -r major minor patch <<< "${current%%[-+]*}"
  # A pre-release (e.g. 1.1.0-rc.1) is promoted to its stable version (1.1.0) when the
  # requested part is already the one that was bumped, as in "npm version".
  local pre=""
  if is_prerelease "${current}"; then pre="yes"; fi
  case "${part}" in
    major) if [[ -n "${pre}" && "${minor}" == 0 && "${patch}" == 0 ]]; then new="${major}.0.0"; else new="$((major + 1)).0.0"; fi ;;
    minor) if [[ -n "${pre}" && "${patch}" == 0 ]]; then new="${major}.${minor}.0"; else new="${major}.$((minor + 1)).0"; fi ;;
    patch) if [[ -n "${pre}" ]]; then new="${major}.${minor}.${patch}"; else new="${major}.${minor}.$((patch + 1))"; fi ;;
    "") fail "Usage: $0 bump <major|minor|patch|x.y.z>" ;;
    *) new="${part}" ;;
  esac
  [[ "${new}" =~ ${SEMVER_REGEX} ]] || fail "'${new}' is not a valid SemVer 2.0.0"
  echo "${new}" > "${VERSION_FILE}"
  info "VERSION: ${current} -> ${new}"
}

cmd_prepare() {
  local version today changes images prerelease
  version="$(read_version)"
  today="$(date -u +%Y-%m-%d)"

  # 1. CHANGELOG.md: [Unreleased] -> [VERSION]
  if changelog_has_section "${version}"; then
    info "CHANGELOG.md already has the section [${version}]"
    if [[ "$(unreleased_entries)" -gt 0 ]]; then
      info "[Unreleased] has entries that are NOT part of ${version}. Move them manually if needed."
    fi
  else
    [[ "$(unreleased_entries)" -gt 0 ]] \
      || fail "CHANGELOG.md has no section [${version}] and [Unreleased] is empty. Describe the changes in [Unreleased] first."
    local tmp
    tmp="$(mktemp)"
    awk -v header="## [${version}] - ${today}" '
      /^## \[Unreleased\]/ && !done { print; print ""; print header; done = 1; next }
      { print }' "${CHANGELOG}" > "${tmp}"
    cat "${tmp}" > "${CHANGELOG}"
    rm -f "${tmp}"
    info "CHANGELOG.md: [Unreleased] moved to [${version}] - ${today}"
  fi

  # 2. Chart.yaml
  changes="$(generate_changes "${version}")"
  [[ -n "${changes}" ]] || fail "CHANGELOG.md section [${version}] has no entries"
  images="$(expected_images_annotation)"
  if is_prerelease "${version}"; then prerelease="true"; else prerelease="false"; fi

  VERSION="${version}" CHANGES="${changes}"$'\n' IMAGES="${images}"$'\n' PRERELEASE="${prerelease}" yq -i '
    .version = strenv(VERSION) |
    .annotations["artifacthub.io/prerelease"] = strenv(PRERELEASE) |
    .annotations["artifacthub.io/prerelease"] style="double" |
    .annotations["artifacthub.io/images"] = strenv(IMAGES) |
    .annotations["artifacthub.io/images"] style="literal" |
    .annotations["artifacthub.io/changes"] = strenv(CHANGES) |
    .annotations["artifacthub.io/changes"] style="literal"
  ' "${CHART_FILE}"
  info "Chart.yaml: version=${version}, artifacthub.io/prerelease=${prerelease}, artifacthub.io/images and artifacthub.io/changes updated"
}

cmd_changes() {
  generate_changes "${1:-$(read_version)}"
}

cmd_check() {
  local tag="${1:-}" version chart_version errors=0
  version="$(read_version)"
  chart_version="$(yq '.version' "${CHART_FILE}")"

  # expect <ok message> <fail message> <command...>
  expect() {
    local ok="$1" ko="$2"
    shift 2
    if "$@"; then echo "[OK]   ${ok}"; else echo "[FAIL] ${ko}" >&2; errors=$((errors + 1)); fi
  }

  expect "Chart.yaml version ${chart_version} == VERSION" \
    "Chart.yaml version '${chart_version}' != VERSION '${version}' (run 'make release-prepare')" \
    test "${chart_version}" = "${version}"

  if [[ -n "${tag}" ]]; then
    expect "Tag ${tag} == VERSION" "Tag '${tag}' != VERSION '${version}'" \
      test "${tag}" = "${version}"
  fi

  if changelog_has_section "${version}"; then
    echo "[OK]   CHANGELOG.md has the section [${version}]"
    local expected current
    expected="$(generate_changes "${version}")"
    current="$(annotation artifacthub.io/changes)"
    expect "artifacthub.io/changes matches CHANGELOG.md [${version}]" \
      "artifacthub.io/changes is out of sync with CHANGELOG.md [${version}] (run 'make release-prepare')" \
      test "${current%$'\n'}" = "${expected}"
  else
    echo "[FAIL] CHANGELOG.md has no section '## [${version}]' (run 'make release-prepare')" >&2
    errors=$((errors + 1))
  fi

  local prerelease="false"
  if is_prerelease "${version}"; then prerelease="true"; fi
  expect "artifacthub.io/prerelease is ${prerelease}" \
    "artifacthub.io/prerelease must be '${prerelease}' (run 'make release-prepare')" \
    test "$(annotation artifacthub.io/prerelease)" = "${prerelease}"

  local images
  images="$(expected_images_annotation)"
  expect "artifacthub.io/images is $(expected_image)" \
    "artifacthub.io/images must be $(expected_image) (run 'make release-prepare')" \
    test "$(annotation artifacthub.io/images)" = "${images%$'\n'}"

  [[ "${errors}" -eq 0 ]] || fail "${errors} check(s) failed"
  echo "[OK] Version ${version}${tag:+ (tag ${tag})} is ready to be released"
}

main() {
  local command="${1:-}"
  shift || true
  case "${command}" in
    bump) cmd_bump "$@" ;;
    prepare) cmd_prepare "$@" ;;
    changes) cmd_changes "$@" ;;
    check) cmd_check "$@" ;;
    *) fail "Usage: $0 <bump|prepare|changes|check> [args]" ;;
  esac
}

main "$@"
