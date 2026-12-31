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

# After a packer build: uploads each AMI's BOM (what the image build left at
# manifests/bom/debian_<arch>.tar.gz beside the template, plus the repo's lockfiles and audit
# ignores) and tags the AMI with where it went.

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
  I_VAR=$(ExpandVars "${I_VAR}")
  I_ENFORCE_BOM=$(ExpandVars "${I_ENFORCE_BOM}")
  BOM_WORK_DIR="${BOM_WORK_DIR:-/tmp/teak-orb-bom}"

  echo "I_PATH"="${I_PATH}"
}

Fail() {
  echo "bom: $1" >&2
  exit 1
}

# CircleCI may hand over a boolean parameter as true or 1.
Enforcing() {
  [[ "${I_ENFORCE_BOM}" == "true" || "${I_ENFORCE_BOM}" == "1" ]]
}

PackerVar() {
  local vars var
  IFS=$',\n' read -r -d '' -a vars <<<"${I_VAR}" || true
  for var in "${vars[@]}"; do
    if [[ "${var}" == "$1="* ]]; then
      printf '%s' "${var#*=}"
      return 0
    fi
  done
  Fail "no $1 in the var parameter"
}

SsmValue() {
  aws ssm get-parameter --region "${REGION}" --name "$1" --query Parameter.Value --output text
}

# Looked up the way the templates do it, then switched to the role packer built as: only it
# may write BOMs and tag AMIs.
AssumePackerRole() {
  local slug account prefix role credentials
  slug=$(PackerVar build_account_canonical_slug)
  account=$(SsmValue "/omat/account_registry/${slug}")
  prefix=$(jq -er .prefix <<<"${account}")
  role=$(SsmValue "${prefix}/roles/packer")
  BOM_BUCKET=$(SsmValue "${prefix}/config/ServerImages/bom_bucket")

  credentials=$(aws sts assume-role --region "${REGION}" --role-arn "${role}" --role-session-name teak-orb-bom --query Credentials --output json)
  AWS_ACCESS_KEY_ID=$(jq -er .AccessKeyId <<<"${credentials}")
  AWS_SECRET_ACCESS_KEY=$(jq -er .SecretAccessKey <<<"${credentials}")
  AWS_SESSION_TOKEN=$(jq -er .SessionToken <<<"${credentials}")
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
}

# Found by name at the checkout root only: deeper lockfiles belong to tooling and vendored code.
CollectRepo() {
  local root file
  root=$(git rev-parse --show-toplevel)
  mkdir -p "$1"
  for file in Gemfile.lock yarn.lock package-lock.json .bundler-audit.yml .yarnrc.yml; do
    [[ ! -f "${root}/${file}" ]] || cp "${root}/${file}" "$1/"
  done
  # Carrot keeps its yarn audit ignores in package.json's scripts.
  if [[ -f "$1/yarn.lock" || -f "$1/package-lock.json" ]]; then
    [[ ! -f "${root}/package.json" ]] || cp "${root}/package.json" "$1/"
  fi
  StripCredentials "$1"
}

# Some lockfiles name a package server as https://<token>@host.
StripCredentials() {
  local file
  for file in "$1"/* "$1"/.[!.]*; do
    [[ -f "${file}" ]] || continue
    # A value on the line below its key would survive the delete.
    ! grep -qE "npmAuth(Token|Ident)[\"']?[[:space:]]*:[[:space:]]*([|>][0-9+-]*)?[[:space:]]*(#.*)?\$" "${file}" ||
      Fail "a credential in ${file##*/} isn't on its key's line"
    sed -E -e "s#(https?://)[^/@[:space:]\"']+@#\1#g" -e '/npmAuth(Token|Ident)/d' "${file}" >"${file}.clean"
    mv "${file}.clean" "${file}"
    ! grep -qE "https?://[^/[:space:]\"']*@" "${file}" || Fail "a credential survived in ${file##*/}"
  done
}

BomPublish() {
  local dir tarballs manifest amis ami_region ami arch tarball stage url missing=""

  dir="${I_PATH}"
  [[ -d "${dir}" ]] || dir=$(dirname "${dir}")
  # Before anything else: an image that collects no BOM yet needs no manifest and no AWS access.
  tarballs=("${dir}"/manifests/bom/debian_*.tar.gz)
  if [[ ! -f "${tarballs[0]}" ]]; then
    ! Enforcing || Fail "the build left no BOM in ${dir}/manifests/bom"
    echo "bom: nothing to publish"
    return 0
  fi

  manifest="${dir}/manifests/packer-manifest.json"
  [[ -f "${manifest}" ]] || Fail "no ${manifest}, so no AMI to publish for"
  # artifact_id is region:ami, comma separated when an AMI is copied to other regions.
  amis=$(jq -r '.builds[] | .custom_data.arch as $arch | .artifact_id | split(",")[] | split(":") + [$arch] | join(" ")' "${manifest}")
  [[ -n "${amis}" ]] || Fail "no AMI in ${manifest}"
  # A BOM that no AMI can take is misnamed, so that fails whatever enforce_bom says.
  for tarball in "${tarballs[@]}"; do
    arch="${tarball##*/debian_}"
    arch="${arch%.tar.gz}"
    [[ "${amis}"$'\n' == *" ${arch}"$'\n'* ]] || Fail "no AMI for ${tarball##*/} in ${manifest}"
  done

  REGION=$(PackerVar region)
  AssumePackerRole
  rm -rf "${BOM_WORK_DIR}/repo" "${BOM_WORK_DIR}/publish"
  CollectRepo "${BOM_WORK_DIR}/repo"

  while read -r ami_region ami arch; do
    tarball="${dir}/manifests/bom/debian_${arch}.tar.gz"
    if [[ ! -f "${tarball}" ]]; then
      echo "bom: no BOM for ${ami} (${arch})"
      missing="${missing} ${ami}"
      continue
    fi
    stage="${BOM_WORK_DIR}/publish/${ami}"
    mkdir -p "${stage}"
    tar -xzf "${tarball}" -C "${stage}"
    cp -R "${BOM_WORK_DIR}/repo" "${stage}/repo"
    url="s3://${BOM_BUCKET}/${ami}/"
    aws s3 cp --recursive --region "${REGION}" "${stage}" "${url}" </dev/null
    # Tagged last, so a tag means the BOM is there.
    aws ec2 create-tags --region "${ami_region}" --resources "${ami}" --tags "Key=ec2:SharedTag/Bom,Value=${url}" </dev/null
  done <<<"${amis}"

  # Failed only now, so the AMIs that do have one still get theirs.
  [[ -z "${missing}" ]] || ! Enforcing || Fail "these have no BOM:${missing}"
}

if [[ -z "${BUILDOMAT_SOURCE_ONLY:-}" ]]; then
  set -euo pipefail
  SetupEnv
  BomPublish
fi
