#!/bin/bash

#######################################################################
# Copyright (c) 2014 ENEO Tecnología S.L.
# This file is part of redBorder.
# redBorder is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
# redBorder is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License License for more details.
# You should have received a copy of the GNU Affero General Public License License
# along with redBorder. If not, see <http://www.gnu.org/licenses/>.
#######################################################################

function usage() {
  echo "$0 -p pf_ring_param [ -I interface ] [ -h ]"
  echo "$0 -l [ -I interface ]"
  echo "  -p: field of the pf_ring rings, summed per interface (one value per interface, ';' separated)"
  echo "  -l: names of the interfaces, in the same order"
  echo "  -I: only this interface"
  echo "Example1: rb_get_pfring_stats.sh -p 'Reflect: Fwd Errors'"
  echo "Example2: rb_get_pfring_stats.sh -p 'Tot Pkt Lost' -I ens192"
  exit 1
}

PF_RING_DIR=${PF_RING_DIR:-/proc/net/pf_ring}
monitor_param=""
only_interface=""
list=0

while getopts "hlp:I:" opt; do
  case $opt in
    p) monitor_param=$OPTARG ;;
    I) only_interface=$OPTARG ;;
    l) list=1 ;;
    h) usage ;;
  esac
done

if [ "x$monitor_param" == "x" ] && [ $list -eq 0 ]; then
  usage
fi

# Rings are <pid>-<interface>.<ring id> (any interface name, e.g. ens192 or ens192.100):
# "<interface> <file>" sorted by interface
rings=$(ls "$PF_RING_DIR" 2>/dev/null | grep -E '^[0-9]+-.+\.[0-9]+$' | while read -r ring; do
  interface=${ring#*-}
  interface=${interface%.*}
  if [ "x$only_interface" == "x" ] || [ "x$only_interface" == "x$interface" ]; then
    echo "$interface $PF_RING_DIR/$ring"
  fi
done | sort -k1,1V)

[ "x$rings" == "x" ] && { echo; exit 0; }

if [ $list -eq 1 ]; then
  echo "$rings" | awk '{print $1}' | uniq | paste -sd ';'
  exit 0
fi

# First line of each ring with the field, its numeric value summed per interface
echo "$rings" | while read -r interface file; do
  value=$(grep -F -m 1 -- "$monitor_param" "$file" 2>/dev/null | sed 's/.*: *//')
  echo "$interface ${value:-x}"
done | awk '
  { if (!($1 in sum)) { sum[$1] = 0; order[++n] = $1 } }
  $2 ~ /^[0-9]+$/ { sum[$1] += $2 }
  END { for (i = 1; i <= n; i++) printf "%s%.0f", (i > 1 ? ";" : ""), sum[order[i]]; print "" }'
