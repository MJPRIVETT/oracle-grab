#!/usr/bin/env bash
# One attempt to get the free Oracle Ampere server (run every 30 minutes by .github/workflows/get-oracle-server.yml).
# Johannesburg's free Ampere capacity is often full ("Out of host capacity"); this keeps knocking until a slot opens.
#
# Each attempt: stop if a market-pulse server already exists; find (or create, the first time) a public network;
# find the newest Ubuntu 24.04 image for Ampere; try 2 cores / 12 GB, then 1 core / 6 GB. On success: open web ports
# 80 and 443, send a phone alert with the IP address, and print GRABBED=yes so the workflow switches itself off.
# Needs the OCI CLI already configured (the workflow writes ~/.oci/config from repo secrets) and key.pub.
set -uo pipefail

NAME=market-pulse
TEN=$(awk -F= '/^tenancy/{gsub(/ /,"",$2); print $2}' ~/.oci/config)
COMP="$TEN"            # the root compartment
SHAPE=VM.Standard.A1.Flex
say() { echo "$(date -u '+%F %T') $*"; }
notify() {
  [ -n "${NTFY_TOPIC:-}" ] && curl -fsS -H "Title: $1" -H "Priority: high" -d "$2" "https://ntfy.sh/$NTFY_TOPIC" >/dev/null || true
}

# 1. Already have one?
existing=$(oci compute instance list -c "$COMP" --all 2>/dev/null \
  | jq -r --arg n "$NAME" '[.data[]? | select(."display-name"==$n and ."lifecycle-state"!="TERMINATED" and ."lifecycle-state"!="TERMINATING")] | length')
if [ "${existing:-0}" -gt 0 ]; then
  say "A $NAME server already exists: nothing to do."
  echo "GRABBED=yes" >> "${GITHUB_OUTPUT:-/dev/null}"
  exit 0
fi

AD=$(oci iam availability-domain list -c "$TEN" | jq -r '.data[0].name')

# 2. A public subnet (one is made the first time if none exists)
SUBNET=$(oci network subnet list -c "$COMP" --all | jq -r '[.data[] | select(."prohibit-public-ip-on-vnic"==false and ."lifecycle-state"=="AVAILABLE")][0].id // empty')
if [ -z "$SUBNET" ]; then
  say "No public subnet yet: creating the network"
  VCN=$(oci network vcn create -c "$COMP" --cidr-blocks '["10.0.0.0/16"]' --display-name mp-vcn --dns-label mpvcn \
        --wait-for-state AVAILABLE | jq -r '.data.id')
  IGW=$(oci network internet-gateway create -c "$COMP" --vcn-id "$VCN" --is-enabled true --display-name mp-igw \
        --wait-for-state AVAILABLE | jq -r '.data.id')
  RT=$(oci network vcn get --vcn-id "$VCN" | jq -r '.data."default-route-table-id"')
  oci network route-table update --rt-id "$RT" --force \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW\"}]" >/dev/null
  SUBNET=$(oci network subnet create -c "$COMP" --vcn-id "$VCN" --cidr-block 10.0.0.0/24 --display-name mp-subnet \
           --dns-label mpsub --prohibit-public-ip-on-vnic false --wait-for-state AVAILABLE | jq -r '.data.id')
fi

# 3. Newest Ubuntu 24.04 (not Minimal) built for Ampere
IMAGE=$(oci compute image list -c "$COMP" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" \
          --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC --all \
        | jq -r '[.data[] | select(."display-name" | test("Minimal") | not)][0].id // empty')
if [ -z "$IMAGE" ]; then say "No Ubuntu 24.04 image found for $SHAPE"; exit 1; fi

# 4. Try for capacity: bigger first
attempt() {
for size in "2 12" "1 6"; do
  set -- $size
  say "Trying $1 core(s) / $2 GB in $AD"
  # --no-retry: the CLI's own retries on "out of capacity" got the tenancy throttled (429, 4 Dec)
  out=$(oci --no-retry compute instance launch -c "$COMP" --availability-domain "$AD" --shape "$SHAPE" \
          --shape-config "{\"ocpus\":$1,\"memoryInGBs\":$2}" --image-id "$IMAGE" --subnet-id "$SUBNET" \
          --assign-public-ip true --display-name "$NAME" --ssh-authorized-keys-file key.pub \
          --wait-for-state RUNNING --max-wait-seconds 900 2>&1)
  if echo "$out" | grep -q '"lifecycle-state": "RUNNING"'; then
    ID=$(echo "$out" | sed -n '/^{/,$p' | jq -r '.data.id')
    IP=$(oci compute instance list-vnics --instance-id "$ID" | jq -r '.data[0]."public-ip" // "unknown"')
    say "GOT IT: $1 core(s) / $2 GB, public IP $IP"
    # 5. Open web ports 80 and 443 on the subnet's security lists (keeps the existing rules)
    for SL in $(oci network subnet get --subnet-id "$SUBNET" | jq -r '.data."security-list-ids"[]'); do
      rules=$(oci network security-list get --security-list-id "$SL" | jq -c '
        def conv:   # the CLI prints hyphenated names; the update wants camelCase
          {source, protocol, isStateless: ."is-stateless"}
          + (if ."tcp-options" != null then {tcpOptions: {destinationPortRange:
                {min: ."tcp-options"."destination-port-range".min, max: ."tcp-options"."destination-port-range".max}}}
             elif ."icmp-options" != null then {icmpOptions: (."icmp-options" | if .code == null then {type} else {type, code} end)}
             else {} end);
        .data."ingress-security-rules" as $r
        | [$r[] | select(.protocol=="6" and .source=="0.0.0.0/0" and ."tcp-options" != null)
           | ."tcp-options"."destination-port-range".min] as $open
        | [$r[] | conv]
          + [80, 443 | select(. as $p | $open | index($p) | not)
             | {source: "0.0.0.0/0", protocol: "6", isStateless: false, tcpOptions: {destinationPortRange: {min: ., max: .}}}]')
      oci network security-list update --security-list-id "$SL" --ingress-security-rules "$rules" --force >/dev/null \
        && say "Web ports 80 and 443 open" || say "Couldn't open the web ports: add them by hand"
    done
    notify "Oracle server ready" "Market Pulse's free Oracle server ($1 core, $2 GB) is yours. IP address: $IP. Tell Claude in the chat."
    echo "GRABBED=yes" >> "${GITHUB_OUTPUT:-/dev/null}"
    echo "IP=$IP" >> "${GITHUB_OUTPUT:-/dev/null}"
    return 0
  fi
  if echo "$out" | grep -qi "capacity"; then
    say "Out of capacity"
  elif echo "$out" | grep -q "TooManyRequests"; then
    say "Oracle says too many requests"
    return 2
  else
    say "Launch failed for another reason:"
    echo "$out" | tail -n 15
    if echo "$out" | grep -qiE "NotAuthenticated|NotAuthorized|LimitExceeded|QuotaExceeded"; then
      notify "Oracle server search stuck" "The search for the free Oracle server hit an error that retrying won't fix. Tell Claude."
      return 3
    fi
  fi
  sleep 5
done
return 1
}

# 5. One attempt, or (LOOP_MINUTES set) keep going: every 60 s, 5 minutes' pause when Oracle throttles.
#    The lookups above are done once per run, so each attempt is just the launch request(s).
end=$(( $(date +%s) + ${LOOP_MINUTES:-0}*60 ))
n=0
while :; do
  n=$((n+1))
  attempt; rc=$?
  [ $rc -eq 0 ] && exit 0
  [ $rc -eq 3 ] && exit 1
  [ "$(date +%s)" -ge "$end" ] && break
  if [ $rc -eq 2 ]; then sleep 300; else sleep 60; fi
done
say "No capacity after $n attempt(s); trying again next run."
exit 0
