#!/usr/bin/env bash

# Copyright 2023 Teak.io, Inc.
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
  I_OUT_LOG=$(ExpandVars "${I_OUT_LOG}")
  I_OUT_PATH=$(ExpandVars "${I_OUT_PATH}")
  I_PATH=$(ExpandVars "${I_PATH}")
  I_ONLY=$(ExpandVars "${I_ONLY}")
  I_EXCEPT=$(ExpandVars "${I_EXCEPT}")
  I_VAR=$(ExpandVars "${I_VAR}")
  I_PACKER_LOG=$(ExpandVars "${I_PACKER_LOG}")

  echo "I_OUT_LOG"="${I_OUT_LOG}"
  echo "I_OUT_PATH"="${I_OUT_PATH}"
  echo "I_PATH"="${I_PATH}"
  echo "I_ONLY"="${I_ONLY}"
  echo "I_EXCEPT"="${I_EXCEPT}"
  echo "I_VAR"="${I_VAR}"
  echo "I_PACKER_LOG"="${I_PACKER_LOG}"
}

# Reruns in another zone, at most this many times, when AWS has no capacity.
MAX_ZONE_RERUNS=3

# Sets build_args for `packer build`. $1 overrides I_ONLY (a rerun builds only what failed).
BuildArgs() {
  build_args=(-color=false -timestamp-ui)

  if [[ -n "$1" ]]; then
    build_args+=("-only=$1")
  fi

  if [[ -n "${I_EXCEPT}" ]]; then
    build_args+=("-except=${I_EXCEPT}")
  fi

  if [[ -n "${I_VAR}" ]]; then
    local vars var
    IFS=$',\n' read -r -d '' -a vars <<<"${I_VAR}" || true
    for var in "${vars[@]}"; do
      [[ -n "${var}" ]] || continue
      build_args+=(-var "${var}")
    done
  fi
}

# Runs packer with build_args, teeing to the build log and to the run log $2. $1 is the
# comma separated zones a rerun may use, empty for the first run. Returns packer's exit code.
RunPacker() {
  local zone_csv="$1" run_log="$2"
  # What built the image, for the BOM, under names that don't say which CI it was. Templates and roles read
  # these, not CIRCLE_*.
  local envs=("PACKER_LOG=${I_PACKER_LOG}"
    "BOM_BUILD_SERVICE=${CIRCLE_PROJECT_REPONAME-}"
    "BOM_BUILD_BRANCH=${CIRCLE_BRANCH-}"
    "BOM_BUILD_COMMIT=${CIRCLE_SHA1-}")

  # CircleCI doesn't render the args into the log for a script step; print them.
  printf 'packer build'
  printf ' %q' "${build_args[@]}" "${I_PATH}"
  printf '\n'

  if [[ -n "${zone_csv}" ]]; then
    envs+=("PKR_VAR_availability_zone=${zone_csv}")
    echo "PKR_VAR_availability_zone=${zone_csv}"
  fi

  env "${envs[@]}" ~/packer/packer build "${build_args[@]}" "${I_PATH}" | tee -a "${I_OUT_PATH}/${I_OUT_LOG}" "${run_log}"
  return "${PIPESTATUS[0]}"
}

# Prints each AWS zone name (us-east-1b) found in $1, one per line.
ExtractZones() {
  grep -oE '[a-z]{2}-[a-z]+-[0-9][a-z]' <<<"$1" || true
}

# $1 minus $2, as newline separated lists.
ListMinus() {
  local zone out=""
  while IFS= read -r zone; do
    [[ -n "${zone}" ]] || continue
    printf '%s\n' "$2" | grep -qxF -- "${zone}" || out+="${zone}"$'\n'
  done <<<"$1"
  printf '%s' "${out}"
}

# Reads the failed builds out of a packer run log. Sets:
#   failed_builds   names, newline separated
#   all_capacity    1 if packer ran to the end with no error but failed builds, all of them InsufficientInstanceCapacity
#   round_requested zones that failed this run
#   round_listed    zones AWS says have capacity
#   round_ice       the first capacity error text
ParseFailures() {
  local line name err
  local re="Build '([^']+)' errored after [^:]+: (.*)$"
  failed_builds="" all_capacity=1 round_requested="" round_listed="" round_ice=""
  while IFS= read -r line; do
    [[ "${line}" =~ ${re} ]] || continue
    name="${BASH_REMATCH[1]}"
    err="${BASH_REMATCH[2]}"
    failed_builds+="${name}"$'\n'
    if [[ "${err}" != *InsufficientInstanceCapacity* ]]; then
      all_capacity=0
      continue
    fi
    [[ -n "${round_ice}" ]] || round_ice="${err}"
    if [[ "${err}" =~ you\ requested\ \(([^\)]*)\) ]]; then
      round_requested+="$(ExtractZones "${BASH_REMATCH[1]}")"$'\n'
    fi
    if [[ "${err}" == *"choosing "* ]]; then
      round_listed+="$(ExtractZones "${err#*choosing }")"$'\n'
    fi
  done <"$1"
  [[ -n "${failed_builds}" ]] || all_capacity=0
  # A build that never started prints no "errored after" line, so only trust a run that finished cleanly.
  grep -q '^==> Wait completed' "$1" || all_capacity=0
  ! grep -q '^Error:' "$1" || all_capacity=0
}

# On InsufficientInstanceCapacity alone, rerun just the failed builds with the zones AWS says have
# capacity. The template filters its subnets by that variable, so zones without a Packer subnet drop out.
PackerBuild() {
  # The publish step reads these, so an earlier build's mustn't be taken for this one's. Cleared
  # before the first run only: a zone rerun keeps what the other builds left.
  local template_dir="${I_PATH}"
  [[ -d "${template_dir}" ]] || template_dir=$(dirname "${template_dir}")
  rm -f "${template_dir}/manifests/packer-manifest.json"
  rm -rf "${template_dir}/manifests/bom"

  mkdir -p "${I_OUT_PATH}"
  : >"${I_OUT_PATH}/${I_OUT_LOG}"

  local run_log reruns=0 rc zone_csv="" failed_ever="" last_ice="" candidates region first
  run_log="$(mktemp)"

  BuildArgs "${I_ONLY}"
  while true; do
    rc=0
    : >"${run_log}"
    RunPacker "${zone_csv}" "${run_log}" || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
      rm -f "${run_log}"
      return 0
    fi

    ParseFailures "${run_log}"
    [[ -z "${round_ice}" ]] || last_ice="${round_ice}"

    if [[ "${all_capacity}" -ne 1 ]]; then
      if [[ "${reruns}" -gt 0 ]]; then
        echo "packer-build: giving up after ${reruns} zone rerun(s): the rerun failed for a reason other than capacity"
        [[ -z "${last_ice}" ]] || echo "packer-build: last capacity error: ${last_ice}"
      fi
      rm -f "${run_log}"
      return "${rc}"
    fi

    failed_ever="$(printf '%s\n%s\n' "${failed_ever}" "${round_requested}" | sed '/^$/d' | sort -u)"
    # With no zone list in the error, any other zone of the region will do.
    candidates="${round_listed}"
    if [[ -z "${candidates}" ]]; then
      first="$(printf '%s\n' "${round_requested}" | sed -n '1p')"
      if [[ -n "${first}" ]]; then
        region="${first%?}"
        candidates="$(printf '%s\n' "${region}"{a,b,c,d,e,f})"
      fi
    fi
    candidates="$(printf '%s\n%s\n' "${candidates}" "${failed_ever}" | sed '/^$/d' | sort -u)"
    candidates="$(ListMinus "${candidates}" "${round_requested}")"

    if [[ "${reruns}" -ge "${MAX_ZONE_RERUNS}" || -z "${candidates}" ]]; then
      if [[ "${reruns}" -ge "${MAX_ZONE_RERUNS}" ]]; then
        echo "packer-build: giving up after ${reruns} zone rerun(s): out of reruns"
      else
        echo "packer-build: giving up after ${reruns} zone rerun(s): no other zone to try"
      fi
      echo "packer-build: last capacity error: ${last_ice}"
      rm -f "${run_log}"
      return "${rc}"
    fi

    reruns=$((reruns + 1))
    zone_csv="$(printf '%s\n' "${candidates}" | paste -sd, -)"
    echo "packer-build: capacity error, rerun ${reruns}/${MAX_ZONE_RERUNS} of $(printf '%s' "${failed_builds}" | paste -sd, -) in ${zone_csv}"
    BuildArgs "$(printf '%s' "${failed_builds}" | paste -sd, -)"
  done
}

if [[ -z "${BUILDOMAT_SOURCE_ONLY:-}" ]]; then
  SetupEnv
  PackerBuild
fi
