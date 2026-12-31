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

# After a packer build: uploads each AMI's BOM, which is whatever the image build left in
# manifests/bom/<arch>/ beside the template, and tags the AMI with where it went.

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
  I_BOM_ROLE_PARAM_NAME=$(ExpandVars "${I_BOM_ROLE_PARAM_NAME}")
  I_BOM_BUCKET_PARAM_NAME=$(ExpandVars "${I_BOM_BUCKET_PARAM_NAME}")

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

# Switches to the role that may write BOMs and tag AMIs. The role's ARN and the bucket's name are
# SSM parameters under the build account's prefix. By default that's the role packer built as.
# The template has to build in the account var's build_account_canonical_slug names: only an AMI's
# owner may write its shared tags.
AssumeBomRole() {
  local slug account prefix role credentials
  slug=$(PackerVar build_account_canonical_slug)
  account=$(SsmValue "/omat/account_registry/${slug}")
  prefix=$(jq -er .prefix <<<"${account}")
  role=$(SsmValue "${prefix}/roles/${I_BOM_ROLE_PARAM_NAME}")
  BOM_BUCKET=$(SsmValue "${prefix}/${I_BOM_BUCKET_PARAM_NAME}")

  credentials=$(aws sts assume-role --region "${REGION}" --role-arn "${role}" --role-session-name teak-orb-bom --query Credentials --output json)
  AWS_ACCESS_KEY_ID=$(jq -er .AccessKeyId <<<"${credentials}")
  AWS_SECRET_ACCESS_KEY=$(jq -er .SecretAccessKey <<<"${credentials}")
  AWS_SESSION_TOKEN=$(jq -er .SessionToken <<<"${credentials}")
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
}

BomPublish() {
  local dir boms manifest amis ami_region ami arch url missing="" found=()

  dir="${I_PATH}"
  [[ -d "${dir}" ]] || dir=$(dirname "${dir}")
  boms="${dir}/manifests/bom"
  # A directory with no file in it would upload nothing and still get its AMI tagged.
  for arch in "${boms}"/*/; do
    [[ -d "${arch}" && -n "$(find "${arch}" -type f -print -quit)" ]] || continue
    found+=("$(basename "${arch}")")
  done
  # Before anything else: an image that collects no BOM yet needs no manifest and no AWS access.
  if [[ ${#found[@]} -eq 0 ]]; then
    ! Enforcing || Fail "the build left no BOM in ${boms}"
    echo "bom: nothing to publish"
    return 0
  fi

  manifest="${dir}/manifests/packer-manifest.json"
  [[ -f "${manifest}" ]] || Fail "no ${manifest}, so no AMI to publish for"
  # artifact_id is region:ami, comma separated when an AMI is copied to other regions.
  amis=$(jq -r '.builds[] | .custom_data.arch as $arch | .artifact_id | split(",")[] | split(":") + [$arch] | join(" ")' "${manifest}")
  [[ -n "${amis}" ]] || Fail "no AMI in ${manifest}"
  # A BOM that no AMI can take is misnamed, so that fails whatever enforce_bom says.
  for arch in "${found[@]}"; do
    [[ "${amis}"$'\n' == *" ${arch}"$'\n'* ]] || Fail "no AMI for manifests/bom/${arch} in ${manifest}"
  done

  REGION=$(PackerVar region)
  AssumeBomRole

  while read -r ami_region ami arch; do
    if [[ " ${found[*]} " != *" ${arch} "* ]]; then
      echo "bom: no BOM for ${ami} (${arch})"
      missing="${missing} ${ami}"
      continue
    fi
    url="s3://${BOM_BUCKET}/${ami}/"
    aws s3 cp --recursive --region "${REGION}" "${boms}/${arch}" "${url}" </dev/null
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
