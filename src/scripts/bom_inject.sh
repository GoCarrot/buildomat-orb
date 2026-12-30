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

# Adds bom_collect.sh ($BOM_COLLECTOR) to the packer template, just above its last cleanup,
# so an image reports what's installed without its repo doing anything.

# BEGIN ExpandVars (copies kept identical by spec/expand_vars_spec.rb)
# Expands $NAME and ${NAME} from the environment and nothing else: no command
# execution, quoting, globbing or word splitting, so a param value is data.
ExpandVars() {
  local rest="$1" out="" name
  # shellcheck disable=SC2016 # a regex, not a shell expansion
  local re='\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))'
  while [[ "${rest}" =~ ${re} ]]; do
    name="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
    out="${out}${rest%%"${BASH_REMATCH[0]}"*}${!name:-}"
    rest="${rest#*"${BASH_REMATCH[0]}"}"
  done
  printf '%s' "${out}${rest}"
}
# END ExpandVars

SetupEnv() {
  I_PATH=$(ExpandVars "${I_PATH}")
  BOM_WORK_DIR="${BOM_WORK_DIR:-/tmp/teak-orb-bom}"

  echo "I_PATH"="${I_PATH}"
}

# Every image template has this comment above its last cleanup, which deletes the login user.
CLEANUP_COMMENT='# Clean up the server so we can pretend'

Fail() {
  echo "bom: $1" >&2
  exit 1
}

# $1 is the file to write. source.name is packer's to expand.
Provisioners() {
  cat >"$1" <<EOF
  # Added by teak/buildomat: collect this image's BOM.
  provisioner "shell" {
    script          = "${BOM_WORK_DIR}/collect.sh"
    execute_command = "sudo bash '{{ .Path }}'"
  }

  provisioner "file" {
    source      = "/tmp/teak-bom.tar.gz"
    destination = "${BOM_WORK_DIR}/images/\${source.name}.tar.gz"
    direction   = "download"
  }

  provisioner "shell" {
    inline = ["sudo rm -rf /tmp/teak-bom /tmp/teak-bom.tar.gz"]
  }

EOF
}

BomInject() {
  local templates file count matches=0 template=""
  if [[ -d "${I_PATH}" ]]; then
    templates=("${I_PATH}"/*.pkr.hcl)
  else
    templates=("${I_PATH}")
  fi
  [[ -f "${templates[0]}" ]] || Fail "no packer template at ${I_PATH}"
  rm -rf "${BOM_WORK_DIR}"

  # A surrogate build's running instance is the builder, not the image, so there's nothing to read.
  if grep -qE '^[[:space:]]*source[[:space:]]+"amazon-ebssurrogate"' "${templates[@]}"; then
    echo "bom: ${I_PATH} is an amazon-ebssurrogate build, so no BOM"
    return 0
  fi

  for file in "${templates[@]}"; do
    count=$(grep -cF -- "${CLEANUP_COMMENT}" "${file}" || true)
    matches=$((matches + count))
    [[ "${count}" -eq 0 ]] || template="${file}"
  done
  [[ "${matches}" -eq 1 ]] || Fail "want one '${CLEANUP_COMMENT}' comment in ${I_PATH}, found ${matches}"
  grep -qE '^[[:space:]]*post-processor[[:space:]]+"manifest"' "${templates[@]}" ||
    Fail "${I_PATH} has no manifest post-processor, which names the AMI the BOM belongs to"

  mkdir -p "${BOM_WORK_DIR}"
  printf '%s\n' "${BOM_COLLECTOR}" >"${BOM_WORK_DIR}/collect.sh"
  Provisioners "${BOM_WORK_DIR}/provisioners.hcl"
  awk -v block="${BOM_WORK_DIR}/provisioners.hcl" -v comment="${CLEANUP_COMMENT}" '
    index($0, comment) { while ((getline line < block) > 0) print line }
    { print }
  ' "${template}" >"${BOM_WORK_DIR}/template.pkr.hcl"
  # cat, not mv: a template may be a symlink.
  cat "${BOM_WORK_DIR}/template.pkr.hcl" >"${template}"
  echo "bom: added the collector to ${template}"
}

if [[ -z "${BUILDOMAT_SOURCE_ONLY:-}" ]]; then
  SetupEnv
  BomInject
fi
