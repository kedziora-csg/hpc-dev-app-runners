"""cluster -- read sites/<site>/<cluster>/cluster.sh the way a job reads it.

The cluster profile is bash, and it stays bash: it is sourced by every PBS script
before anything else, and it carries one function as well as its settings.  So
the host side sources it too, in a subshell, and reads the exported values back.
That is a deliberate choice over re-declaring the same paths in Python:

  - there is one definition of where the images are, where results go, and where
    the harness is.  A submitter that disagreed with its own jobs about any of
    those would produce results in places nobody looks;
  - sourcing exercises the same file the job will, so a broken profile fails at
    submit time rather than after a queue wait.

Sourcing is safe: cluster.sh only assigns and defines.  `bench_site_modules` is
declared there, never called, so no `module` command runs on the host.

WHERE THE VALUES COME FROM NOW

Everything below the hand-edited paths is generated into cluster.sh by merging
sites/<site>.yaml with sites/<site>/<cluster>.yaml -- see benchlib/sitefile.py
for why that direction and not the other.  So this module has no constants of its own: it
reads what the profile exports, and a profile that exports nothing is an error
rather than an occasion to assume Derecho.  The host used to keep its own copy
of the node geometry, which meant three files stating 128 cores and nothing
comparing them.
"""

import glob
import os
import subprocess

from . import BenchError, EXIT_ERROR

# Read back after sourcing.  Every one is exported by site.sh itself, so adding
# a name to this list is not enough -- the profile has to export it, which for
# everything except the four paths means adding it to sitefile.render.
EXPORTED = ("HPCRUN_SITE", "HPCRUN_CLUSTER", "HPCRUN_ROOT", "HPCRUN_IMAGE_DIR",
            "HPCRUN_RESULTS_ROOT", "HPCRUN_SCRATCH",
            "HPCRUN_SCHEDULER", "HPCRUN_SUBMIT", "HPCRUN_QUEUE",
            "HPCRUN_WALLTIME_MAX", "HPCRUN_CORES_PER_NODE", "HPCRUN_SMT", "HPCRUN_SOCKETS",
            "HPCRUN_TARGET_ARCH", "HPCRUN_TOPOLOGY_MODE", "HPCRUN_NODE_SELECT",
            "HPCRUN_PLACE", "HPCRUN_NCPUS",
            "HPCRUN_GPUS_PER_NODE", "HPCRUN_GPU_VENDOR", "HPCRUN_GPU_MODEL",
            "HPCRUN_SUBCLUSTER", "HPCRUN_SUBCLUSTERS", "HPCRUN_SUBCLUSTER_VERIFIED",
            "HPCRUN_HOST_LIBRARIES", "HPCRUN_HOST_SOFTWARE")


class Cluster(object):
    """One machine you can submit to, and the site it belongs to.

    `name` is the cluster -- derecho -- and `site` is the organisation whose
    conventions it inherits -- ncar.  Both reach every result row, so rows can be
    grouped either way without a reader having to know that derecho implies NCAR.
    """

    def __init__(self, name, conf, values):
        self.name = values.get("HPCRUN_CLUSTER") or name
        self.site = values.get("HPCRUN_SITE") or ""
        self.conf = conf
        self.image_dir = values.get("HPCRUN_IMAGE_DIR", "")
        self.results_root = values.get("HPCRUN_RESULTS_ROOT", "")
        self.scratch = values.get("HPCRUN_SCRATCH", "")
        self.bench_root = values.get("HPCRUN_ROOT", "")
        # The delivery step, beside the runner in the same clone.
        self.sif_dir = (os.path.normpath(os.path.join(self.bench_root, "..", "sif"))
                        if self.bench_root else "")
        self.scheduler = values.get("HPCRUN_SCHEDULER") or ""
        self.submit_cmd = values.get("HPCRUN_SUBMIT") or ""
        self.queue = values.get("HPCRUN_QUEUE") or ""
        self.walltime_max = values.get("HPCRUN_WALLTIME_MAX") or ""
        self.target_arch = values.get("HPCRUN_TARGET_ARCH") or ""
        self.topology_mode = values.get("HPCRUN_TOPOLOGY_MODE") or "probe"
        self.node_select = values.get("HPCRUN_NODE_SELECT") or ""
        self.place = values.get("HPCRUN_PLACE") or ""
        # 0 for a node type without GPUs.
        self.gpus_per_node = _int(values.get("HPCRUN_GPUS_PER_NODE")) or 0
        self.gpu_vendor = values.get("HPCRUN_GPU_VENDOR") or ""
        self.gpu_model = values.get("HPCRUN_GPU_MODEL") or ""

        # The node type within the cluster, when it has more than one.  Empty
        # for a cluster of one node type, whose profile states no sub-clusters.
        self.subclusters = (values.get("HPCRUN_SUBCLUSTERS") or "").split()
        self.subcluster = ((values.get("HPCRUN_SUBCLUSTER") or "")
                           if self.subclusters else "")
        self.subcluster_verified = values.get("HPCRUN_SUBCLUSTER_VERIFIED") != "0"
        # Host libraries a variant may preload, by name (host_libraries:).
        self.host_libraries = (values.get("HPCRUN_HOST_LIBRARIES") or "").split()
        # Host software an app may require, by name (host_software:).
        self.host_software = (values.get("HPCRUN_HOST_SOFTWARE") or "").split()

        self.cores_per_node = _int(values.get("HPCRUN_CORES_PER_NODE"))
        self.smt = _int(values.get("HPCRUN_SMT"))
        # Sockets a node, for spreading a placement's idle cores over them;
        # one where the description states none.
        self.sockets = _int(values.get("HPCRUN_SOCKETS")) or 1
        # What the scheduler hands out per node; the hardware count where the
        # description states no difference.
        self.ncpus = _int(values.get("HPCRUN_NCPUS")) or self.cores_per_node
        # The profile is where these live now, so an unset one means the block
        # was never generated -- almost always a ~/.config/hpcrun/site.sh copied
        # before sitegen existed.  Assuming Derecho here is exactly the silent
        # wrong answer the generated block was introduced to remove: it would
        # accept a 128-core geometry on a machine that has 36.
        if not self.cores_per_node or not self.smt:
            raise BenchError(
                "%s does not describe the node" % conf, EXIT_ERROR,
                ["HPCRUN_CORES_PER_NODE=%s HPCRUN_SMT=%s"
                 % (values.get("HPCRUN_CORES_PER_NODE") or "<unset>",
                    values.get("HPCRUN_SMT") or "<unset>"),
                 "these come from the generated block of site.sh, written from",
                 "the cluster's YAML by hpcrun/sitegen.  A profile without one is",
                 "either older than sitegen or a hand-made copy:",
                 "    hpcrun/sitegen %s --write     regenerate it" % self.name])
        self.node_source = self.conf

    def image_path(self, sif):
        return os.path.join(self.image_dir, sif)

    def image_set(self, name):
        """One of the image sets the cluster's description states.

        The `images:` block of sites/<site>/<cluster>.yaml is where "the six" is
        defined -- which OS, which compilers, which MPI families, and why -- so
        an experiment names a set rather than listing files that would drift
        out of step with it.  sif/Makefile builds the same sets by the same
        names, through the images.mk sitegen writes from that block.  Read from
        the clone this profile points at, so the host and the Makefile beside
        it cannot disagree.  An app set resolves to the images built for this
        node type, under the cluster's name.
        """
        from . import sitefile
        sets = sitefile.image_sets(self._description(), self.subcluster or None)
        if name not in sets:
            raise BenchError(
                "cluster %s has no image set %r" % (self.name, name), EXIT_ERROR,
                ["sets it states: %s" % (", ".join(sorted(sets)) or
                                         "none -- its YAML has no images: block"),
                 "images.set names a set from the images: block of the",
                 "cluster's description; or list the .sif files with images.list"])
        return list(sets[name])

    def image_target(self):
        """The target this node type's app images are built for: "" when they
        are portable, None when the description states no images: at all and
        so has nothing to say about what runs here."""
        from . import sitefile
        sf = self._description()
        if not sf.data.get("images"):
            return None
        return sitefile.image_target(sf, self.subcluster or None)[0]

    def gpu_target(self):
        """(runtime, target) of this node type's GPU images: ("", "") for a
        node type of CPU images, or a description with no images: block."""
        from . import sitefile
        sf = self._description()
        if not sf.data.get("images"):
            return "", ""
        runtime, target, _ = sitefile.gpu_target(sf, self.subcluster or None)
        return runtime, target

    def _description(self):
        """The cluster's YAML, from the clone this profile points at."""
        from . import sitefile
        start = os.path.dirname(self.bench_root) if self.bench_root else None
        return sitefile.load(self.name, start)


def _int(text):
    try:
        return int(str(text).strip())
    except (TypeError, ValueError):
        return 0


def profile_cluster(conf):
    """The cluster a profile names, or "" if it cannot be read.

    Cheap enough to do while searching: the profile only assigns and defines, so
    sourcing it costs one subshell and no `module` command runs.
    """
    try:
        return _exported(conf, ("HPCRUN_CLUSTER",)).get("HPCRUN_CLUSTER", "")
    except (OSError, subprocess.CalledProcessError):
        return ""


def find_conf(name, start=None):
    """The site profile, looked for in the same places a PBS script looks.

    $HPCRUN_SITE_CONF, then sites/*/<cluster>/cluster.sh in the clone
    $HPCRUN_ROOT names, then ~/.config/hpcrun/cluster.sh, then
    sites/*/<cluster>/cluster.sh walking up from `start`.  Keeping the order
    identical to the one inlined in the PBS scripts is the point: the host and
    the job must never disagree about which profile is in force.

    THE ~/.config COPY HOLDS ONE CLUSTER

    That path has no cluster in it, so a copy made for one machine used to
    answer a request for another -- and because a Cluster takes its name from
    the profile it read, an experiment saying `cluster: casper` would run
    Derecho's core count, paths and MPI recipe without a word.  So the copy is
    accepted only if it names the cluster being asked for, and is otherwise
    skipped so the search falls through to the checkout's own profile.  Working
    on two machines needs no setup beyond having both described.
    """
    named = os.environ.get("HPCRUN_SITE_CONF")
    if named and os.path.isfile(named):
        return named

    # The clone named outright.  It holds a profile for every cluster, so one
    # HPCRUN_ROOT serves every machine that shares a home directory.
    clone = os.environ.get("HPCRUN_ROOT")
    if clone:
        for candidate in sorted(glob.glob(os.path.join(
                clone, os.pardir, "sites", "*", name, "cluster.sh"))):
            return os.path.normpath(candidate)

    home = os.environ.get("XDG_CONFIG_HOME") or os.path.join(
        os.path.expanduser("~"), ".config")
    candidate = os.path.join(home, "hpcrun", "cluster.sh")
    if os.path.isfile(candidate) and profile_cluster(candidate) in (name, ""):
        return candidate

    # Walking up from where you are, then from where THIS CODE is.
    #
    # The second is what lets `/path/to/checkout/hpcrun/submit` work from any
    # directory on the machine: the tool knows which checkout it belongs to, so
    # standing somewhere else is not a reason to fail.  It is tried second, not
    # first, so a person working inside a checkout still gets that checkout's
    # profile even when they invoked another one's script.
    from_here = os.path.dirname(os.path.abspath(__file__))
    for origin in (start or os.getcwd(), from_here):
        found = _walk_up(name, origin)
        if found:
            return found

    raise BenchError(
        "cannot find a site profile for %r" % name, EXIT_ERROR,
        ["looked for: $HPCRUN_SITE_CONF, "
         "sites/*/%s/cluster.sh in $HPCRUN_ROOT/.. (HPCRUN_ROOT=%s)," % (
             name, clone or "unset"),
         "            ${XDG_CONFIG_HOME:-$HOME/.config}/hpcrun/cluster.sh,",
         "            sites/*/%s/cluster.sh above %s" % (name, start or os.getcwd()),
         "            and sites/*/%s/cluster.sh above %s" % (name, from_here),
         "a ~/.config copy for a DIFFERENT cluster is skipped, not used"])


def _walk_up(name, origin):
    """sites/*/<name>/cluster.sh in `origin` or above it, or None.

    Globbed over the site level because an experiment names only its cluster.
    """
    here = os.path.abspath(origin)
    while True:
        for candidate in sorted(glob.glob(
                os.path.join(here, "sites", "*", name, "cluster.sh"))):
            return candidate
        parent = os.path.dirname(here)
        if parent == here:
            return None
        here = parent


def load(name, start=None, subcluster=None):
    # Absolute from here on.  A generated job script names this path outright
    # and PBS runs it from its own spool directory, so a relative $HPCRUN_SITE_CONF
    # -- which is how anyone would type it on a login node -- would resolve to
    # nothing once the job started, three hours later.
    conf = os.path.abspath(find_conf(name, start))
    try:
        values = _exported(conf, EXPORTED, subcluster)
    except (OSError, subprocess.CalledProcessError):
        raise BenchError("cannot source the site profile %s" % conf, EXIT_ERROR,
                         ["it must be sourceable on a login node: only "
                          "assignments and function definitions,",
                          "no `module` calls at the top level"])

    # The last line of defence, and the one that covers $HPCRUN_SITE_CONF: naming
    # a profile explicitly is allowed to override where it is found, never which
    # machine it describes.  Running Derecho's core count and bind list under a
    # Casper experiment produces results that are wrong in a way no reader could
    # detect afterwards, so it is refused rather than reported.
    found = values.get("HPCRUN_CLUSTER") or ""
    if found and found != name:
        raise BenchError(
            "%s describes cluster %r, but %r was asked for" % (conf, found, name),
            EXIT_ERROR,
            ["this profile was found via $HPCRUN_SITE_CONF" if
             os.environ.get("HPCRUN_SITE_CONF") else
             "this profile was found by searching upwards",
             "point HPCRUN_SITE_CONF at that cluster's cluster.sh, or unset it",
             "and let" ,
             "the search find the checkout's own profile"])

    offered = (values.get("HPCRUN_SUBCLUSTERS") or "").split()
    if subcluster and not offered:
        raise BenchError(
            "cluster %s has no sub-clusters, but %r was asked for" % (name, subcluster),
            EXIT_ERROR,
            ["%s describes one node type; drop subcluster: from the experiment"
             % conf])
    if subcluster and subcluster not in offered:
        raise BenchError(
            "cluster %s has no sub-cluster %r" % (name, subcluster), EXIT_ERROR,
            ["its sub-clusters: %s" % ", ".join(offered),
             "from the subclusters: map of its description, via %s" % conf])

    site = Cluster(name, conf, values)
    if not site.bench_root or not os.path.isfile(
            os.path.join(site.bench_root, "runner.sh")):
        raise BenchError("%s does not point HPCRUN_ROOT at a clone's hpcrun/"
                         % conf, EXIT_ERROR,
                         ["HPCRUN_ROOT=%s" % (site.bench_root or "<unset>"),
                          "set it near the top of that file"])
    return site


def _exported(conf, names, subcluster=None):
    """Source `conf` in a subshell and read back `names`.

    HPCRUN_SUBCLUSTER is set to what the caller chose, or removed: which node
    type a submission describes is the experiment's decision, never a leftover
    in the operator's shell.

    Sourcing rather than parsing, because the profile is bash and the host must
    read exactly what a job will.  Safe: it only assigns and defines, and
    bench_site_modules is declared there and never called, so no `module`
    command runs on the login node.
    """
    script = ". %s >/dev/null 2>&1 || exit 1\n" % _quote(conf)
    script += "".join('printf "%%s\\n" "%s=${%s-}"\n' % (v, v) for v in names)
    env = dict(os.environ)
    env.pop("HPCRUN_SUBCLUSTER", None)
    if subcluster:
        env["HPCRUN_SUBCLUSTER"] = subcluster
    out = subprocess.check_output(["bash", "-c", script], env=env)
    values = {}
    for line in out.decode().splitlines():
        if "=" in line:
            key, _, value = line.partition("=")
            values[key] = value
    return values


def _quote(text):
    return "'" + text.replace("'", "'\\''") + "'"
