#!/bin/bash
#-------------------------------------------------------------------------------
# idle_cores.sh -- which cores a placement with idle_cores_per_node leaves idle,
# and which CPUs each rank gets.  Sourced by the runner; tested off-cluster.
#
#     idle_core_sets <idle> <cores_per_rank>
#
# prints two lines, from the TOPO_* variables (probe_topology.sh):
#
#     sets=<rank 0's CPUs>:<rank 1's CPUs>:...    one entry a local rank, its
#                                                 CPUs comma separated, every
#                                                 SMT sibling of each core
#     idle=<core>,<core>,...                      the cores left idle
#
# or, on stderr, why the placement cannot be laid out, and returns 1.
#
# WHY THE RUNNER CHOOSES THE CORES
#
# Every launcher's depth binding packs ranks from core 0, so 112 ranks on a
# 128-core node leave the last 16 cores idle, all on the second socket: one
# socket full, the other three quarters, with different clocks, cache and
# memory bandwidth per busy core.  A placement that leaves cores idle should
# spread them, so the busy cores see the same share of each socket and cache.
#
# HOW THEY ARE SPREAD
#
#   1. Over the sockets as evenly as the count divides: 16 idle on two sockets
#      is 8 each; 15 is 8 and 7 (the first sockets take the extra one).
#   2. Within a socket, over its L3 groups the same way, the extra ones on
#      evenly spaced groups: 8 idle over 8 CCDs is one each.
#   3. Within an L3 group, its highest-numbered cores, so the busy ones stay
#      contiguous and a rank of several cores stays in one group if it can.
#
# Then ranks take the busy cores in order, cores_per_rank each, socket by
# socket.  A socket whose busy cores do not divide by cores_per_rank would
# put a rank across two sockets; that is refused rather than laid out.
#
# Cores are numbered as probe_topology.sh describes the node: socket s holds
# cores s*cores_per_socket ...; an L3 group is cores_per_l3 consecutive
# cores; a core's SMT siblings follow TOPO_SMT_LAYOUT (block: c + k*stride;
# interleaved: c*smt + k).  An unknown layout cannot name a core's CPUs and is
# refused.
#-------------------------------------------------------------------------------

idle_core_sets () {
    local idle="$1" span="$2"
    local cores="${TOPO_CORES_PER_NODE:-0}" sockets="${TOPO_SOCKETS:-1}"
    local l3="${TOPO_CORES_PER_L3:-0}" smt="${TOPO_SMT:-1}"
    local stride="${TOPO_SMT_STRIDE:-${TOPO_CORES_PER_NODE:-0}}" layout="${TOPO_SMT_LAYOUT:-block}"

    case "${layout}" in
        block|interleaved) ;;
        *) [ "${smt}" -le 1 ] 2>/dev/null || {
               echo "idle cores: SMT layout '${layout}' does not say which CPUs a core owns" >&2
               return 1; } ;;
    esac
    awk -v idle="${idle}" -v span="${span}" -v cores="${cores}" -v sockets="${sockets}" \
        -v l3="${l3}" -v smt="${smt}" -v stride="${stride}" -v layout="${layout}" '
    function fail (msg) { print "idle cores: " msg > "/dev/stderr"; bad = 1; exit 1 }
    # n things over k bins, the extra (n % k) on evenly spaced bins
    function share (n, k, i,   r) {
        r = n % k
        return int(n / k) + ((int((i + 1) * r / k) > int(i * r / k)) ? 1 : 0)
    }
    function cpus (c,   k, out) {
        out = ""
        for (k = 0; k < smt; k++)
            out = out (k ? "," : "") (layout == "interleaved" ? c * smt + k : c + k * stride)
        return out
    }
    BEGIN {
        if (cores < 1 || sockets < 1 || cores % sockets) fail("the node topology is unknown")
        if (idle < 1 || idle >= cores) fail(sprintf("%d idle cores on a %d-core node", idle, cores))
        if (span < 1) fail("cores_per_rank must be at least 1")
        per_sock = cores / sockets
        if (l3 < 1 || l3 > per_sock || per_sock % l3) l3 = per_sock
        groups = per_sock / l3

        nsets = 0; idles = ""
        for (s = 0; s < sockets; s++) {
            # the first sockets take the extra idle core: share() spaces them
            # evenly, which for sockets is the same thing told differently
            ks = int(idle / sockets) + ((s < idle % sockets) ? 1 : 0)
            if (ks > per_sock) fail(sprintf("%d idle cores do not fit on socket %d", ks, s))
            busy = per_sock - ks
            if (busy % span)
                fail(sprintf("socket %d keeps %d busy cores, which %d-core ranks do not divide: a rank would cross sockets", s, busy, span))
            n = 0
            for (g = 0; g < groups; g++) {
                kg = share(ks, groups, g)
                if (kg > l3) fail(sprintf("%d idle cores on socket %d overflow its L3 groups", ks, s))
                first = s * per_sock + g * l3
                for (i = 0; i < l3; i++) {
                    c = first + i
                    if (i >= l3 - kg) { idles = idles (idles == "" ? "" : ",") c; continue }
                    busy_core[n++] = c
                }
            }
            for (i = 0; i < n; i += span) {
                set = ""
                for (j = i; j < i + span; j++) set = set (set == "" ? "" : ",") cpus(busy_core[j])
                sets[nsets++] = set
            }
        }
        out = ""
        for (i = 0; i < nsets; i++) out = out (i ? ":" : "") sets[i]
        print "sets=" out
        print "idle=" idles
    }'
}
