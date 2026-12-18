#!/usr/bin/env bash

QUERY_RESULT_SIZE=200
EXTENSION_FILE=${EXTENSION_FILE:=/config/approved-extensions.json}

function checkLocalVSX() {
  local count=0

  echo "Waiting for OpenVSX server..."
  until ovsx search hello > /dev/null 2>&1
  do
    echo "  ...not ready, retrying in 5s"
    if [[ ${count} -ge 60 ]]
    then
      echo "OpenVSX Server is not available"
      exit 1
    fi
    sleep 5
    count=$(( ${count} + 1 ))
  done
  echo "OpenVSX server is ready"
}

function createNamespace() {
  local namespace=${1}
  local check_namespace=$(curl -sLS "${OVSX_REGISTRY_URL}/api/${namespace}" -H 'accept: application/json' | jq -c '. | has("error")')
  if [[ ${check_namespace} == "true" ]]
  then
    ovsx create-namespace ${namespace}
  fi
}

function publishExtension() {
  local vsix_file=${1}
  ovsx publish --skip-duplicate ${WORK_DIR}/${vsix_file}
}

function downloadExtension() {

  local url=${1}
  local fileName=${2}
  local namespace=${3}

  echo "Downloading: ${url}"
  curl -sL "${url}" -o "${WORK_DIR}/${fileName}"
  if [[ -n "${CACHE_DIR}" ]]
  then
    mv ${WORK_DIR}/${fileName} ${CACHE_DIR}
  else
    createNamespace ${namespace}
    publishExtension ${fileName}
  fi
}

function checkVersionCompatibility() {
  local min_ver=${1}
  
  # Convert version strings to arrays, handling missing parts
  IFS='.' read -ra MIN_VER_PARTS <<< "${min_ver}"
  IFS='.' read -ra VSCODE_VER_PARTS <<< "${VSCODE_VERSION}"
  
  # Pad arrays to at least 3 elements with zeros
  while [[ ${#MIN_VER_PARTS[@]} -lt 3 ]]; do
    MIN_VER_PARTS+=("0")
  done
  while [[ ${#VSCODE_VER_PARTS[@]} -lt 3 ]]; do
    VSCODE_VER_PARTS+=("0")
  done
  
  # Compare each part numerically
  if [[ ${VSCODE_VER_PARTS[0]} -gt ${MIN_VER_PARTS[0]} ]]; then
    echo "true"
    return 0
  elif [[ ${VSCODE_VER_PARTS[0]} -eq ${MIN_VER_PARTS[0]} ]]; then
    if [[ ${VSCODE_VER_PARTS[1]} -gt ${MIN_VER_PARTS[1]} ]]; then
      echo "true"
      return 0
    elif [[ ${VSCODE_VER_PARTS[1]} -eq ${MIN_VER_PARTS[1]} ]]; then
      if [[ ${VSCODE_VER_PARTS[2]} -ge ${MIN_VER_PARTS[2]} ]]; then
        echo "true"
        return 0
      fi
    fi
  fi
  echo "false"
}

function getCompatibleRelease() {
  local ext_id=${1}
  local results=0
  local index=0
  local offset=0
  local num_releases=0
  local total_available=0

  while [[ ${num_releases} == 0 ]]
  do
    local ext_data=$(curl -X GET "https://open-vsx.org/api/v2/-/query?extensionId=${ext_id}&includeAllVersions=true&targetPlatform=${ARCH}&size=${QUERY_RESULT_SIZE}&offset=${offset}" -H 'accept: application/json')
    total_available=$(echo "${ext_data}" | jq -r '.totalSize')
    results=$(echo "${ext_data}" | jq -r '.totalSize')
    if [[ ${results} -eq 0 ]]
    then
      ext_data=$(curl -X GET "https://open-vsx.org/api/v2/-/query?extensionId=${ext_id}&includeAllVersions=true&targetPlatform=universal&size=${QUERY_RESULT_SIZE}&offset=${offset}" -H 'accept: application/json')
      total_available=$(echo "${ext_data}" | jq -r '.totalSize')
      results=$(echo "${ext_data}" | jq -r '.totalSize')
      if [[ ${results} -eq 0 ]]
      then
        echo "not-found"
        return 1
      fi
    fi

    # Check if we've exhausted all results without finding stable releases
    if [[ ${offset} -ge ${total_available} ]]
    then
      echo "no-stable-release-found"
      return 1
    fi

    ext_data=$(echo "${ext_data}" | jq -c '.extensions[] | select(.preRelease==false)')
    num_releases=$(echo "${ext_data}" | jq -c -s '. | length')
    offset=$(( ${offset} + ${QUERY_RESULT_SIZE} ))
  done
  while [[ ${index} -lt ${num_releases} ]]
  do
    vscode_min_ver=$(echo "${ext_data}" | jq -c -s ".[${index}]" | jq -r '.engines.vscode' | sed 's/\^//g')
    if [[ ${vscode_min_ver} == "*" ]]
    then
      ext_compat=$(echo "${ext_data}" | jq -c -s ".[${index}]")
      break
    fi
    # Handle common version specifiers by taking just the version number
    vscode_min_ver=$(echo ${vscode_min_ver} | sed -E 's/[<>=~^].*//')
    # If after stripping we have nothing, it was just a specifier like "^"
    if [[ -z ${vscode_min_ver} ]]; then
      vscode_min_ver="0.0.0"
    fi
    compatible=$(checkVersionCompatibility ${vscode_min_ver})
    if [[ ${compatible} == "true" ]]
    then
      ext_compat=$(echo "${ext_data}" | jq -c -s ".[${index}]")
      break
    fi
    index=$(( ${index} + 1 ))
  done
  echo "${ext_compat}"
}

function getReleaseForExtension() {
  local ext_id=${1}
  local pinned_version=$(jq -r --arg id "${ext_id}" '.extensions[] | select(.id == $id) | .version // empty' ${EXTENSION_FILE})

  if [[ -n "${pinned_version}" ]]
  then
    local ext_data=$(curl -X GET "https://open-vsx.org/api/v2/-/query?extensionId=${ext_id}&targetPlatform=${ARCH}&extensionVersion=${pinned_version}&offset=0" -H 'accept: application/json')
    local count=$(echo "${ext_data}" | jq -r '.totalSize')
    if [[ ${count} -eq 0 ]]
    then
      ext_data=$(curl -X GET "https://open-vsx.org/api/v2/-/query?extensionId=${ext_id}&targetPlatform=universal&extensionVersion=${pinned_version}&offset=0" -H 'accept: application/json')
      count=$(echo "${ext_data}" | jq -s '. | length')
      if [[ ${count} -eq 0 ]]
      then
        echo "not-found"
        return 1
      fi
    fi
    echo "${ext_data}" | jq -c ".extensions.[0]"
  else
    getCompatibleRelease ${ext_id}
  fi
}

function fetchDependencies() {
  local ext_release="${1}"
  local index=0

  num_deps=$(echo "${ext_release}" | jq '.dependencies | length')
  while [[ ${index} -lt ${num_deps} ]]
  do
    dep_namespace=$(echo "${ext_release}" | jq -r ".dependencies[${index}].namespace")
    dep_extension=$(echo "${ext_release}" | jq -r ".dependencies[${index}].extension")
    dep_id="${dep_namespace}.${dep_extension}"
    dep_release=$(getReleaseForExtension ${dep_id})
    dep_url=$(echo "${dep_release}" | jq -r '.files.download')
    downloadExtension ${dep_url} ${dep_id//./-}.vsix $(echo ${dep_id} | cut -d"." -f1)
    index=$(( ${index} + 1 ))
  done
}

if [[ ! -n "${CACHE_DIR}" ]]
then
  checkLocalVSX
fi
WORK_DIR=$(mktemp -d)
VSCODE_VERSION=$(jq -r ".vscode" ${EXTENSION_FILE})
ARCH=$(jq -r '.architecture' ${EXTENSION_FILE})
index=0
num_ext=$(jq -r '.extensions | length' ${EXTENSION_FILE})
count=0

while [[ ${index} -lt ${num_ext} ]]
do
  ext_id=$(jq -r ".extensions[${index}].id" ${EXTENSION_FILE})
  has_url=$(jq ".extensions[${index}] | has(\"url\")" ${EXTENSION_FILE})
  if [[ ${has_url} == "true" ]]
  then
    ext_url=$(jq -r ".extensions[${index}].url" ${EXTENSION_FILE})
    downloadExtension ${ext_url} ${ext_id//./-}.vsix $(echo ${ext_id} | cut -d"." -f1)
    continue
  fi
  ext_release=$(getReleaseForExtension ${ext_id})
  if [[ ${ext_release} == "not-found" ]]
  then
    echo "ERROR: Extension ${ext_id} not found"
    continue
  fi
  fetchDependencies "${ext_release}"
  ext_url=$(echo "${ext_release}" | jq -r '.files.download')
  downloadExtension ${ext_url} ${ext_id//./-}.vsix $(echo ${ext_id} | cut -d"." -f1)
  index=$(( ${index} + 1 ))
done
rm -rf ${WORK_DIR}
