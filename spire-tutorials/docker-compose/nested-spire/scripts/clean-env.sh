#!/bin/bash

set -e

PARENT_DIR="$(dirname "$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )")"

norm=$(tput sgr0) || true
green=$(tput setaf 2) || true

# same lock as set-env.sh: never clean while an environment is being built
exec 9>"${PARENT_DIR}/.env.lock"
if ! flock -n 9; then
    echo "set-env.sh or clean-env.sh is running in ${PARENT_DIR}; wait for it to finish" >&2
    exit 1
fi

# -v also removes the agents' data volumes: set-env.sh creates a new CA every
# time, so Agent-SVIDs from a previous run must not be reused
docker compose -f "${PARENT_DIR}"/docker-compose.yaml down -v
# the Leader's saved tree belongs to this deployment's key and CA
rm -f "${PARENT_DIR}"/smt-state/*

echo "${green}Cleaning completed.${norm}"
