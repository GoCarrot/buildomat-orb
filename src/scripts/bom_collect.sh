#!/usr/bin/env bash

# Copyright 2026 Teak.io, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Runs as root on the image packer is building (bom_inject.sh adds it to the template).
# Writes what's installed to $BOM_OUT and tars it for packer to download.

SetupEnv() {
  # Prefixes every path read. Empty on a real image; specs point it at a fake one.
  BOM_ROOT="${BOM_ROOT:-}"
  BOM_OUT="${BOM_OUT:-/tmp/teak-bom}"
}

Fail() {
  echo "bom: $1" >&2
  exit 1
}

CollectDebian() {
  dpkg-query --show >"${BOM_OUT}/debian_packages.txt"
  # shellcheck disable=SC2016 # a dpkg format, not a shell expansion
  dpkg-query --show -f '${source:Package}\t${source:Version}\n' | sort -u >"${BOM_OUT}/debian_source_packages.txt"
  [[ -s "${BOM_OUT}/debian_packages.txt" ]] || Fail "no Debian packages listed"
}

# Services are running, so directories can vanish mid-walk. find says so, walks on and exits 1,
# which mustn't fail the build.
ScanImage() {
  find "${BOM_ROOT:-/}" -xdev "$@" || true
}

# Every directory with gems installed in it: each has a specifications/ dir. One inside
# another's installed gems is a fixture that gem ships, not something installed.
GemHomes() {
  local homes home other
  homes=$(ScanImage -type f -path '*/specifications/*.gemspec' | sed 's#/specifications/.*##' | sort -u)
  while IFS= read -r home; do
    while IFS= read -r other; do
      [[ "${home}" != "${other}/gems/"* && "${home}" != "${other}/bundler/gems/"* ]] || continue 2
    done <<<"${homes}"
    printf '%s\n' "${home}"
  done <<<"${homes}"
}

# Read off disk: `gem list` adds the default gems of the Ruby running it to whatever home it's pointed at.
CollectGems() {
  local homes home spec
  homes=$(GemHomes)
  while IFS= read -r home; do
    [[ -n "${home}" ]] || continue
    echo "# ${home#"${BOM_ROOT}"}"
    for spec in "${home}"/specifications/*.gemspec "${home}"/specifications/default/*.gemspec; do
      [[ -e "${spec}" ]] || continue
      spec="${spec#"${home}/specifications/"}"
      echo "${spec%.gemspec}"
    done
  done <<<"${homes}" >"${BOM_OUT}/gems.txt"
  grep -qv '^#' "${BOM_OUT}/gems.txt" || Fail "no gems listed"
}

# Debian's own Ruby, without ruby-bundler, only has a versioned name (bundle3.3).
BundleCommand() {
  command -v bundle || compgen -c bundle | grep -E '^bundle[0-9.]+$' | head -n 1
}

# `gem list` doesn't see git sourced gems, so ask each app's bundle too.
CollectBundles() {
  local lock app bundle
  for lock in "${BOM_ROOT}"/srv/*/Gemfile.lock; do
    [[ -f "${lock}" ]] || continue
    app="${lock%/Gemfile.lock}"
    bundle=$(BundleCommand) || Fail "no bundle command for ${app#"${BOM_ROOT}"}"
    echo "# ${app#"${BOM_ROOT}"}"
    (cd "${app}" && "${bundle}" list </dev/null)
  done >"${BOM_OUT}/bundle.txt"
}

CollectRubies() {
  local ruby version
  for ruby in /usr/local/bin/ruby /usr/bin/ruby; do
    [[ -x "${BOM_ROOT}${ruby}" ]] || continue
    version=$("${BOM_ROOT}${ruby}" -e 'print RUBY_VERSION' </dev/null)
    echo "${ruby} ${version}"
  done >"${BOM_OUT}/ruby_versions.txt"
}

# Node from nvm. Debian's is in the package list already.
CollectNodes() {
  local dir
  ScanImage -type d -path '*/.nvm/versions/node/v*' -prune | while IFS= read -r dir; do
    echo "${dir#"${BOM_ROOT}"}/bin/node ${dir##*/v}"
  done >"${BOM_OUT}/node_versions.txt"
}

BomCollect() {
  # The ssh user has to be able to download what root writes.
  umask 022
  rm -rf "${BOM_OUT}" "${BOM_OUT}.tar.gz"
  mkdir -p "${BOM_OUT}"

  CollectDebian
  CollectGems
  CollectBundles
  CollectRubies
  CollectNodes

  tar -C "${BOM_OUT}" -czf "${BOM_OUT}.tar.gz" .
}

if [[ -z "${BUILDOMAT_SOURCE_ONLY:-}" ]]; then
  set -euo pipefail
  SetupEnv
  BomCollect
fi
