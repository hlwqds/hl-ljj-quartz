# OpenThread compiles IPv6 fragmentation out by default: with
# OPENTHREAD_CONFIG_IP6_FRAGMENTATION_ENABLE at 0 a datagram longer than 1280 bytes
# goes to the mesh forwarder unfragmented, and real IPv6 fragments are dropped on
# receipt (Ip6::FragmentDatagram / Ip6::HandleFragment are both behind the switch).
# Include this before project() so one large UDP datagram (the lab's 32 KB test,
# `lab send`) can travel end to end. Routers forward IPv6 fragments regardless, so
# only the endpoints need it.
#
#   include(${CMAKE_CURRENT_LIST_DIR}/../../common/cmake/ipv6_fragmentation.cmake)
#
# * The direct TX queue of the mesh forwarder holds at most 100 frames by default
#   (Thread 1.3 builds) and evicts the newest messages beyond that. A 32 KB
#   datagram is about 350 frames (27 IPv6 fragments of some 13 MAC frames each), so
#   with the default only the first 9 fragments leave the sender. Raised to 1024.
# * Reassembly accepts up to 40000 bytes (default 2000). Its timeout stays at the
#   default 60 s, measured from the first fragment: on a two-hop lab desk the
#   32 KB datagram takes about 20 s on air, and a shorter timeout discards it
#   half way. After a failed transfer the receiver holds the partial datagram
#   (about 260 message buffers) for those 60 s.
# * The message pool has to cover the datagram twice on the sender (the original
#   plus its fragments) and once per pending reassembly on the receiver; 128
#   bytes per buffer. That is CONFIG_OPENTHREAD_NUM_MESSAGE_BUFFERS in the
#   project's sdkconfig.defaults.
add_compile_definitions(
    OPENTHREAD_CONFIG_IP6_FRAGMENTATION_ENABLE=1
    OPENTHREAD_CONFIG_IP6_MAX_ASSEMBLED_DATAGRAM=40000
    OPENTHREAD_CONFIG_MAX_FRAMES_IN_DIRECT_TX_QUEUE=1024
)
