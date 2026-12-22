"""experiment -- load an experiment file and expand it into jobs and cells.

This is the whole of what phase 3 moves out of shell.  `submit_placement_matrix.sh`
knew one matrix -- six images, one job each -- because it was written around it.
Here the matrix is data: which axes exist, which are crossed, and which of them
ONE job iterates.

    axes            images x apps x placements x omp_variants
    sweep.matrix    the axes actually crossed
    sweep.per_job   the subset ONE job iterates; the rest become separate jobs

So `per_job: [placements, omp_variants]` is today's behaviour -- one job per
image, every decomposition inside it -- and `per_job: []` is one cell per job,
which is what a six-hour application wants.  That trade is a line in a file
rather than an edit to a submitter.

THE ONE THING per_job MAY NOT HOLD

Images and apps.  A job builds its launcher once, resolves one app contract, and
records one `ldd` and one run.meta -- all of which are properties of an image and
an app, and none of which change between cells.  Letting either vary inside a job
would mean re-deriving them per cell and a results directory that no longer
describes a single thing.  Rejected with EXIT_CONFIG rather than accepted into a
job.env the runner would half-honour.

GEOMETRY

`ranks_per_node x threads` has exactly two legal products, and rejecting the rest
is the point:

    cores_per_node          one thread per physical core
    cores_per_node x smt    one thread per hardware thread -- both SMT siblings
                            compute; the ONLY way to engage SMT, and unrelated to
                            OMP_PLACES, which at the smaller product changes only
                            a thread's mask, never how many cores do work

Anything else is refused unless `allow_undersubscribed`, because --cpu-bind depth
packs consecutively from core 0: a smaller product does not idle the spare cores,
it crowds every rank onto the lowest-numbered ones -- the low chiplets on Derecho,
the first socket on a two-socket Intel node.  That is a wrong answer that looks
like a valid data point, which is the worst kind.

A placement that means to leave cores idle says how many, with
`idle_cores_per_node`, and is then held to the rest: ranks_per_node x
cores_per_rank must equal cores_per_node minus the idle cores.  The runner, not
the launcher, chooses which cores are idle, spread over the sockets and their
L3 groups (lib/idle_cores.sh), and pins each rank itself.  Each socket's busy
cores must divide by cores_per_rank, or a rank would cross sockets; and the job
must hold its nodes whole (exclusive), or the idle cores are someone else's.
"""

import os

from . import BenchError, EXIT_CONFIG, EXIT_GEOMETRY
from . import schema as schema_mod
from . import cluster as cluster_mod
from . import jobfile
from . import yamlish

AXES = ("images", "apps", "placements", "omp_variants", "variants")
JOB_ONLY_AXES = ("images", "apps")

EXPERIMENT_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                              "experiments")


class Cell(object):
    """One measured configuration: an image, an app, a placement, an OMP variant.

    `name` is what the cell's artifacts are named with -- placement_<name>.out,
    run_<name>/ -- so it has to be unique within its job or two cells silently
    overwrite each other's report and run directory.  The OMP variant joins the
    placement name only when a job actually iterates more than one, so the
    common single-variant sweep keeps the short names people already read in a
    results directory.
    """

    def __init__(self, image, app, placement, omp, qualify_omp=False,
                 variant=None, qualify_variant=False):
        self.image = image
        self.app = app
        self.placement = placement
        self.omp = omp
        self.variant = variant or {"name": "default"}
        self.name = placement["name"]
        if qualify_omp:
            self.name += "-" + omp["name"]
        if qualify_variant:
            self.name += "-" + self.variant["name"]


class Job(object):
    """One scheduler submission: fixed image and app, a list of cells."""

    def __init__(self, key, image, app, cells, defaults):
        self.key = key
        self.image = image
        self.app = app
        self.cells = cells
        # A placement may state its own node count; the expansion has already
        # refused a job whose cells disagree on it.
        self.nodes = cells[0].placement.get("nodes", defaults["nodes"]) \
            if cells else defaults["nodes"]
        self.walltime = defaults["walltime"]
        self.repeats = defaults["repeats"]
        self.scale = app.get("scale") or defaults["scale"]
        self.target_seconds = app.get("target_seconds") or defaults["target_seconds"]
        self.run_timeout = defaults.get("run_timeout")

    @property
    def tag(self):
        return self.image[:-4] if self.image.endswith(".sif") else self.image


class Experiment(object):
    def __init__(self, path, data, cluster):
        self.path = path
        self.data = data
        self.cluster = cluster
        self.name = os.path.splitext(os.path.basename(path))[0]
        self.account = data.get("account")

        d = data.get("defaults") or {}
        self.defaults = {
            "nodes": d.get("nodes", 1),
            "walltime": d.get("walltime", "00:30:00"),
            "queue": d.get("queue") or cluster.queue,
            "repeats": d.get("repeats", 1),
            "scale": d.get("scale", "node"),
            "target_seconds": d.get("target_seconds", 60),
            "run_timeout": d.get("run_timeout"),
            "allow_undersubscribed": bool(d.get("allow_undersubscribed", False)),
            "exclusive": bool(d.get("exclusive", True)),
        }
        self.matrix = list(data["sweep"]["matrix"])
        self.per_job = list(data["sweep"].get("per_job") or [])

        # The queue's own limit, from the site description.  Caught here rather
        # than left to the scheduler because qsub rejects the whole submission:
        # a matrix of thirty jobs is refused on the first one, having already
        # written thirty results directories.
        limit = cluster.walltime_max
        if limit and _seconds(self.defaults["walltime"]) > _seconds(limit):
            raise BenchError(
                "walltime %s is longer than %s allows (%s)"
                % (self.defaults["walltime"], cluster.name, limit), EXIT_CONFIG,
                ["scheduler.walltime_max for cluster %s" % cluster.name,
                 "raise it there if the queue's limit has changed, or ask for less"])


def _seconds(hms):
    """HH:MM:SS to seconds.  The schema has already checked the shape."""
    try:
        h, m, s = (int(part) for part in str(hms).split(":"))
    except ValueError:
        return 0
    return h * 3600 + m * 60 + s


def resolve_path(name):
    """An experiment name, a path, or a path without its extension."""
    for candidate in (name,
                      name + ".yaml", name + ".json",
                      os.path.join(EXPERIMENT_DIR, name),
                      os.path.join(EXPERIMENT_DIR, name + ".yaml"),
                      os.path.join(EXPERIMENT_DIR, name + ".json")):
        if os.path.isfile(candidate):
            return candidate
    known = sorted(f for f in os.listdir(EXPERIMENT_DIR)
                   if f.endswith((".yaml", ".json"))) if os.path.isdir(EXPERIMENT_DIR) else []
    raise BenchError("no experiment %r" % name, EXIT_CONFIG,
                     ["known experiments in %s:" % EXPERIMENT_DIR] +
                     ["    " + os.path.splitext(k)[0] for k in known])


def load(name, cluster_name=None, start=None, subcluster=None):
    path = resolve_path(name)
    try:
        data = yamlish.load(path)
    except yamlish.YamlError as exc:
        raise BenchError("%s does not parse" % path, EXIT_CONFIG, [str(exc)])
    if not isinstance(data, dict):
        raise BenchError("%s is not a mapping" % path, EXIT_CONFIG)

    # Said in words rather than left to the schema, whose answer would be
    # "must be 2" and one line about an unknown key, neither naming the fix.
    if data.get("schema") == 1:
        raise BenchError(
            "%s is a version-1 experiment" % path, EXIT_CONFIG,
            ["version 2 renamed one key and added one:",
             "    schema: 1               ->  schema: 2",
             "    images: {from_make: X}  ->  images: {set: X}",
             "    subcluster: <name>      optional, for a cluster with sub-clusters",
             "nothing else changed"])

    problems = schema_mod.validate(data, "experiment")
    if problems:
        raise BenchError("%s fails hpcrun/schema/experiment.json" % path,
                         EXIT_CONFIG, problems)

    cluster = cluster_mod.load(cluster_name or data["cluster"], start,
                               subcluster or data.get("subcluster"))
    exp = Experiment(path, data, cluster)
    _check_semantics(exp)
    return exp


def _check_semantics(exp):
    """The rules a JSON Schema cannot state, because they relate two fields."""
    problems = []
    images = exp.data["images"]
    if ("set" in images) == ("list" in images):
        problems.append("images: give exactly one of set or list")

    for axis in exp.per_job:
        if axis not in exp.matrix:
            problems.append("sweep.per_job: %r is not in sweep.matrix" % axis)
        if axis in JOB_ONLY_AXES:
            problems.append(
                "sweep.per_job: %r cannot vary inside one job -- a job builds one "
                "launcher, resolves one app contract and records one run.meta" % axis)

    # No silent caps: an axis with real choices in it must be crossed, or those
    # choices are dropped by omission and the sweep quietly measures less than
    # the file says.
    for axis in AXES:
        entries = exp.data.get(axis) or []
        if axis == "images":
            continue
        if len(entries) > 1 and axis not in exp.matrix:
            problems.append("sweep.matrix: %r has %d entries but is not crossed; "
                            "all but the first would be dropped silently"
                            % (axis, len(entries)))

    # A variant's env is the user's, layered on the harness's.  Names the
    # harness or the placement owns would be overwritten under it -- or would
    # overwrite it -- so they are refused rather than resolved by precedence.
    for variant in exp.data.get("variants") or []:
        lib = variant.get("host_library")
        if lib and lib not in exp.cluster.host_libraries:
            problems.append(
                "variants.%s.host_library: %s is not a host library of cluster %s "
                "(it declares: %s)" % (variant["name"], lib, exp.cluster.name,
                                       ", ".join(exp.cluster.host_libraries) or "none"))
        if lib and set(variant.get("env") or {}) & {"LD_PRELOAD", "APPTAINERENV_LD_PRELOAD",
                                                  "SINGULARITYENV_LD_PRELOAD"}:
            problems.append(
                "variants.%s: host_library and a preload in env both say what to "
                "preload; use one" % variant["name"])
        for key in sorted(variant.get("env") or {}):
            if key.startswith("HPCRUN_") or key.startswith("BENCH_") or \
                    key in ("OMP_NUM_THREADS", "OMP_PROC_BIND", "OMP_PLACES"):
                problems.append(
                    "variants.%s.env: %s belongs to the harness or the placement; "
                    "set OMP_* through omp_variants and placements"
                    % (variant["name"], key))

    for axis in ("apps", "placements", "omp_variants", "variants"):
        seen = set()
        for entry in exp.data.get(axis) or []:
            label = entry.get("label") or entry["name"]
            if label in seen:
                problems.append("%s: two entries labelled %r -- give one a "
                                "distinct `label`" % (axis, label))
            seen.add(label)

    for name, profile in (exp.data.get("profiles") or {}).items():
        for field, axis, key in (("placement", "placements", "name"),
                                 ("omp", "omp_variants", "name"),
                                 ("variant", "variants", "name"),
                                 ("app", "apps", "label")):
            want = profile.get(field)
            if want is None:
                continue
            have = [e.get("label") or e[key if key in e else "name"]
                    for e in exp.data.get(axis) or []]
            if want not in have:
                problems.append("profiles.%s.%s: %r is not one of %s"
                                % (name, field, want, ", ".join(have) or "(none)"))

    if problems:
        raise BenchError("%s is not a usable experiment" % exp.path,
                         EXIT_CONFIG, problems)


def image_list(exp):
    images = exp.data["images"]
    if "list" in images:
        return list(images["list"])
    return exp.cluster.image_set(images["set"])


def span(placement):
    """The cores one rank of this placement is bound to: cores_per_rank, which
    is its threads unless the placement spreads fewer threads over more cores."""
    return placement.get("cores_per_rank", placement["threads"])


def idle_problem(exp, placement):
    """Why a placement with idle_cores_per_node cannot be laid out, or None.
    The same split as lib/idle_cores.sh: sockets as evenly as the count divides,
    the first sockets taking the extra core."""
    name = placement["name"]
    idle = placement["idle_cores_per_node"]
    cores = exp.cluster.cores_per_node
    sockets = exp.cluster.sockets or 1
    if idle >= cores:
        return ("placement %r: %d idle cores on a %d-core node leaves none busy"
                % (name, idle, cores))
    if not exp.defaults["exclusive"]:
        return ("placement %r: idle cores need the node to itself; with "
                "defaults.exclusive: false they are not idle but someone else's"
                % name)
    product = placement["ranks_per_node"] * span(placement)
    busy = cores - idle
    if product != busy:
        return ("placement %r: %d ranks/node x %d cores a rank = %d, but %d of %d "
                "cores idle leaves %d busy. The product must equal the busy cores."
                % (name, placement["ranks_per_node"], span(placement), product,
                   idle, cores, busy))
    if cores % sockets:
        return None             # the runner judges what the node really is
    per_socket = cores // sockets
    for s in range(sockets):
        kept = per_socket - (idle // sockets + (1 if s < idle % sockets else 0))
        if kept % span(placement):
            return ("placement %r: socket %d keeps %d busy cores, which %d-core "
                    "ranks do not divide, so a rank would cross sockets. Choose "
                    "idle cores that leave each socket a multiple of cores_per_rank."
                    % (name, s, kept, span(placement)))
    return None


def geometry_problem(exp, placement):
    """Why this placement's ranks x cores a rank is not a legal product, or None."""
    cores = exp.cluster.cores_per_node
    smt = exp.cluster.smt or 1
    if span(placement) < placement["threads"]:
        return ("placement %r: %d threads on cores_per_rank %d puts two threads on "
                "a core. Ask for that with the threads alone (the SMT product), "
                "not with a span narrower than the threads."
                % (placement["name"], placement["threads"], span(placement)))
    if placement.get("idle_cores_per_node"):
        return idle_problem(exp, placement)
    product = placement["ranks_per_node"] * span(placement)
    if product in (cores, cores * smt):
        return None
    if exp.defaults["allow_undersubscribed"]:
        return None
    how = "under" if product < cores else "over"
    return ("placement %r: %d ranks/node x %d cores a rank = %d, which %ssubscribes a "
            "%d-core node (legal products: %d, or %d with SMT). --cpu-bind depth "
            "packs from core 0, so this crowds every rank onto the lowest-numbered "
            "rather than %s. To leave cores idle on purpose, say how many with "
            "idle_cores_per_node, and the runner spreads them; or set "
            "defaults.allow_undersubscribed: true if packing is the experiment."
            % (placement["name"], placement["ranks_per_node"], span(placement),
               product, how, cores, cores, cores * smt,
               "idling the spare cores" if how == "under" else "failing"))


def expand(exp, profile=None, images=None):
    """The jobs this experiment would submit, in submission order."""
    axes = _axis_values(exp, profile, images)

    problems = [geometry_problem(exp, p) for p in axes["placements"]]
    problems = [p for p in problems if p]
    if problems:
        raise BenchError("%s asks for a geometry this site cannot run" % exp.path,
                         EXIT_GEOMETRY, problems)

    job_axes = [a for a in exp.matrix if a not in exp.per_job]
    cell_axes = [a for a in exp.matrix if a in exp.per_job]

    # The job directory is named by its image, plus any OTHER job axis that
    # actually varies.  The image is always in the name because it is the thing
    # a results directory is about -- which is also why the six directories a
    # default sweep produces are exactly the six people already read today.
    # Anything constant across the sweep is stated once in job.env instead of
    # repeated down every path.
    naming = [a for a in job_axes if a != "images" and len(axes[a]) > 1]

    jobs = []
    for combo in _product([axes[a] for a in job_axes]):
        fixed = dict(zip(job_axes, combo))
        image = fixed.get("images", axes["images"][0])
        app = fixed.get("apps", axes["apps"][0])
        # More than one OMP variant inside a job means two cells can share a
        # placement name, which is a collision in every filename a cell writes.
        qualify_omp = ("omp_variants" in cell_axes and len(axes["omp_variants"]) > 1)
        qualify_variant = ("variants" in cell_axes and len(axes["variants"]) > 1)
        cells = []
        for cell_combo in _product([axes[a] for a in cell_axes]):
            varying = dict(zip(cell_axes, cell_combo))
            cells.append(Cell(
                image=image, app=app,
                # A cell takes each axis from what varies inside the job, else
                # from what this job fixed, else the axis's only entry.
                placement=varying.get("placements", fixed.get("placements",
                                                              axes["placements"][0])),
                omp=varying.get("omp_variants", fixed.get("omp_variants",
                                                          axes["omp_variants"][0])),
                qualify_omp=qualify_omp,
                variant=varying.get("variants", fixed.get("variants",
                                                          axes["variants"][0])),
                qualify_variant=qualify_variant))
        key = "-".join([_coord_name("images", image)] +
                       [_coord_name(a, fixed[a]) for a in naming])
        jobs.append(Job(key, image, app, cells, exp.defaults))

    # One job is one node count.  Placements that state different ones cannot
    # share a job: every cell of it would run on the largest.
    problems = []
    for job in jobs:
        counts = sorted(set(c.placement.get("nodes", exp.defaults["nodes"])
                            for c in job.cells))
        if len(counts) > 1:
            problem = ("placements of one job ask for %s nodes: a job has one node "
                       "count, so take placements out of sweep.per_job"
                       % " and ".join(str(n) for n in counts))
            if problem not in problems:
                problems.append(problem)
    if problems:
        raise BenchError("%s asks for a geometry this site cannot run" % exp.path,
                         EXIT_GEOMETRY, problems)

    # A span wider than the threads is only what it says under spread: close
    # packs the threads onto the first cores of the span and leaves the rest
    # idle, which is a smaller placement under this one's name.
    problems = []
    for job in jobs:
        for c in job.cells:
            if span(c.placement) > c.placement["threads"] and \
                    c.omp.get("OMP_PROC_BIND") != "spread":
                problem = ("placement %r spreads %d threads over %d cores, but OMP "
                           "variant %r binds %s: only OMP_PROC_BIND: spread puts "
                           "them across the span"
                           % (c.placement["name"], c.placement["threads"],
                              span(c.placement), c.omp["name"],
                              c.omp.get("OMP_PROC_BIND") or "by default"))
                if problem not in problems:
                    problems.append(problem)
    if problems:
        raise BenchError("%s asks for a geometry this site cannot run" % exp.path,
                         EXIT_GEOMETRY, problems)

    problems = []
    for job in jobs:
        problem = request_problem(exp, job)
        if problem and problem not in problems:
            problems.append(problem)
    if problems:
        raise BenchError("%s asks the scheduler for more than a node offers"
                         % exp.path, EXIT_GEOMETRY, problems)
    return jobs


def _cores_used(exp, placement):
    """Hardware cores one node's worth of this placement occupies."""
    cores = exp.cluster.cores_per_node
    smt = exp.cluster.smt or 1
    product = placement["ranks_per_node"] * span(placement)
    return product if product <= cores else -(-product // smt)


def request_problem(exp, job):
    """Why this job's select chunk cannot be granted, or None.

    Hardware cores and schedulable CPUs are two numbers, and on Casper's
    high-throughput nodes they differ by two.  A request above what PBS offers
    does not fail; it queues forever with nothing anywhere saying why, which is
    how the first whole-node Casper sweep spent its life.  So it is refused
    here, where the reason can still be printed.
    """
    offered = exp.cluster.ncpus
    ncpus, _ = jobfile.select_size(exp, job)
    where = exp.cluster.name + ("/" + exp.cluster.subcluster
                                if exp.cluster.subcluster else "")
    if ncpus > offered:
        return ("job %s asks for ncpus=%d per node, but %s offers at most %d"
                % (job.key, ncpus, where, offered))
    # Capped at the hardware: a product beyond every core is oversubscription,
    # which geometry_problem and allow_undersubscribed already rule on.  This
    # check is only about the cores the scheduler keeps back.
    need = min(max(_cores_used(exp, c.placement) for c in job.cells),
               exp.cluster.cores_per_node)
    if need > ncpus:
        return ("a cell of job %s needs %d cores per node, but a node of %s "
                "can only be requested with %d (node.ncpus; it has %d cores). "
                "Ask for fewer ranks x threads, or set defaults.exclusive: false "
                "and allow_undersubscribed: true for a plumbing check."
                % (job.key, need, where, ncpus, exp.cluster.cores_per_node))
    return None


def _axis_values(exp, profile, images):
    values = {
        "images": images if images is not None else image_list(exp),
        "apps": list(exp.data["apps"]),
        "placements": list(exp.data["placements"]),
        "omp_variants": list(exp.data.get("omp_variants") or
                             [{"name": "default"}]),
        "variants": list(exp.data.get("variants") or [{"name": "default"}]),
    }
    if profile is None:
        return values

    named = (exp.data.get("profiles") or {}).get(profile)
    if named is None:
        known = sorted(exp.data.get("profiles") or {})
        raise BenchError("no profile %r in %s" % (profile, exp.path), EXIT_CONFIG,
                         ["profiles defined: " + (", ".join(known) or "(none)")])
    if named.get("images"):
        values["images"] = list(named["images"])
    for field, axis in (("placement", "placements"), ("omp", "omp_variants"),
                        ("variant", "variants"), ("app", "apps")):
        want = named.get(field)
        if want is not None:
            values[axis] = [e for e in values[axis]
                            if (e.get("label") or e["name"]) == want]
    for field in ("nodes", "repeats"):
        if field in named:
            exp.defaults[field] = named[field]
    return values


def _coord_name(axis, value):
    if axis == "images":
        return value[:-4] if value.endswith(".sif") else value
    return value.get("label") or value["name"]


def _product(pools):
    out = [[]]
    for pool in pools:
        out = [row + [item] for row in out for item in pool]
    return out
