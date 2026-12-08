#!/usr/bin/env bash
# Removes resources left behind by Packer builds that failed or were killed
# before Packer could clean up after itself.
#
# Packer's azure-arm builder creates one temporary set per build, all sharing a
# 10-character suffix: VM pkrvm<sfx>, OS disk pkros<sfx>, NIC pkrni<sfx>,
# public IP pkrip<sfx>, VNet pkrvn<sfx> and key vault pkrkv<sfx>.
#
# Safety rules:
#   - Does nothing while the build container group is running.
#   - Only deletes a set when its newest resource is older than MAX_AGE_HOURS.
#   - Only touches resources whose names match the Packer pattern above.
#
# Environment:
#   RESOURCE_GROUP_NAME  resource group Packer builds in (required)
#   BUILD_CONTAINER_NAME ACI container group running the build (default: Win11-DevBox)
#   MAX_AGE_HOURS        minimum age of a set before it is deleted (default: 12)
#   DRY_RUN              "true" to only list what would be deleted (default: false)

set -euo pipefail

RG="${RESOURCE_GROUP_NAME:?RESOURCE_GROUP_NAME must be set}"
CONTAINER="${BUILD_CONTAINER_NAME:-Win11-DevBox}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-12}"
DRY_RUN="${DRY_RUN:-false}"

state=$(az container show -g "$RG" -n "$CONTAINER" --query "instanceView.state" -o tsv 2>/dev/null || true)
if [[ "$state" == "Running" || "$state" == "Pending" ]]; then
  echo "Build container '$CONTAINER' is $state. A build may be in progress, so skipping cleanup."
  exit 0
fi

cutoff=$(date -u -d "-${MAX_AGE_HOURS} hours" +%Y-%m-%dT%H:%M:%S)
echo "Resource group: $RG | build container state: ${state:-not found} | deleting sets older than ${MAX_AGE_HOURS}h (before ${cutoff}Z) | dry run: $DRY_RUN"

# name<TAB>type<TAB>createdTime<TAB>id for every top-level Packer resource.
resources=$(az resource list -g "$RG" \
  --query "[?starts_with(name,'pkr') && !contains(name,'/')].[name,type,createdTime,id]" -o tsv)

if [[ -z "$resources" ]]; then
  echo "No Packer resources found."
  exit 0
fi

# Suffixes whose newest resource is older than the cutoff.
mapfile -t suffixes < <(
  echo "$resources" | awk -F'\t' -v cutoff="$cutoff" '
    match($1, /^pkr(vm|os|ni|ip|vn|kv)[a-z0-9]{10}$/) {
      sfx = substr($1, 6)
      t = substr($3, 1, 19)
      if (!(sfx in newest) || t > newest[sfx]) newest[sfx] = t
    }
    END { for (s in newest) if (newest[s] < cutoff) print s }' | sort)

if [[ ${#suffixes[@]} -eq 0 ]]; then
  echo "No Packer sets older than ${MAX_AGE_HOURS}h."
  exit 0
fi

echo "Leftover Packer sets to delete: ${suffixes[*]}"

ids_for() { # $1 = name prefix (pkrvm, pkros, ...)
  local prefix=$1 sfx
  for sfx in "${suffixes[@]}"; do
    echo "$resources" | awk -F'\t' -v n="${prefix}${sfx}" '$1 == n { print $4 }'
  done
}

# Dependency order: VMs (their extensions go with them), then disks and NICs,
# then public IPs and VNets, then key vaults.
for prefix in pkrvm pkros pkrni pkrip pkrvn pkrkv; do
  mapfile -t ids < <(ids_for "$prefix")
  [[ ${#ids[@]} -eq 0 ]] && continue
  printf '%s\n' "${ids[@]##*/}" | sed "s/^/  $prefix: /"
  if [[ "$DRY_RUN" != "true" ]]; then
    az resource delete --ids "${ids[@]}" -o none
  fi
done

echo "Done."
