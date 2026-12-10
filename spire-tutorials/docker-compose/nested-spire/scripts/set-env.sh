#!/bin/bash

set -e

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PARENT_DIR="$(dirname "$DIR")"

# only one set-env.sh / clean-env.sh at a time: two concurrent runs regenerate
# the certificates under each other and root-agent attestation fails
exec 9>"${PARENT_DIR}/.env.lock"
if ! flock -n 9; then
    echo "another set-env.sh or clean-env.sh is running in ${PARENT_DIR}; wait for it to finish" >&2
    exit 1
fi

norm=$(tput sgr0) || true
green=$(tput setaf 2) || true
red=$(tput setaf 1) || true
bold=$(tput bold) || true


timestamp() {
    date -u "+[%Y-%m-%dT%H:%M:%SZ]"
}

log() {
    echo "${bold}$(timestamp) $*${norm}"
}

setup() {
    # Generates certs
    go run "${DIR}/gencerts.go" "$@"
}

fingerprint() {
	# calculate the SHA1 digest of the DER bytes of the certificate using the
	# "coreutils" output format (`-r`) to provide uniform output from
	# `openssl sha1` on macOS and linux.
	openssl x509 -in "$1" -outform DER | openssl sha1 -r | awk '{print $1}'
}

check-entry-is-propagated() {
  # Check at most 30 times that the agent has successfully synced down the workload entry.
  # Wait one second between checks.
  log "Checking registration entry is propagated..."
  for ((i=1;i<=30;i++)); do
      if docker compose -f "${PARENT_DIR}"/docker-compose.yaml logs $1 | grep -qe "$2"; then
          log "${green}Entry is propagated.${nn}"
          return 0
      fi
      sleep 1
  done

  log "${red}timed out waiting for the entry to be progagated to the agent${norm}"
  exit 1
}

check-server-is-ready() {
  # Check at most 30 times that the agent has successfully synced down the workload entry.
  # Wait one second between checks.
  log "Checking server is ready..."
  for ((i=1;i<=30;i++)); do
      # healthcheck instead of grepping docker logs: nestedA-server logs to a file
      if docker compose -f "${PARENT_DIR}"/docker-compose.yaml exec -T $1 /opt/spire/bin/spire-server healthcheck >/dev/null 2>&1; then
          log "${green}Server is ready.${nn}"
          return 0
      fi
      sleep 1
  done

  log "${red}timed out waiting for the entry to be progagated to the agent${norm}"
  exit 1
}

# create a shared folder for root agent socket to be accessed by nestedA and nestedB servers
mkdir -p "${PARENT_DIR}"/sharedRootSocket


# Starts root SPIRE deployment
log "Generate certificates for the root SPIRE deployment"
setup "${PARENT_DIR}"/root/server "${PARENT_DIR}"/root/agent

log "Start root server"
docker compose -f "${PARENT_DIR}"/docker-compose.yaml up -d root-server

check-server-is-ready root-server

log "bootstrapping root-agent."
docker compose -f "${PARENT_DIR}"/docker-compose.yaml exec -T root-server /opt/spire/bin/spire-server bundle show > "${PARENT_DIR}"/root/agent/bootstrap.crt

log "Start root agent"
docker compose -f "${PARENT_DIR}"/docker-compose.yaml up -d root-agent

# Creates registration entries for the nested servers
# The intermediate CA lifetime of nestedA is set here, on the root side:
# the root server signs nestedA's CA with this entry's X509-SVID TTL
# (default 1h). 172800 s = 48 h (project assumption, report section 4.3).
INTERMEDIATE_TTL=${INTERMEDIATE_TTL:-172800}
log "creating nestedA downstream registration entry (intermediate CA TTL ${INTERMEDIATE_TTL}s)..."
docker compose -f "${PARENT_DIR}"/docker-compose.yaml exec -T root-server \
    /opt/spire/bin/spire-server entry create \
    -parentID "spiffe://example.org/spire/agent/x509pop/$(fingerprint "${PARENT_DIR}"/root/agent/agent.crt.pem)" \
    -spiffeID "spiffe://example.org/nestedA" \
    -selector "docker:label:org.example.name:nestedA-server" \
    -x509SVIDTTL "${INTERMEDIATE_TTL}" \
    -downstream

check-entry-is-propagated root-agent spiffe://example.org/nestedA


# Starts nestedA SPIRE deployment
log "Generate certificates for the nestedA deployment"
setup "${PARENT_DIR}"/nestedA/server "${PARENT_DIR}"/nestedA/agent{1..7}

# admin socket + log file shared with smt-manager (written by the server's uid 1000)
mkdir -p "${PARENT_DIR}"/nestedA/server-api "${PARENT_DIR}"/nestedA/server-log
chmod 777 "${PARENT_DIR}"/nestedA/server-api "${PARENT_DIR}"/nestedA/server-log
rm -f "${PARENT_DIR}"/nestedA/server-log/server.log

log "Starting nestedA-server.."
docker compose -f "${PARENT_DIR}"/docker-compose.yaml up -d nestedA-server

check-server-is-ready nestedA-server

log "bootstrapping nestedA agent..."
docker compose -f "${PARENT_DIR}"/docker-compose.yaml exec -T nestedA-server /opt/spire/bin/spire-server bundle show > "${PARENT_DIR}"/nestedA/agent1/bootstrap.crt
for i in 2 3 4 5 6 7; do
  cp "${PARENT_DIR}"/nestedA/agent1/bootstrap.crt "${PARENT_DIR}"/nestedA/agent$i/
done

log "Starting nestedA-agent..."
  docker compose -f "${PARENT_DIR}"/docker-compose.yaml up -d nestedA-agent1 nestedA-agent2 nestedA-agent3 nestedA-agent4 nestedA-agent5 nestedA-agent6 nestedA-agent7


# nestedB deployment is disabled (compose profile "nestedB")


# Certs are regenerated above, so workload entries must be recreated every time
bash "${DIR}"/create-workload-registration-entries.sh

# SMT revocation: smt-manager on the Leader, satnode1..7 on the members
SAT_DIR="$(cd "${PARENT_DIR}/../../.." && pwd)/sat-revocation"
log "Building SMT revocation binaries (${SAT_DIR})"
( cd "${SAT_DIR}" && CGO_ENABLED=0 go build -o bin/ ./cmd/smt-manager ./cmd/satnode )
mkdir -p "${PARENT_DIR}"/smt "${PARENT_DIR}"/telemetry "${PARENT_DIR}"/smt-state
chmod 777 "${PARENT_DIR}"/telemetry
chmod 700 "${PARENT_DIR}"/smt-state
rm -f "${PARENT_DIR}"/telemetry/*.json
# new Leader key and CA: the saved tree of a previous deployment does not apply
# (smt-manager would ignore it anyway, it is bound to the Leader key)
rm -f "${PARENT_DIR}"/smt-state/*
"${SAT_DIR}"/bin/smt-manager keygen "${PARENT_DIR}"/smt
# trust bundle the Leader uses to verify registered SVIDs
cp "${PARENT_DIR}"/nestedA/agent1/bootstrap.crt "${PARENT_DIR}"/smt/bundle.pem

log "Starting smt-manager (Leader)..."
docker compose -f "${PARENT_DIR}"/docker-compose.yaml up -d smt-manager
log "Starting satnode1..7 (member satellites)..."
docker compose -f "${PARENT_DIR}"/docker-compose.yaml up -d satnode1 satnode2 satnode3 satnode4 satnode5 satnode6 satnode7
