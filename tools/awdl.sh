#!/bin/zsh
# Turn the Mac's AWDL radio off/on (AirDrop, Handoff, Sidecar, Universal Control, iPhone Mirroring).
# While AWDL is active the Wi-Fi card periodically hops to other channels, which shows up as
# 80-100 ms latency spikes to the projectors. Turning it off is temporary: macOS turns it back on
# when something asks for it (and at reboot), which is what "hold" is for.
#
#   tools/awdl.sh status   show whether AWDL is up
#   tools/awdl.sh off      turn it off once
#   tools/awdl.sh hold     keep it off until you press Ctrl-C (then it is turned back on)
#   tools/awdl.sh on       turn it back on
#
# Needs your password (sudo) for off/hold/on. Changes nothing else.

set -u
IF=awdl0

state() { ifconfig $IF 2>/dev/null | head -1 | grep -q "<UP" && echo up || echo down; }

case "${1:-status}" in
  status)
    echo "AWDL ($IF): $(state)"
    ;;
  off)
    sudo ifconfig $IF down && echo "AWDL off (AirDrop/Handoff unavailable until 'on' or reboot)"
    ;;
  on)
    sudo ifconfig $IF up && echo "AWDL on"
    ;;
  hold)
    sudo -v || exit 1
    trap 'sudo ifconfig $IF up; echo; echo "AWDL on again"; exit 0' INT TERM
    echo "Holding AWDL off. Press Ctrl-C to stop and turn it back on."
    while true; do
      if [[ $(state) == up ]]; then
        sudo ifconfig $IF down && echo "$(date +%H:%M:%S) AWDL came back up; turned it off"
      fi
      sudo -n -v 2>/dev/null   # keep sudo from timing out
      sleep 1
    done
    ;;
  *)
    echo "usage: $0 status|off|on|hold" >&2; exit 2
    ;;
esac
