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

# Waits for every AppConfig deployment a terraform apply started. Terraform only
# starts them, and AppConfig can still roll one back while it bakes.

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
  I_PLAN_PATH=$(ExpandVars "${I_PLAN_PATH}")
  I_PLAN=$(ExpandVars "${I_PLAN}")
  I_WORKSPACE=$(ExpandVars "${I_WORKSPACE}")

  echo "I_PATH=${I_PATH}"
  echo "I_PLAN_PATH=${I_PLAN_PATH}"
  echo "I_PLAN=${I_PLAN}"
  echo "I_WORKSPACE=${I_WORKSPACE}"
}

# Sets DEPLOYMENTS to one tab separated line per deployment the apply started:
# address, ARN, application id, environment id, deployment number.
# `show -json` output holds secrets in plaintext, so it only ever goes to jq.
FindDeployments() {
  local planned
  planned=$(~/terraform/terraform -chdir="${I_PATH}" show -json "${I_PLAN_PATH}/${I_PLAN}" |
    jq -c '[.resource_changes[]?
            | select(.type == "aws_appconfig_deployment" and .mode == "managed" and (.change.actions | index("create")))
            | .address]')

  DEPLOYMENTS=""
  if [[ "${planned}" == "[]" ]]; then
    return
  fi

  DEPLOYMENTS=$(~/terraform/terraform -chdir="${I_PATH}" show -json |
    jq -r --argjson planned "${planned}" '
      [.. | objects | select(.type? == "aws_appconfig_deployment" and has("values") and .deposed_key == null)] as $found
      | $planned[] as $address
      | ($found | map(select(.address == $address)) | first) as $resource
      | if $resource == null then "\($address) is in the plan but not in state\n" | halt_error(1) else . end
      | $resource.values
      | [$address, .arn, .application_id, .environment_id, .deployment_number]
      | @tsv')
}

# The deployments live in the account terraform assumed into, so take the same
# route there: account registry -> <prefix>/roles/admin. A workspace with no
# registry entry has no role to assume.
AssumeWorkspaceRole() {
  if [[ -z "${I_WORKSPACE}" ]]; then
    return
  fi

  local registry registry_err prefix="" role_arn credentials
  registry_err=$(mktemp)
  if registry=$(aws ssm get-parameter --name "/omat/account_registry/${I_WORKSPACE}" --output text --query Parameter.Value 2>"${registry_err}"); then
    prefix=$(echo "${registry}" | jq -r '.prefix // empty')
  elif ! grep -q ParameterNotFound "${registry_err}"; then
    cat "${registry_err}" >&2
    rm -f "${registry_err}"
    exit 1
  fi
  rm -f "${registry_err}"

  if [[ -z "${prefix}" ]]; then
    echo "No account registry prefix for ${I_WORKSPACE}, using the current credentials"
    return
  fi

  role_arn=$(aws ssm get-parameter --name "${prefix}/roles/admin" --output text --query Parameter.Value)
  echo "Assuming role ${role_arn}"
  credentials=$(aws sts assume-role --role-arn "${role_arn}" --role-session-name appconfig-wait --output json)
  AWS_ACCESS_KEY_ID=$(echo "${credentials}" | jq -r '.Credentials.AccessKeyId')
  AWS_SECRET_ACCESS_KEY=$(echo "${credentials}" | jq -r '.Credentials.SecretAccessKey')
  AWS_SESSION_TOKEN=$(echo "${credentials}" | jq -r '.Credentials.SessionToken')
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
}

# Splits a DEPLOYMENTS line into address, app, environment, number, region and name.
ReadDeployment() {
  local arn
  IFS=$'\t' read -r address arn app environment number <<<"$1"
  region=$(echo "${arn}" | cut -d: -f4)
  name="${address} (application ${app}, environment ${environment}, deployment ${number}, ${region})"
}

# Prints a line for every answer, which also keeps CircleCI from killing the
# step for being quiet.
WaitForDeployments() {
  local pending=() waiting line address app environment number region name state
  local rolled_back=() unsettled=0 failed_rounds=0 round_failed start=${SECONDS}

  while IFS= read -r line; do
    pending+=("${line}")
  done <<<"${DEPLOYMENTS}"

  while true; do
    waiting=()
    round_failed=0
    for line in "${pending[@]}"; do
      ReadDeployment "${line}"
      if ! state=$(aws appconfig get-deployment --region "${region}" --application-id "${app}" --environment-id "${environment}" \
                     --deployment-number "${number}" --query State --output text); then
        round_failed=1
        waiting+=("${line}")
        continue
      fi

      case "${state}" in
        COMPLETE)
          echo "[OK] ${name}: ${state}"
          ;;
        ROLLING_BACK | ROLLED_BACK | REVERTED)
          echo "[FAIL] ${name}: ${state}"
          rolled_back+=("${address}")
          ;;
        *)
          echo "[WAIT] ${name}: ${state}"
          waiting+=("${line}")
          ;;
      esac
    done

    if [[ ${#waiting[@]} -eq 0 ]]; then
      break
    fi
    pending=("${waiting[@]}")

    failed_rounds=$((round_failed ? failed_rounds + 1 : 0))
    if [[ ${failed_rounds} -ge 3 ]]; then
      echo "[FAIL] get-deployment failed 3 times in a row, the state of these deployments is unknown:"
      printf '%s\n' "${pending[@]}" | cut -f1
      unsettled=1
      break
    fi

    if [[ $((SECONDS - start)) -ge ${I_TIMEOUT_SECONDS} ]]; then
      for line in "${pending[@]}"; do
        ReadDeployment "${line}"
        echo "[FAIL] ${name}: not settled after ${I_TIMEOUT_SECONDS}s"
      done
      unsettled=1
      break
    fi

    sleep "${I_POLL_SECONDS}"
  done

  if [[ ${#rolled_back[@]} -ne 0 ]]; then
    # The provider keeps a rolled-back deployment in state, so a later plan is clean.
    echo "AppConfig rolled these back. Terraform won't redeploy them unless the next plan or apply has:"
    printf " -replace='%s'\n" "${rolled_back[@]}"
    exit 1
  fi

  if [[ ${unsettled} -ne 0 ]]; then
    exit 1
  fi
}

if [[ -z "${BUILDOMAT_SOURCE_ONLY:-}" ]]; then
  SetupEnv
  FindDeployments
  if [[ -z "${DEPLOYMENTS}" ]]; then
    echo "No AppConfig deployments in this apply"
  else
    # Terraform's provider region is also where it reads the account registry.
    AWS_REGION=$(echo "${DEPLOYMENTS}" | head -n 1 | cut -f2 | cut -d: -f4)
    export AWS_REGION
    AssumeWorkspaceRole
    WaitForDeployments
  fi
fi
