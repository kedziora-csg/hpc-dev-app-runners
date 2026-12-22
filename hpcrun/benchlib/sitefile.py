"""sitefile -- read a site and a cluster description, merge them, render site.sh.

THE PROBLEM THIS SOLVES

A cluster's constants have several consumers and only some go through
hpcrun/submit.  The generated jobs do; the hand-qsub entry point does not, and
neither does the factory's Placement_derecho.pbs, the three legacy PBS scripts,
or the off-cluster test suites.  So "hpcrun/submit reads the YAML and writes the
values into job.env" would have left every other caller reading a literal
written into the shell, which is the duplication the contract exists to remove.

The one file all of those source is sites/<site>/<cluster>/cluster.sh.  So the
YAML is the authority and cluster.sh is generated FROM it, into a marked block;
the per-operator paths above the marker are never touched.  Every consumer keeps
sourcing one bash file, no compute node parses YAML, and there is no defensive
default anywhere -- a value exists once.

THREE LEVELS, TWO FILES

    site      NCAR            sites/ncar.yaml
    cluster   Derecho         sites/ncar/derecho.yaml
    node type the CPU nodes   subclusters: within the cluster file

The site holds what every cluster of it shares, which was sixteen values
duplicated between Derecho and Casper before this existed.  Both files are
checked against schema/cluster.json -- a site file is a partial cluster
description -- and are merged before anything is generated, so the flat block a
job sources is unchanged by the split.  The hierarchy is in how a machine is
DESCRIBED, not in what a job reads.

    scalars   the cluster's value wins
    lists     the site's entries first, then the cluster's, deduplicated
    maps      merged key by key, the cluster's value winning per key

There is deliberately no way to REMOVE an inherited value.  A site-level value
that some cluster must not have was never a site value, and moving it down is
the honest fix; a subtraction mechanism would let the two files disagree in a
way no reader could follow.

WHY GENERATED RATHER THAN COMPARED

The alternative was to keep cluster.sh hand-written and fail a test when it
disagreed with the YAML.  That is a real design with one advantage: nothing is
ever rewritten under the operator.  It also means every change is two edits, and
the test only tells you they diverged, never which one is right.  Generation
makes the question unaskable.  The precedent is here already: schema/README.md
is generated from the schemas by schemadoc, with --check failing the suite when
it is stale.

WHAT DOES NOT COME FROM THE YAML

The body of each MPI overlay recipe.  Which of Cray's two library directories
carries the MPICH ABI, and why OPAL_PREFIX must be pinned when the container
ships an Open MPI of its own, are arguments rather than data; they stay as code
in hpcrun/lib/make_apptainer_launcher.sh.  The YAML names WHICH recipe a family
uses and supplies its binds, its library path and its environment.
"""

import os
import re

from . import BenchError, EXIT_CONFIG, EXIT_ERROR
from . import schema as schema_mod
from . import yamlish

BEGIN = "# >>> BEGIN GENERATED -- hpcrun/sitegen"
END = "# <<< END GENERATED"

# Every value reaching the shell must be spellable inside a double-quoted bash
# assignment with no way out of it.  The schema patterns already exclude the
# dangerous characters; this is the backstop that makes that a property of the
# generator rather than of six separate regexes staying correct.
SAFE = re.compile(r"^[A-Za-z0-9 ._/:*,+=-]*$")

# ${NAME} is the one exception, and it is allowed for exactly one reason: a
# lib_dirs entry may name a directory that a module supplies.  It is checked
# against this and then emitted with the dollar ESCAPED, so the value the shell
# stores is the literal text `${NAME}` and not whatever that variable held when
# the profile was sourced -- which is usually nothing, because the module has
# not been loaded yet.  Expansion happens later and deliberately, by indirect
# reference in make_apptainer_launcher.sh.
VAR_REF = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*\}")

# The MPI families a container image can be built with.  Named here so an
# unknown family in a site file is a config error rather than a case arm that
# silently never matches.
FAMILIES = ("mpich", "mpich3", "openmpi")

# The GPU vendor each GPU runtime an image can be built with needs on the node.
GPU_VENDOR = {"cuda": "nvidia"}


class ClusterFile(object):
    """One cluster, as described by a site file and a cluster file together."""

    def __init__(self, path, site_path, data):
        self.path = path                # the cluster file
        self.site_path = site_path      # the site file it inherited from
        self.data = data                # the merged description
        self.name = data["cluster"]
        self.site = data["site"]

    @property
    def verified(self):
        return self.data.get("verified", True)

    @property
    def subclusters(self):
        """{name: entry}, empty for a cluster of one node type."""
        return self.data.get("subclusters") or {}

    @property
    def default_subcluster(self):
        return self.data.get("default_subcluster") or ""


def sites_dir(start=None):
    """The nearest `sites/` above `start`, or above this code if there is none.

    The second is what lets the tools run from any directory: they know which
    checkout they belong to even when nobody is standing in it.
    """
    from_here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    for origin in (start or os.getcwd(), from_here):
        here = os.path.abspath(origin)
        while True:
            candidate = os.path.join(here, "sites")
            if os.path.isdir(candidate):
                return candidate
            parent = os.path.dirname(here)
            if parent == here:
                break
            here = parent
    raise BenchError("no sites/ directory above %s or %s"
                     % (start or os.getcwd(), from_here), EXIT_CONFIG)


def find(name, start=None):
    """sites/<site>/<cluster>.yaml, searched across every site.

    Globbed rather than requiring the caller to name the site, because an
    experiment names the cluster it wants and repeating the site in every
    experiment would be one more thing to keep in step.  Two sites owning a
    cluster of the same name is possible and is refused by name rather than
    resolved by guessing.
    """
    root = sites_dir(start)
    found = []
    for site in sorted(os.listdir(root)):
        candidate = os.path.join(root, site, name + ".yaml")
        if os.path.isfile(candidate):
            found.append(candidate)
    if len(found) == 1:
        return found[0]
    if not found:
        known = []
        for site in sorted(os.listdir(root)):
            d = os.path.join(root, site)
            if os.path.isdir(d):
                known += ["%s/%s" % (site, f[:-5])
                          for f in sorted(os.listdir(d)) if f.endswith(".yaml")]
        raise BenchError(
            "no description for cluster %r" % name, EXIT_CONFIG,
            ["looked for sites/*/%s.yaml under %s" % (name, root),
             "clusters described here: " + (", ".join(known) or "none")])
    raise BenchError(
        "cluster %r is described by more than one site" % name, EXIT_CONFIG,
        ["    " + p for p in found] +
        ["cluster names must be unique across sites, because an experiment",
         "names only the cluster.  Rename one of them."])


def load(name_or_path, start=None):
    """Load a cluster, merge its site into it, and check the result.

    Checking happens twice for a reason: each file alone must have no unknown
    keys, which catches a typo in the file it was made in; and the merged
    description must be complete, which neither file could satisfy on its own.
    """
    path = name_or_path
    if not os.path.isfile(path):
        path = find(name_or_path, start)
    cluster = _read(path)

    if "cluster" not in cluster:
        raise BenchError("%s describes no cluster" % path, EXIT_CONFIG,
                         ["a cluster file needs a `cluster:` key naming itself;",
                          "without one this is a site file, and site files are",
                          "loaded through the cluster that names them"])

    site_name = cluster.get("site")
    if not site_name:
        raise BenchError("%s names no site" % path, EXIT_CONFIG,
                         ["add `site: <name>`, and put what every cluster of",
                          "that site shares in sites/<name>.yaml"])

    site_path = os.path.join(sites_dir(os.path.dirname(path)), site_name + ".yaml")
    if not os.path.isfile(site_path):
        raise BenchError("%s names site %r, which has no description"
                         % (path, site_name), EXIT_CONFIG,
                         ["expected " + site_path])
    site = _read(site_path)
    if site.get("cluster"):
        raise BenchError("%s has a `cluster:` key" % site_path, EXIT_CONFIG,
                         ["that key is what marks a file as describing ONE",
                          "cluster, so a site file must not carry it"])
    if "images" in site:
        raise BenchError("%s has an `images:` key" % site_path, EXIT_CONFIG,
                         ["which images a machine runs is a property of the",
                          "cluster, and a site's list would be concatenated",
                          "with each cluster's rather than replaced by it;",
                          "state it in each sites/%s/<cluster>.yaml" % site_name])

    data = merge(site, cluster)
    problems = complete_checks(data, path, site_path)
    problems.extend(cross_checks(data))
    if problems:
        raise BenchError("%s (merged with %s) is not a usable description"
                         % (path, site_path), EXIT_CONFIG, problems)
    return ClusterFile(path, site_path, data)


def _read(path):
    """Parse one description file and check its SHAPE, not its completeness."""
    try:
        data = yamlish.load(path)
    except (yamlish.YamlError, OSError) as exc:
        raise BenchError("cannot read %s" % path, EXIT_CONFIG, [str(exc)])
    if not isinstance(data, dict):
        raise BenchError("%s is not a mapping" % path, EXIT_CONFIG)
    problems = schema_mod.validate(data, "cluster")
    if problems:
        raise BenchError("%s does not satisfy hpcrun/schema/cluster.json" % path,
                         EXIT_CONFIG, problems)
    return data


def merge(site, cluster):
    """The site's description with the cluster's laid over it.

    Scalars: the cluster wins.  Lists: the site's entries then the cluster's,
    deduplicated, order preserved -- so a bind list reads as "what NCAR mounts,
    then what this machine adds".  Maps: merged key by key, recursively.
    """
    out = dict(site)
    for key, value in cluster.items():
        if key not in out:
            out[key] = value
        elif isinstance(out[key], dict) and isinstance(value, dict):
            out[key] = merge(out[key], value)
        elif isinstance(out[key], list) and isinstance(value, list):
            seen, joined = set(), []
            for item in list(out[key]) + list(value):
                marker = repr(item)
                if marker not in seen:
                    seen.add(marker)
                    joined.append(item)
            out[key] = joined
        else:
            out[key] = value
    return out


# What a description must have once both halves are in hand.  Kept here rather
# than in the schema because the schema checks each file alone, where neither
# could satisfy this.
REQUIRED = (
    ("schema", None),
    ("site", None),
    ("cluster", None),
    ("scheduler", ("kind", "submit", "queue")),
    ("modules", ("bootstrap",)),
    ("node", ("cores", "smt")),         # or one per sub-cluster, see below
    ("container", ("runtime", "binds")),
    ("mpi", None),
)


def complete_checks(data, cluster_path, site_path):
    """Keys that must exist after merging, and where each could have come from."""
    out = []
    for key, subkeys in REQUIRED:
        if key == "node" and data.get("subclusters"):
            continue                    # each entry's own node:, checked below
        if key not in data:
            out.append("no %s: -- state it in %s or in %s"
                       % (key, os.path.basename(cluster_path),
                          os.path.basename(site_path)))
            continue
        for subkey in subkeys or ():
            if subkey not in (data[key] or {}):
                out.append("no %s.%s: -- state it in %s or in %s"
                           % (key, subkey, os.path.basename(cluster_path),
                              os.path.basename(site_path)))
    if data.get("mpi") is not None and not data["mpi"]:
        out.append("mpi: is empty, so this cluster can host no container at all")
    return out


def cross_checks(data):
    """Rules that hold between keys, which a schema cannot state.

    Each one is a way for the file to be individually well-formed and still
    describe a machine no job could run on.
    """
    out = []
    if not isinstance(data.get("cluster"), str):
        return out                          # the schema already said so

    mpi = data.get("mpi") or {}
    mpi_map = (data.get("modules") or {}).get("mpi_map") or {}
    for family in sorted(mpi):
        if family not in mpi_map:
            out.append(
                "mpi.%s has no modules.mpi_map entry. An absent entry is not the "
                "same as an empty one: empty means the host MPI is already in the "
                "default environment, absent means nobody decided." % family)

    for family in sorted(mpi_map):
        if family not in mpi:
            out.append(
                "modules.mpi_map.%s names a module for a family mpi: does not "
                "list, so no launcher or overlay would ever be chosen for it"
                % family)

    for family, spec in sorted(mpi.items()):
        overlay = spec.get("overlay")
        launcher = spec.get("launcher")
        if overlay == "cray-mpich-abi" and launcher != "pals":
            out.append(
                "mpi.%s uses the Cray MPICH ABI shim but launcher: %s. The shim "
                "displaces the container's libmpi with Cray's, which bootstraps "
                "through PALS; another launcher would leave every rank to "
                "singleton-initialise." % (family, launcher))
        if overlay == "host-openmpi" and launcher == "pals":
            out.append(
                "mpi.%s runs the host Open MPI under the PALS launcher. Open MPI "
                "bootstraps over PMIx and spells every placement flag "
                "differently; use launcher: openmpi." % family)

    subclusters = data.get("subclusters") or {}
    default = data.get("default_subcluster")
    if subclusters:
        if "node" in data:
            out.append(
                "node: and subclusters: are both stated. With sub-clusters each "
                "entry states its own node: in full and there is no cluster-wide "
                "one, because a key one entry forgot would otherwise be taken "
                "silently from a different node type.")
        if not default:
            out.append(
                "subclusters: has no default_subcluster:. Which node type a job "
                "lands on when an experiment names none is a decision; state it.")
        elif default not in subclusters:
            out.append("default_subcluster: %s is not one of subclusters: (%s)"
                       % (default, ", ".join(sorted(subclusters))))
        for name, entry in sorted(subclusters.items()):
            out.extend(_node_checks(entry.get("node") or {},
                                    "subclusters.%s.node" % name))
    else:
        if default:
            out.append("default_subcluster: %s, but there is no subclusters: "
                       "map for it to name" % default)
        out.extend(_node_checks(data.get("node") or {}, "node"))

    for family in sorted(set(mpi) | set(mpi_map)):
        if family not in FAMILIES:
            out.append("unknown MPI family %r (expected %s)"
                       % (family, ", ".join(FAMILIES)))

    for family, spec in sorted(mpi.items()):
        if spec.get("overlay") == "host-openmpi" and not spec.get("root"):
            out.append(
                "mpi.%s uses the host-openmpi overlay but states no root:. The "
                "recipe binds the host Open MPI's whole tree and pins OPAL_PREFIX "
                "to it, so it has to be told where that tree is -- usually "
                "'${NAME}' for the variable the MPI module sets." % family)

    # A host library's env goes through a space-separated NAME=VALUE list in
    # cluster.sh, so a value may not hold a space.
    for name, lib in sorted((data.get("host_libraries") or {}).items()):
        for key, value in sorted((lib.get("env") or {}).items()):
            if " " in str(value):
                out.append("host_libraries.%s.env.%s holds a space, which the "
                           "generated NAME=VALUE list cannot carry" % (name, key))

    # Host software is bound at a mount inside the container, and its lib_dirs
    # are relative to that, so neither may climb out of it.
    for name, spec in sorted((data.get("host_software") or {}).items()):
        for sub in spec.get("lib_dirs") or []:
            if ".." in sub.split("/"):
                out.append("host_software.%s.lib_dirs entry %s climbs out of the "
                           "install" % (name, sub))
        mount = spec.get("mount")
        if mount is not None and mount.rstrip("/") in ("", "/container", "/usr",
                                                       "/opt", "/etc"):
            out.append("host_software.%s.mount %s would land on top of the "
                       "container's own tree; mount it below that" % (name, mount))

    images = data.get("images") or {}
    if ("target" in images) != ("march" in images):
        out.append(
            "images: states %s without %s. A target names how the app images are "
            "built, so it needs the flags that build them; flags with no target "
            "would change the images without changing their names."
            % (("target", "march") if "target" in images else ("march", "target")))
    for family in sorted(images.get("march") or {}):
        if family != "default" and family not in (images.get("compilers") or []):
            out.append("images.march.%s spells the target for a compiler the set "
                       "does not build" % family)
    # A sub-cluster's own images: keys replace the cluster's for its node type,
    # key by key (node_images); the OS and the MPI families stay the cluster's.
    own = sorted(name for name, entry in subclusters.items() if entry.get("images"))
    if own and not images:
        out.append(
            "subclusters %s state images: keys, but there is no images: block "
            "saying what to build for them" % ", ".join(own))
    compiler_map = (data.get("modules") or {}).get("compiler_map") or {}
    for name in own:
        mine = subclusters[name]["images"]
        where = "subclusters.%s.images" % name
        if ("target" in mine) != ("march" in mine):
            out.append(
                "%s states %s without %s. The two replace the cluster's together: "
                "a target with the cluster's flags, or flags under the cluster's "
                "target, is a build its name does not describe."
                % ((where,) + (("target", "march") if "target" in mine
                               else ("march", "target"))))
        compilers = mine.get("compilers", images.get("compilers") or [])
        for family in sorted(mine.get("march") or {}):
            if family != "default" and family not in compilers:
                out.append("%s.march.%s spells the target for a compiler this node "
                           "type does not build" % (where, family))
        for compiler in mine.get("compilers") or []:
            if compiler not in compiler_map:
                out.append(
                    "%s.compilers names %s, which has no modules.compiler_map "
                    "entry, so no job here could run that image" % (where, compiler))
    targeted = [n for n in own if "target" in subclusters[n]["images"]]
    if targeted and len(targeted) == len(subclusters) and images.get("target"):
        out.append(
            "images.target %s is replaced by every sub-cluster's own, so nothing "
            "would be built for it; drop it, with its march" % images["target"])
    for i, entry in enumerate(images.get("exclude") or []):
        for key, axis in EXCLUDE_KEYS:
            for name in _names(entry.get(key) or []):
                if name not in (images.get(axis) or []):
                    out.append("images.exclude[%d] names %s %s, which images.%s "
                               "does not list, so it excludes nothing"
                               % (i, key, name, axis))
    for compiler in images.get("compilers") or []:
        if compiler not in compiler_map:
            out.append(
                "images.compilers names %s, which has no modules.compiler_map "
                "entry. The host MPI is loaded to match the container's compiler, "
                "so no job here could run that image." % compiler)
    # GPU images need a node that has the GPU.  The other way round is legal:
    # a GPU node type may run CPU images.
    for name, entry in sorted(subclusters.items()):
        gpu = (entry.get("images") or {}).get("gpu") or {}
        where = "subclusters.%s" % name
        if ("target" in gpu) != ("arch" in gpu):
            out.append(
                "%s.images.gpu states %s without %s. A GPU target names how the "
                "device code is built, so it needs the flags that build it."
                % ((where,) + (("target", "arch") if "target" in gpu
                               else ("arch", "target"))))
        vendor = ((entry.get("node") or {}).get("gpus") or {}).get("vendor")
        want = GPU_VENDOR.get(gpu.get("runtime"))
        if want and vendor != want:
            out.append(
                "%s.images.gpu.runtime is %s, but %s.node.gpus %s. A %s image "
                "needs %s GPUs to run on."
                % (where, gpu["runtime"], where,
                   "names vendor %s" % vendor if vendor else "states none",
                   gpu["runtime"], want))
    for family in images.get("mpi") or []:
        if family not in mpi:
            out.append(
                "images.mpi names %s, which mpi: does not list. This cluster has "
                "no way to give such an image the host's MPI, so building it "
                "would produce .sif files no job here could use." % family)


    binds = (data.get("container") or {}).get("binds") or []
    bind_map = (data.get("container") or {}).get("bind_map") or {}

    # A preloaded file the container cannot see is a warning from the loader,
    # not an error, and the run goes on without it.  A ${NAME} entry is checked
    # by the launcher, which is where NAME has a value.
    present = binds + ((data.get("container") or {}).get("binds_if_present") or [])
    for family, spec in sorted(mpi.items()):
        for path in spec.get("preload") or []:
            if path.startswith("${"):
                continue
            if not any(path.startswith(b.rstrip("/") + "/") for b in present):
                out.append(
                    "mpi.%s.preload names %s, which no container.binds or "
                    "binds_if_present entry puts inside the container"
                    % (family, path))
    for host_path in sorted(bind_map):
        if host_path in binds:
            out.append(
                "container.bind_map remaps %s, which container.binds also binds "
                "at its own name. The unconditional bind would land on top of "
                "the container's own tree." % host_path)
    return out


def _node_checks(node, where):
    """The rules one node: block must satisfy, wherever it is stated."""
    out = []
    cores, smt = node.get("cores"), node.get("smt")
    for key in ("cores_per_l3", "cores_per_numa"):
        value = node.get(key)
        if isinstance(value, int) and isinstance(cores, int) and value > cores:
            out.append("%s.%s is %d, more than %s.cores (%d)"
                       % (where, key, value, where, cores))
    stride = node.get("smt_stride")
    if isinstance(stride, int) and isinstance(cores, int) and isinstance(smt, int):
        if smt > 1 and stride != cores:
            out.append(
                "%s.smt_stride is %d but %s.cores is %d. Under the block "
                "layout the stride IS the core count; a different value means "
                "an interleaved layout, which the stride does not describe."
                % (where, stride, where, cores))
    ncpus = node.get("ncpus")
    if isinstance(ncpus, int) and isinstance(cores, int) and isinstance(smt, int):
        if ncpus > cores * smt:
            out.append("%s.ncpus is %d, more than the node's %d hardware threads"
                       % (where, ncpus, cores * smt))
    select = node.get("select") or ""
    for clause in select.split(":"):
        if clause.startswith("place="):
            out.append(
                "%s.select carries %r. `place` is a job-wide directive, not a "
                "per-chunk resource, so inside select= it would be read as a "
                "chunk resource of that name and quietly do nothing. Use "
                "scheduler.place." % (where, clause))
    return out


#-------------------------------------------------------------------------------
# Rendering
#-------------------------------------------------------------------------------

def _safe(value, where):
    """The text, checked but not yet quoted for any particular context.

    ${NAME} is allowed through; anything else carrying a dollar, a quote, a
    backtick or a backslash is refused rather than quoted, because a generator
    that tries to quote arbitrary text is a generator that eventually gets it
    wrong in a file every job sources.
    """
    text = "1" if value is True else "0" if value is False else str(value)
    if not SAFE.match(VAR_REF.sub("", text)):
        raise BenchError(
            "%s cannot be put into a shell assignment: %r" % (where, text),
            EXIT_CONFIG,
            ["a site value may hold letters, digits, space and . _ / : * , + = -",
             "plus ${NAME} to refer to a variable a module sets",
             "anything else would need quoting rules the generated block does "
             "not have"])
    return text


def _assign(name, value, where):
    """[ -n "${X+set}" ] || X='value' -- an environment override still wins.

    site.sh has always advertised that every setting honours an existing value,
    which is what makes `qsub -v HPCRUN_QUEUE=develop ...` work for a one-off, so
    a plain assignment would quietly take that away.

    `${X+set}` and not `${X:-}`, because those differ on the case that matters:
    a variable SET TO EMPTY.  With `-n` an empty value reads as absent and the
    default is applied anyway, so an operator could change an optional setting
    from the environment but never switch it OFF -- `HPCRUN_PLACE= submit ...`
    would silently keep emitting the site's place directive.  `+set` is true for
    a variable that exists at all, so an empty one means exactly what it looks
    like.  It is also the honest reading of what the header has always claimed:
    an exported empty variable is a value already in the environment.

    Written this way rather than as X="${X:-value}" because the default there is
    inside a parameter expansion, and a value containing ${NAME} -- which a
    lib_dirs entry may -- closes it at the wrong brace:

        HPCRUN_LIB_DIRS="${HPCRUN_LIB_DIRS:-a ${B}/c}"   ->   a ${B/c}

    Escaping the dollar does not help, since it is the BRACE that ends the
    expansion.  Single quotes take no expansion at all, so the stored text is
    exactly what the YAML said and the only forbidden character is the single
    quote itself, which _safe already refuses.
    """
    return "[ -n \"${%s+set}\" ] || %s='%s'" % (name, name, _safe(value, where))


def _assert(name, value, where):
    """X='value' -- what this description IS, not what it suggests.

    The counterpart to _assign.  Used only for identity, where an inherited
    value is never a deliberate override and always a mislabel.
    """
    return "%s='%s'" % (name, _safe(value, where))


def _case(fname, mapping, families, default="", comment=None):
    """A lookup function.  A case statement reads better than N variables and
    survives a family name that is not a legal identifier."""
    lines = []
    if comment:
        lines.extend("# " + line for line in comment.strip().splitlines())
    lines.append("%s () {" % fname)
    lines.append("    case \"$1\" in")
    for key in families:
        if key not in mapping:
            continue
        value = mapping[key]
        if isinstance(value, list):
            value = " ".join(str(v) for v in value)
        lines.append("        %-8s) echo '%s' ;;"
                     % (key, _safe(value, "%s.%s" % (fname, key))))
    lines.append("        %-8s) echo '%s' ;;" % ("*", default))
    lines.append("    esac")
    lines.append("}")
    return lines


NODE_VARS = (("cores", "HPCRUN_CORES_PER_NODE"),
             ("smt", "HPCRUN_SMT"),
             ("sockets", "HPCRUN_SOCKETS"),
             ("smt_stride", "HPCRUN_SMT_STRIDE"),
             ("cores_per_l3", "HPCRUN_CORES_PER_L3"),
             ("cores_per_numa", "HPCRUN_CORES_PER_NUMA"))


def _node_lines(node, where, assign, comments=True):
    """The shell lines one node: block becomes, with `assign` choosing whether
    each value is offered (_assign) or stated (_assert)."""
    out = []
    for key, var in NODE_VARS:
        if node.get(key) is not None:
            out.append(assign(var, node[key], "%s.%s" % (where, key)))
    if node.get("ncpus") is not None:
        if comments:
            out.append("# What the scheduler will hand out per node, when it is fewer than")
            out.append("# the hardware has.  What a request may ask for; the geometry check")
            out.append("# still reasons in hardware cores.")
        out.append(assign("HPCRUN_NCPUS", node["ncpus"], where + ".ncpus"))
    out.append(assign("HPCRUN_TOPOLOGY_MODE", node.get("topology", "probe"),
                      where + ".topology"))
    if node.get("select"):
        if comments:
            out.append("")
            out.append("# How to ask the scheduler for THIS node type.  Appended to the select")
            out.append("# directive by hpcrun/submit.  Without it a job takes whatever the pool")
            out.append("# offers, which is how the first Casper run measured hardware this file")
            out.append("# did not describe.")
        out.append(assign("HPCRUN_NODE_SELECT", node["select"], where + ".select"))
    if node.get("target_arch"):
        if comments:
            out.append("")
            out.append("# What this hardware runs, in report_cpu_features' spelling.  Checked")
            out.append("# against the app binary once at job start: a mismatch costs one line")
            out.append("# before the first cell instead of a SIGILL on every rank, three hours")
            out.append("# into a queue, with no output and exit 132.")
        out.append(assign("HPCRUN_TARGET_ARCH", node["target_arch"],
                          where + ".target_arch"))
    gpus = node.get("gpus")
    if gpus:
        if comments:
            out.append("")
            out.append("# The GPUs on one node.  hpcrun/submit asks for them in the select")
            out.append("# chunk, which is also what puts the job on a node that has them.")
        out.append(assign("HPCRUN_GPUS_PER_NODE", gpus["count"], where + ".gpus.count"))
        out.append(assign("HPCRUN_GPU_VENDOR", gpus["vendor"], where + ".gpus.vendor"))
        if gpus.get("model"):
            out.append(assign("HPCRUN_GPU_MODEL", gpus["model"], where + ".gpus.model"))
    return out


def source_label(sf):
    """How the block names the files it came from.

    One definition because the label is INSIDE the generated text: sitegen and
    validate rendering it differently would make every profile look stale to one
    of them.
    """
    return "sites/%s.yaml + sites/%s/%s.yaml" % (sf.site, sf.site, sf.name)


def render(sf, source_rel=None):
    """The generated block, marker to marker, ending in a newline."""
    source_rel = source_rel or source_label(sf)
    d = sf.data
    sched, mods = d["scheduler"], d["modules"]
    node, cont, mpi = d.get("node") or {}, d["container"], d["mpi"]

    out = [BEGIN,
           "#",
           "# Written from %s.  Do not edit between the markers: the next" % source_rel,
           "# `hpcrun/sitegen %s --write` overwrites it, and hpcrun/tests/test_bench.sh" % sf.name,
           "# fails while it is stale.  Change the YAML instead.",
           "#",
           "# Every SETTING below honours a value already in the environment, so a",
           "# one-off `HPCRUN_QUEUE=develop hpcrun/submit ...` wins over the file.",
           "# An EMPTY value counts: `HPCRUN_PLACE= hpcrun/submit ...` switches an",
           "# optional setting off, which is not the same as leaving it unset.",
           "#",
           "# The two IDENTITY variables are the exception: they are assigned, not",
           "# offered, because they are what this file says it describes rather",
           "# than something to propose."]
    if d.get("description"):
        out += ["#", "# " + d["description"]]
    if not sf.verified:
        out += ["#",
                "# UNVERIFIED: nothing here has been confirmed by a job that ran.",
                "# Treat every value as a hypothesis until one has."]
    out.append("")

    out.append("#-- identity " + "-" * 61)
    # Two names, because there are two levels.  HPCRUN_SITE is the organisation
    # whose conventions the module names and GLADE belong to; HPCRUN_CLUSTER is
    # the machine.  Both reach every result row, so a row can be grouped either
    # way without anyone having to know that `derecho` implies NCAR.
    #
    # ASSIGNED, not offered.  Every other setting below honours a value already
    # in the environment; these two must not, because they are not settings --
    # they are what this file says it describes.  Honouring an inherited value
    # mislabels results as something they are not, and the first Derecho run
    # after the site/cluster rename did exactly that: a shell still exporting
    # HPCRUN_SITE=derecho from the old vocabulary, where that variable meant the
    # machine, put `site: derecho` into all 54 rows.  That value was not a typo,
    # it was correct the week before, which is precisely why no operator would
    # have thought to clear it.
    out.append(_assert("HPCRUN_SITE", d["site"], "site"))
    out.append(_assert("HPCRUN_CLUSTER", d["cluster"], "cluster"))
    out.append("")
    out.append("#-- scheduler " + "-" * 60)
    out.append(_assign("HPCRUN_SCHEDULER", sched["kind"], "scheduler.kind"))
    out.append(_assign("HPCRUN_SUBMIT", sched["submit"], "scheduler.submit"))
    out.append(_assign("HPCRUN_QUEUE", sched["queue"], "scheduler.queue"))
    if sched.get("walltime_max"):
        out.append(_assign("HPCRUN_WALLTIME_MAX", sched["walltime_max"],
                           "scheduler.walltime_max"))
    if sched.get("place"):
        out.append("# Job-wide placement policy, its own directive rather than part of the")
        out.append("# select chunk.  Only stated where the queue's default is not what this")
        out.append("# site wants.")
        out.append(_assign("HPCRUN_PLACE", sched["place"], "scheduler.place"))
    out.append("")

    out.append("#-- node geometry: fallbacks, never measurements " + "-" * 26)
    out.append("# The job probes lscpu and topology.json carries THAT answer.  These")
    out.append("# are what can be known before there is a node to ask, which is when")
    out.append("# an illegal ranks x threads is still cheap to reject.")
    subs = sf.subclusters
    if not subs:
        out += _node_lines(node, "node", _assign)
    else:
        names = sorted(subs)
        out.append("#")
        out.append("# One arm per sub-cluster, chosen by HPCRUN_SUBCLUSTER when this file is")
        out.append("# sourced.  The chosen arm ASSIGNS its geometry rather than offering it:")
        out.append("# the sub-cluster is the override, and a value inherited from a shell")
        out.append("# that sourced this file for a different node type would describe the")
        out.append("# wrong hardware.  Keys an arm does not state are unset, for the same")
        out.append("# reason.  An unknown name leaves no geometry at all, which every")
        out.append("# consumer refuses by name.")
        out.append(_assert("HPCRUN_SUBCLUSTERS", " ".join(names), "subclusters"))
        out.append("[ -n \"${HPCRUN_SUBCLUSTER:-}\" ] || %s"
                   % _assert("HPCRUN_SUBCLUSTER", sf.default_subcluster,
                             "default_subcluster"))
        every = [var for _, var in NODE_VARS] + ["HPCRUN_NCPUS",
                 "HPCRUN_TOPOLOGY_MODE", "HPCRUN_NODE_SELECT", "HPCRUN_TARGET_ARCH",
                 "HPCRUN_GPUS_PER_NODE", "HPCRUN_GPU_VENDOR", "HPCRUN_GPU_MODEL"]
        out.append("case \"${HPCRUN_SUBCLUSTER}\" in")
        for name in names:
            entry = subs[name]
            out.append("    %s)" % name)
            if entry.get("description"):
                out.append("        # " + " ".join(entry["description"].split()))
            if not entry.get("verified", True):
                out.append("        # UNVERIFIED: no job has run on this node type yet.")
            lines = _node_lines(entry["node"], "subclusters.%s.node" % name, _assert,
                                comments=False)
            stated = set(l.split("=", 1)[0] for l in lines if "=" in l)
            out += ["        " + l for l in lines]
            out.append("        HPCRUN_SUBCLUSTER_VERIFIED='%d'"
                       % (1 if entry.get("verified", True) else 0))
            missing = [v for v in every if v not in stated]
            if missing:
                out.append("        unset " + " ".join(missing))
            out.append("        ;;")
        out.append("    *)")
        out.append("        unset " + " ".join(every + ["HPCRUN_SUBCLUSTER_VERIFIED"]))
        out.append("        ;;")
        out.append("esac")
    out.append("")

    if subs:
        out.append("#-- each node type's own environment " + "-" * 37)
        out += _case("bench_site_node_env",
                     dict((n, ["%s=%s" % (k, v) for k, v in
                               sorted((subs[n].get("env") or {}).items())])
                          for n in names if subs[n].get("env")),
                     names,
                     comment="NAME=VALUE, space separated, for every job on this node type\n"
                             "(subclusters.<name>.env).  The launcher sets each per rank, as a\n"
                             "default a variant's own setting overrides.")
        out.append("")

    out.append("#-- the container " + "-" * 56)
    out.append(_assign("HPCRUN_CONTAINER_RUNTIME", cont["runtime"],
                       "container.runtime"))
    out.append(_assign("HPCRUN_BINDS", " ".join(cont["binds"]), "container.binds"))
    out.append("# Bound only where the directory exists: apptainer treats a missing bind")
    out.append("# SOURCE as fatal, so an unconditional bind of a filesystem this machine")
    out.append("# may lack turns 'that mount is absent' into 'the job will not start'.")
    out.append(_assign("HPCRUN_BINDS_IF_PRESENT",
                       " ".join(cont.get("binds_if_present") or []),
                       "container.binds_if_present"))
    out.append("# host:container pairs, for a directory that must NOT land on top of the")
    out.append("# container's own tree.")
    out.append(_assign("HPCRUN_BIND_MAP",
                       " ".join("%s:%s" % (k, v)
                                for k, v in sorted((cont.get("bind_map") or {}).items())),
                       "container.bind_map"))
    out.append("# LD_LIBRARY_PATH inside the container, in order, after whatever the MPI")
    out.append("# overlay prepends.  A * entry is a glob and takes its newest match.")
    out.append(_assign("HPCRUN_LIB_DIRS", " ".join(cont.get("lib_dirs") or []),
                       "container.lib_dirs"))
    out.append("")

    out.append("#-- host modules " + "-" * 57)
    out += _case("bench_site_compiler_module", mods.get("compiler_map") or {},
                 sorted(mods.get("compiler_map") or {}),
                 comment="Container compiler tag to host module.  The host MPI that\n"
                         "displaces the container's must be built with a compatible\n"
                         "compiler, and the tag in the image name is what names which.")
    out.append("")
    out += _case("bench_site_mpi_module", mods.get("mpi_map") or {}, FAMILIES,
                 comment="Container MPI family to host module.  Empty means the host MPI is\n"
                         "already in the default environment and there is nothing to load.")
    out.append("")
    out += _case("bench_site_mpi_unload", mods.get("unload_when") or {}, FAMILIES,
                 comment="Modules to drop first, because one left loaded by a previous image\n"
                         "would put its own mpiexec and libraries ahead of this family's.")
    out.append("")

    out.append("#-- the host-MPI recipe, per container MPI family " + "-" * 25)
    out += _case("bench_site_mpi_launcher",
                 dict((f, s["launcher"]) for f, s in mpi.items()), FAMILIES,
                 comment="Which mpiexec dialect emits this family's placement flags.")
    out.append("")
    out += _case("bench_site_mpi_overlay",
                 dict((f, s["overlay"]) for f, s in mpi.items()), FAMILIES,
                 comment="Which recipe in hpcrun/lib/make_apptainer_launcher.sh swaps the host\n"
                         "MPI in.  A name, not a description: the recipe body encodes\n"
                         "reasoning, and reasoning does not belong in a data file.")
    out.append("")
    out += _case("bench_site_mpi_root",
                 dict((f, s["root"]) for f, s in mpi.items() if s.get("root")),
                 FAMILIES,
                 comment="Where the host MPI is installed, for an overlay that binds its whole\n"
                         "tree.  Literal text: a ${NAME} in it is expanded by the recipe, once\n"
                         "the MPI module that sets NAME has been loaded.")
    out.append("")
    out += _case("bench_site_mpi_env",
                 dict((f, ["%s=%s" % (k, v)
                           for k, v in sorted((s.get("env") or {}).items())])
                      for f, s in mpi.items()),
                 FAMILIES,
                 comment="NAME=VALUE, space separated, set inside the container for this\n"
                         "family.  Where a workaround specific to this machine goes.")
    out.append("")
    out += _case("bench_site_mpi_preload",
                 dict((f, list(s["preload"])) for f, s in mpi.items() if s.get("preload")),
                 FAMILIES,
                 comment="Host libraries the host MPI needs and an image's app is not linked\n"
                         "with, preloaded inside the container for every image of this\n"
                         "family.  Literal text: a ${NAME} is expanded by the launcher.")
    out.append("")

    hostlibs = d.get("host_libraries") or {}
    if hostlibs:
        names = sorted(hostlibs)
        out.append("#-- host libraries an experiment may preload " + "-" * 29)
        out.append("# By name, from a variant's host_library:.  The runner preloads the files")
        out.append("# inside the container (LD_PRELOAD) for that variant's cells and sets the")
        out.append("# env, the way the MPI recipe puts the host's MPI in.  Literal text: a")
        out.append("# ${NAME} is expanded by the runner.")
        out.append(_assert("HPCRUN_HOST_LIBRARIES", " ".join(names), "host_libraries"))
        out += _case("bench_site_host_library_preload",
                     dict((n, list(hostlibs[n]["preload"])) for n in names), names)
        out += _case("bench_site_host_library_env",
                     dict((n, ["%s=%s" % (k, v) for k, v in
                               sorted((hostlibs[n].get("env") or {}).items())])
                          for n in names), names)
        out.append("")

    software = d.get("host_software") or {}
    if software:
        names = sorted(software)
        out.append("#-- host software an app may require " + "-" * 37)
        out.append("# By name, from an app's requires.host_software.  The launcher binds the")
        out.append("# path at the mount (or at itself) and puts lib_dirs, under the mount, on")
        out.append("# LD_LIBRARY_PATH.  Literal text: ${mpi} is the image's MPI family and")
        out.append("# any other ${NAME} is expanded by the launcher, after the host modules.")
        out.append(_assert("HPCRUN_HOST_SOFTWARE", " ".join(names), "host_software"))
        out += _case("bench_site_host_software_path",
                     dict((n, software[n]["path"]) for n in names), names)
        out += _case("bench_site_host_software_mount",
                     dict((n, software[n]["mount"]) for n in names
                          if software[n].get("mount")), names)
        out += _case("bench_site_host_software_lib_dirs",
                     dict((n, list(software[n]["lib_dirs"])) for n in names
                          if software[n].get("lib_dirs")), names)
        out += _case("bench_site_host_software_version",
                     dict((n, software[n]["version"]) for n in names
                          if software[n].get("version")), names)
        out.append("")

    out.append("#-- the module environment every job starts from " + "-" * 26)
    out.append("# Order is the content, so this is a list rather than one command.")
    out.append("# Silenced because Lmod narrates every step; a failure still comes back")
    out.append("# through the return status, and modules.txt records the result anyway.")
    out.append("# Without set -u: the job runs under it, and a site script that reads an")
    out.append("# unset variable (the 26.10 test stack's use_modules reads HPC_SYSTEM)")
    out.append("# would otherwise kill the job here, silently.  local - restores it.")
    out.append("bench_site_modules () {")
    out.append("    local -")
    out.append("    set +u")
    out.append("    {")
    steps = list(mods["bootstrap"])
    for i, step in enumerate(steps):
        joiner = " && \\" if i < len(steps) - 1 else ""
        out.append("        %s%s" % (_safe(step, "modules.bootstrap"), joiner))
    out.append("    } >/dev/null 2>&1")
    out.append("}")
    out.append("")

    out.append("export HPCRUN_SITE HPCRUN_CLUSTER HPCRUN_SCHEDULER HPCRUN_SUBMIT HPCRUN_QUEUE")
    out.append("export HPCRUN_CORES_PER_NODE HPCRUN_SMT HPCRUN_TOPOLOGY_MODE")
    out.append("export HPCRUN_CONTAINER_RUNTIME HPCRUN_BINDS HPCRUN_BINDS_IF_PRESENT")
    out.append("export HPCRUN_BIND_MAP HPCRUN_LIB_DIRS")
    if sf.subclusters:
        out.append("export HPCRUN_SUBCLUSTERS HPCRUN_SUBCLUSTER HPCRUN_SUBCLUSTER_VERIFIED")
    if d.get("host_libraries"):
        out.append("export HPCRUN_HOST_LIBRARIES")
    if d.get("host_software"):
        out.append("export HPCRUN_HOST_SOFTWARE")
    # With sub-clusters, a key any entry states is exported; `export` of a
    # name an arm has unset marks it without giving it a value.
    nodes = [e["node"] for e in sf.subclusters.values()] or [node]
    def stated(key):
        return any(n.get(key) is not None for n in nodes) or None
    optional = [("HPCRUN_WALLTIME_MAX", sched.get("walltime_max")),
                ("HPCRUN_SOCKETS", stated("sockets")),
                ("HPCRUN_SMT_STRIDE", stated("smt_stride")),
                ("HPCRUN_CORES_PER_L3", stated("cores_per_l3")),
                ("HPCRUN_CORES_PER_NUMA", stated("cores_per_numa")),
                ("HPCRUN_NCPUS", stated("ncpus")),
                ("HPCRUN_TARGET_ARCH", stated("target_arch")),
                ("HPCRUN_NODE_SELECT", stated("select")),
                ("HPCRUN_GPUS_PER_NODE HPCRUN_GPU_VENDOR", stated("gpus")),
                ("HPCRUN_GPU_MODEL",
                 any((n.get("gpus") or {}).get("model") for n in nodes) or None),
                ("HPCRUN_PLACE", sched.get("place"))]
    present = [name for name, value in optional if value is not None]
    if present:
        out.append("export " + " ".join(present))
    out += _paths_lines(sf)
    out.append(END)
    return "\n".join(out) + "\n"


# Where each scheduler says a job was submitted from: the default results root.
SUBMIT_DIR_VAR = {"pbspro": "PBS_O_WORKDIR", "slurm": "SLURM_SUBMIT_DIR"}


def _expanding(text, where):
    """Text for a DOUBLE-quoted assignment, expanded when the profile is sourced.

    _safe has already allowed nothing but ${NAME} to carry a dollar, so there
    is no command substitution to fear; each ${NAME} becomes ${NAME:-} so an
    unset variable reads as empty under `set -u` rather than ending the job.
    """
    return VAR_REF.sub(lambda m: m.group(0)[:-1] + ":-}", _safe(text, where))


def _paths_lines(sf):
    """The defaults for whatever the operator left blank at the top of the file.

    Generated, not hand-written, because nothing in it is a property of the
    operator: every cluster.sh used to carry the same ten lines below the
    block, which a new cluster's file -- written by sitegen alone -- lacked.
    """
    d = sf.data
    kind = d["scheduler"]["kind"]
    paths = d.get("paths") or {}
    out = ["",
           "#-- paths the top of this file left blank " + "-" * 33,
           "# sites/<site>/<cluster>/ is three levels below the repository root, where",
           "# hpcrun/ and sif/ are, so a profile inside a checkout finds both from its",
           "# own location.  A copy outside one (~/.config/hpcrun/cluster.sh) must set",
           "# HPCRUN_ROOT at the top instead.",
           "_CLUSTER_HERE=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"",
           "if [ -z \"${HPCRUN_ROOT:-}\" ] && [ -x \"${_CLUSTER_HERE}/../../../hpcrun/runner.sh\" ]; then",
           "    HPCRUN_ROOT=\"$(cd \"${_CLUSTER_HERE}/../../../hpcrun\" && pwd)\"",
           "fi",
           "if [ -z \"${HPCRUN_IMAGE_DIR:-}\" ] && [ -d \"${HPCRUN_ROOT:-}/../sif\" ]; then",
           "    HPCRUN_IMAGE_DIR=\"$(cd \"${HPCRUN_ROOT}/../sif\" && pwd)\"",
           "fi",
           "# Results go where the job was submitted from, unless the top says otherwise.",
           ": \"${HPCRUN_RESULTS_ROOT:=${%s:-$(pwd)}}\""
           % SUBMIT_DIR_VAR.get(kind, "PWD")]
    if paths.get("scratch") or paths.get("scratch_fallback"):
        out.append("# Scratch: paths.scratch, then paths.scratch_fallback.")
        for key in ("scratch", "scratch_fallback"):
            if paths.get(key):
                out.append("[ -n \"${HPCRUN_SCRATCH:-}\" ] || HPCRUN_SCRATCH=\"%s\""
                           % _expanding(paths[key], "paths." + key))
    out.append("export HPCRUN_ROOT HPCRUN_IMAGE_DIR HPCRUN_RESULTS_ROOT HPCRUN_SCRATCH")
    return out


def operator_header(sf):
    """The hand-edited top of a NEW cluster.sh: the operator's overrides, all
    blank, so the file works as written.  sitegen writes it once, when the file
    does not exist yet, and never touches it again."""
    c, site = sf.name, sf.site
    return """#!/bin/bash
#===============================================================================
# sites/%(site)s/%(c)s/cluster.sh -- what a job needs to know about %(c)s.
#
# Sourced by every job, before anything else.  Two halves:
#
#   THE TOP is yours: four optional paths -- the checkout, the images, where
#   results go, which scratch.  Blank, each is worked out (see the end of the
#   generated block).  Set one only when the default is wrong for you.
#
#   THE GENERATED BLOCK, between the markers, is the machine: written by
#   hpcrun/sitegen from ../../%(site)s.yaml and ../%(c)s.yaml.  Edit the YAML,
#   not the block; hpcrun/sitegen --check fails while it is stale.
#
# Any setting also honours a value already in the environment, so a one-off
# `HPCRUN_QUEUE=debug hpcrun/submit ...` wins over this file.
#===============================================================================

# The runner: your clone's hpcrun/.  Blank works inside the checkout.
HPCRUN_ROOT="${HPCRUN_ROOT:-}"

# Where the .sif images live.  Blank means the clone's sif/.
HPCRUN_IMAGE_DIR="${HPCRUN_IMAGE_DIR:-}"

# Where results directories are created.  Blank means where you submit from.
HPCRUN_RESULTS_ROOT="${HPCRUN_RESULTS_ROOT:-}"

# Big, fast, purgeable space.  Blank means the site's (paths.scratch).
HPCRUN_SCRATCH="${HPCRUN_SCRATCH:-}"

""" % {"c": c, "site": site}


#-------------------------------------------------------------------------------
# Image sets, and the images.mk that hands them to sif/Makefile
#-------------------------------------------------------------------------------

# What a sub-cluster's images: may replace, each key on its own.  The OS and the
# MPI families stay cluster-wide: they follow the host's modules, which are the
# same on every node type.
NODE_IMAGE_KEYS = ("target", "march", "gpu", "compilers", "apps")


def node_images(sf, subcluster=None):
    """The images: block one node type builds and runs: the cluster's, with
    each key a sub-cluster states replacing the cluster's, key by key.

    Derecho's a100 states gpu, compilers and apps and takes the cluster's
    target, since its CPU is the CPU nodes' Milan; Casper's node types state
    only their own target.  {} is a cluster with no images: at all.
    """
    images = dict(sf.data.get("images") or {})
    if not images:
        return {}
    own = (sf.subclusters.get(subcluster) or {}).get("images") if subcluster else None
    for key in NODE_IMAGE_KEYS:
        if own and key in own:
            images[key] = own[key]
    return images


def image_target(sf, subcluster=None):
    """(target, march) the app images for one node type are built for.

    ("", {}) is a node type whose app images are built at the base image's own
    flags.
    """
    images = node_images(sf, subcluster)
    return images.get("target", ""), images.get("march") or {}


def gpu_target(sf, subcluster=None):
    """(runtime, target, arch) of one node type's GPU images: ("", "", "") for
    CPU images, and a target of "" for device code built for every major
    architecture, the base image's default."""
    gpu = node_images(sf, subcluster).get("gpu") or {}
    return gpu.get("runtime", ""), gpu.get("target", ""), gpu.get("arch", "")


def node_types(sf):
    """[sub-cluster name], the default first and the rest by name; [None] for
    a cluster without sub-clusters."""
    subs = sf.subclusters
    if not subs:
        return [None]
    return sorted(subs, key=lambda n: (n != sf.default_subcluster, n))


def _suffix(target):
    return ("-" + target) if target else ""


EXCLUDE_KEYS = (("compiler", "compilers"), ("mpi", "mpi"), ("app", "apps"))


def _names(value):
    return [value] if isinstance(value, str) else list(value)


def excluded(images, compiler, family, app=None):
    """Whether images.exclude drops this combination of the crossing.

    An entry matches when every key it states names this image's value; an
    entry with no app drops the base image and every app built on it, one
    with an app drops only that app's images.  The factory's own matrix
    excludes the same way (gcc16 with openmpi, which does not build).
    """
    have = {"compiler": compiler, "mpi": family, "app": app}
    for entry in images.get("exclude") or []:
        if app is None and "app" in entry:
            continue
        if all(have[key] in _names(entry[key]) for key, _ in EXCLUDE_KEYS
               if key in entry):
            return True
    return False


def contract_only(app):
    """Whether an app's image carries only its contract: apps/<app>/contract-only,
    beside its build.sh.  Nothing in it is compiled, so its tag names no CPU or
    GPU target and its build gets no target flags (GpuNodesPlan.md, D3) --
    NVIDIA's binaries, which the site installs and binds in (D8)."""
    apps = os.path.join(os.path.dirname(sites_dir()), "apps")
    return os.path.isfile(os.path.join(apps, app, "contract-only"))


def _builds(sf, subcluster):
    """One dict per app image one node type runs, plus its base images.

    The tag carries everything that makes a build different: the base's GPU
    runtime (leap-nvhpc-mpich-cuda), the app, the CPU target and the GPU
    target -- leap-nvhpc-mpich-cuda-<app>-znver3-sm80.
    """
    images = node_images(sf, subcluster)
    target, march = image_target(sf, subcluster)
    runtime, gtarget, garch = gpu_target(sf, subcluster)
    bases = ["%s-%s-%s%s" % (images["os"], compiler, family, _suffix(runtime))
             for family in images["mpi"] for compiler in images["compilers"]
             if not excluded(images, compiler, family)]
    apps = []
    for app in images.get("apps") or []:
        for family in images["mpi"]:
            for compiler in images["compilers"]:
                if excluded(images, compiler, family, app):
                    continue
                base = "%s-%s-%s%s" % (images["os"], compiler, family, _suffix(runtime))
                if contract_only(app):
                    apps.append({"os": images["os"], "compiler": compiler,
                                 "mpi": family, "app": app, "base_tag": base,
                                 "tag": base + "-" + app, "target": "", "march": "",
                                 "gpu": runtime, "gpu_target": "", "gpu_arch": ""})
                    continue
                apps.append({"os": images["os"], "compiler": compiler,
                             "mpi": family, "app": app, "base_tag": base,
                             "tag": base + "-" + app + _suffix(target) + _suffix(gtarget),
                             "target": target,
                             "march": march.get(compiler, march.get("default", "")),
                             "gpu": runtime, "gpu_target": gtarget,
                             "gpu_arch": garch})
    return bases, apps


def _union(lists):
    out = []
    for items in lists:
        out.extend(i for i in items if i not in out)
    return out


def image_sets(sf, subcluster=None):
    """{set name: [.sif, ...]}, in the order a sweep should run them.

    `<cluster>` is the base set, every compiler crossed with every MPI family;
    `<cluster>-<app>` is the same images with that app layered on, and with the
    target they were built for when the description states one --
    leap-oneapi-mpich-hpcg-znver3.sif.  MPI is the outer loop, so each family's
    images are adjacent -- which is how the Makefile listed Derecho's six before
    this was generated.

    A set keeps the cluster's name on every node type, and resolves to the
    images of the one `subcluster` names: casper-hpcg is the znver4 builds on
    htc-genoa and the cascadelake ones on htc-cascadelake, and `derecho` is the
    six CPU images on cpu and the -cuda ones on a100.  A node type that does
    not run an app has no set for it.  With no sub-cluster named, a set is
    every node type's images, which is what `make` builds.
    """
    if not sf.data.get("images"):
        return {}
    names = [subcluster] if subcluster else node_types(sf)
    builds = [_builds(sf, n) for n in names]
    sets = {sf.name: [b + ".sif" for b in _union(bases for bases, _ in builds)]}
    for app in _union([e["app"] for e in apps] for _, apps in builds):
        sets["%s-%s" % (sf.name, app)] = [
            t + ".sif" for t in
            _union([e["tag"] for e in apps if e["app"] == app] for _, apps in builds)]
    return sets


def app_builds(sf):
    """What the app workflow builds for this cluster: one dict per app image.

    The same crossing as image_sets, plus what the build needs and the set
    names do not carry -- the base image's tag, and the flags for this
    compiler and GPU.  Every node type's, each image once, so one dispatch
    builds both of Casper's targets, or Derecho's CPU and GPU images.  Read by
    apps/matrix.py, which is the workflow's only view of the cluster
    descriptions.
    """
    if not sf.data.get("images"):
        return []
    entries = [e for n in node_types(sf) for e in _builds(sf, n)[1]]
    out = []
    for app in _union([[e["app"] for e in entries]]):
        for e in entries:
            if e["app"] == app and all(o["tag"] != e["tag"] for o in out):
                out.append(e)
    return out


def target_conflicts(sfs):
    """Targets two clusters, or two node types, spell differently -- one tag
    that would mean two builds, which is the rule the target exists to keep.
    A GPU target is held to the same rule."""
    seen, out = {}, []
    for sf in sfs:
        for n in node_types(sf):
            name = "%s/%s" % (sf.name, n) if n else sf.name
            target, march = image_target(sf, n)
            _, gtarget, garch = gpu_target(sf, n)
            for kind, t, spelled in (("target", target, march),
                                     ("GPU target", gtarget, garch)):
                if not t:
                    continue
                key = (kind, t)
                if key in seen and seen[key][1] != spelled:
                    out.append("%s %s is spelled %r by %s and %r by %s"
                               % (kind, t, seen[key][1], seen[key][0], spelled, name))
                seen.setdefault(key, (name, spelled))
    return out


def render_images_mk(sf, source_rel=None):
    """sites/<site>/<cluster>/images.mk: the cluster's sets as make variables.

    The whole file is generated; there is no hand-edited half, because nothing
    about it is a property of the operator.  Its `_site` line is what tells
    sif/Makefile whose sif_env.sh applies.
    """
    source_rel = source_rel or source_label(sf)
    sets = image_sets(sf)
    c = sf.name
    out = ["# images.mk -- %s's image sets, for sif/Makefile." % c,
           "#",
           "# Written from %s.  Do not edit: the next" % source_rel,
           "# `hpcrun/sitegen %s --write` overwrites it, and hpcrun/tests/test_bench.sh" % c,
           "# fails while it is stale.  Change the YAML instead.",
           "#",
           "# Included by sif/Makefile, so `make %s` builds the set below." % c,
           ""]
    if not sets:
        out += ["# %s states no images:, so it has no sets to build." % c, "",
                "HPCRUN_CLUSTERS += %s" % c,
                "%s_site := %s" % (c, sf.site)]
        return "\n".join(out) + "\n"

    out += ["HPCRUN_CLUSTERS += %s" % c,
            "%s_site := %s" % (c, sf.site),
            ""]
    names = [c] + sorted(n for n in sets if n != c)
    for name in names:
        var = name.replace("-", "_") + "_images"
        files = sets[name]
        out.append("%s := %s" % (var, " \\\n    ".join(files)))
    out.append("cluster_images += " + " ".join(
        "$(%s_images)" % n.replace("-", "_") for n in names))
    # Which of them come from the app repository, so the Makefile need not
    # guess it from a suffix.
    out.append("app_images += " + " ".join(
        "$(%s_images)" % n.replace("-", "_") for n in names if n != c))
    out.append("")
    for name in names:
        var = name.replace("-", "_") + "_images"
        out.append("%s: $(%s)" % (name, var))
        out.append("echo-%s:" % name)
        out.append("\t@echo \"$(%s)\"" % var)
    out.append(".PHONY: " + " ".join(names + ["echo-" + n for n in names]))
    return "\n".join(out) + "\n"


#-------------------------------------------------------------------------------
# Splicing the block into site.sh
#-------------------------------------------------------------------------------

def split(text):
    """(before, generated, after).  `generated` is None when there is no block."""
    start = text.find(BEGIN)
    if start < 0:
        return text, None, ""
    end = text.find(END, start)
    if end < 0:
        raise BenchError(
            "site.sh has a %s marker with no %s" % (BEGIN.strip("# >"), END.strip("# <")),
            EXIT_ERROR,
            ["the generated block is not closed, so there is no way to tell",
             "what is generated and what somebody wrote by hand"])
    end = text.index("\n", end + len(END)) + 1
    return text[:start], text[start:end], text[end:]


def splice(text, block):
    before, generated, after = split(text)
    if generated is None:
        if before and not before.endswith("\n\n"):
            before = before.rstrip("\n") + "\n\n"
        return before + block
    return before + block + after
