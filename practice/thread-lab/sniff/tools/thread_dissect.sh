#!/bin/sh
# Dissect a thread-lab capture: CoAP on the Thread port and the lab dataset's network
# key (the public example key from the ESP-IDF ot_cli README). Usage:
#   thread_dissect.sh capture.pcapng [extra tshark options]
#   TSHARK=/path/to/tshark to pick another binary.
KEY=b3914792d44f45b6c7d76eb9306eec94
# Key index is unused for "Thread hash" entries; 1 keeps the table easy to read.
# An LD_LIBRARY_PATH inherited from a desktop session breaks nix-built binaries;
# tshark needs none, so it is dropped here.
exec env -u LD_LIBRARY_PATH -u LD_PRELOAD "${TSHARK:-tshark}" -r "$1" -d udp.port==61631,coap \
    -o "uat:ieee802154_keys:\"${KEY}\",\"1\",\"Thread hash\"" "${@:2}"
