#!/bin/bash
#-------------------------------------------------------------------------------
# test_bench.sh -- the host side of the runner, checked with no cluster.
#
#     ./test_bench.sh
#
# No PBS, no container, no node hours.  Everything here is a property of the
# config format and the expansion, which is exactly the part that has to be
# right before a job is worth queueing -- and the part a schema exists to make
# checkable in a second.
#
# What it covers:
#
#   both YAML readers agree      PyYAML and the built-in subset, on every file
#                                we ship.  They are two implementations of one
#                                format, and this is the only thing that stops
#                                them drifting.
#   the shipped files validate   experiments against experiment.json, contracts
#                                against app.json
#   the schema catches mistakes  and with the RIGHT exit code, because the exit
#                                code is the interface
#   the reference is current     schema/README.md is generated from the schemas,
#                                and every key is either described or listed as
#                                not described yet
#   validate and submit agree    on the same file, the same exit code.  They
#                                share one gate (checks.preflight); this is what
#                                stops a caller growing a check of its own.
#   the expansion is right       job and cell counts, per_job semantics, the
#                                job.env <-> runner.sh contract
#   generated jobs are complete  no unfilled @PLACEHOLDER@, and a job.env that
#                                bash can actually source
#
# Run it after any edit under hpcrun/.  Adding an experiment should need no edit
# here; adding a config KEY should need one line in the schema and none here.
#-------------------------------------------------------------------------------
# HERE is hpcrun/, not this tests/ directory: every path below is written from
# where the tools themselves live.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${HERE}" || exit 1

TMP="$(mktemp -d)"; trap 'rm -rf "${TMP}"' EXIT
pass=0 fail=0

ok   () { echo "  ok    $1"; pass=$((pass + 1)); }
bad  () { echo "  FAIL  $1"; shift; [ $# -gt 0 ] && printf '        %s\n' "$@"; fail=$((fail + 1)); }
want () { # want <description> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected: $2" "got:      $3"; fi
}

# Every check runs against THIS checkout's site profiles, never an operator's
# ~/.config copy: the numbers below depend on which images the Makefile lists.
# Default to Derecho, which is what the hand-written cases below assume, and
# override per file where an experiment names a different machine -- a second
# site is exactly the thing that made a single pinned profile wrong.
export HPCRUN_SITE_CONF="${HERE}/../sites/ncar/derecho/cluster.sh"

conf_for () { # conf_for <experiment.yaml> -- the profile that file's cluster: names
    local cluster
    cluster="$(sed -n 's/^cluster:[[:space:]]*//p' "$1" | head -1)"
    echo "${HERE}"/../sites/*/"${cluster:-derecho}"/cluster.sh
}

# A directory of empty files standing in for the .sif set, so the image check
# has something to find.  An empty file is enough: nothing here opens one.
export HPCRUN_IMAGE_DIR="${TMP}/img"
mkdir -p "${HPCRUN_IMAGE_DIR}"
# Of Derecho's base set only the a100's -cuda pair: with a CPU base image
# present, the runner's exec test below would get far enough to write its
# records into the working directory.
for img in $(cd ../sif && make --no-print-directory echo-derecho-hpcg echo-casper echo-casper-hpcg) \
           $(cd ../sif && make --no-print-directory echo-derecho | tr ' ' '\n' | grep -- '-cuda\.sif$'); do
    : > "${HPCRUN_IMAGE_DIR}/${img}"
done

echo "bench host side"
echo

#-- the two YAML readers agree, file by file -----------------------------------
echo "yaml readers"
for f in experiments/*.yaml ../sites/*.yaml ../sites/*/*.yaml tests/fixtures/app.d/*/app.yaml ../apps/*/app.d/app.yaml; do
    python3 - "$f" <<'PY' && ok "$(basename "$(dirname "$f")")/$(basename "$f"): PyYAML == built-in reader" \
                          || bad "$(basename "$(dirname "$f")")/$(basename "$f"): the two readers disagree"
import sys
sys.path.insert(0, ".")
from benchlib import yamlish
text = open(sys.argv[1]).read()
if not yamlish.HAVE_PYYAML:
    sys.exit(0)                    # nothing to compare against; not a failure
a = yamlish.loads(text)
b = yamlish._Fallback(text, sys.argv[1]).parse()
sys.exit(0 if a == b else 1)
PY
done

#-- everything we ship validates -----------------------------------------------
echo
echo "shipped files"
for f in experiments/*.yaml; do
    HPCRUN_SITE_CONF="$(conf_for "$f")" ./validate "$f" >/dev/null 2>&1
    rc=$?
    # 5 is image-missing, which depends on what is on this disk, not on the file.
    if [ "${rc}" -eq 0 ] || [ "${rc}" -eq 5 ]; then ok "$(basename "$f") validates"
    else bad "$(basename "$f") does not validate (exit ${rc})" \
             "$(HPCRUN_SITE_CONF="$(conf_for "$f")" ./validate "$f" 2>&1 | tail -5)"; fi
done
./validate --app tests/fixtures/app.d/*/app.yaml ../apps/*/app.d/app.yaml >/dev/null 2>&1 \
    && ok "every app.yaml satisfies hpcrun/schema/app.json" \
    || bad "an app.yaml fails hpcrun/schema/app.json" "$(./validate --app tests/fixtures/app.d/*/app.yaml ../apps/*/app.d/app.yaml 2>&1)"

# A GPU app's requirements, and the one rule between them a schema cannot state.
printf 'app: g\nbinary: /x\nrequires: {gpu: cuda, gpu_aware_mpi: true, host_software: [bench]}\n' \
    > "${TMP}/gpu_app.yaml"
./validate --app "${TMP}/gpu_app.yaml" >/dev/null 2>&1
want "an app may require a GPU, GPU-aware MPI and host software" 0 "$?"
printf 'app: g\nbinary: /x\nrequires: {gpu_aware_mpi: true}\n' > "${TMP}/gpu_app.yaml"
./validate --app "${TMP}/gpu_app.yaml" >/dev/null 2>&1
want "GPU-aware MPI without a GPU is config-invalid (3)" 3 "$?"
printf 'app: g\nbinary: /x\nrequires: {gpu: rocm}\n' > "${TMP}/gpu_app.yaml"
./validate --app "${TMP}/gpu_app.yaml" >/dev/null 2>&1
want "a GPU runtime nothing supports is config-invalid (3)" 3 "$?"
printf 'app: g\nbinary: /x\nrequires: cuda\n' > "${TMP}/gpu_app.yaml"
out="$(./validate --app "${TMP}/gpu_app.yaml" 2>&1)"
want "a requires: that is not a mapping is config-invalid (3), not a traceback" \
    "3 no-traceback" "$? $(case "${out}" in *Traceback*) echo traceback ;; *) echo no-traceback ;; esac)"

#-- the reference is generated, so it cannot be stale or incomplete quietly -----
echo
echo "schema reference"
./schemadoc --check >/dev/null 2>&1 \
    && ok "schema/README.md matches the schemas" \
    || bad "schema/README.md is stale -- run ./schemadoc --write" \
           "$(./schemadoc --check 2>&1)"
./schemadoc --missing >/dev/null 2>&1 \
    && ok "every schema key is described, or listed in schema/undocumented.txt" \
    || bad "schema/undocumented.txt no longer matches the schemas" \
           "$(./schemadoc --missing 2>&1)"

#-- identity is asserted, not offered -------------------------------------------
# Every generated SETTING honours a value already in the environment; the two
# identity variables must not.  A shell still exporting HPCRUN_SITE=derecho from
# before the site/cluster rename -- where that variable meant the machine, so
# the value was correct the week before -- put `site: derecho` into all 54 rows
# of the first Derecho run on the new layout.  Nothing was wrong with the
# profile, the job or the numbers; only the label.
echo
echo "identity"
idout="$(bash -c '
    export HPCRUN_SITE=derecho HPCRUN_CLUSTER=casper HPCRUN_QUEUE=develop
    . "$1" >/dev/null 2>&1
    echo "site=${HPCRUN_SITE} cluster=${HPCRUN_CLUSTER} queue=${HPCRUN_QUEUE}"
' _ "${HERE}/../sites/ncar/derecho/cluster.sh" 2>&1)"
want "an inherited identity is overwritten by the profile" \
     "site=ncar cluster=derecho queue=develop" "${idout}"

#-- one ~/.config copy must not answer for every machine ------------------------
# The path ~/.config/hpcrun/cluster.sh has no cluster in it, so a copy made for one
# machine used to answer a request for another -- and a Site takes its name from
# the profile it read, so an experiment saying `site: casper` ran Derecho's core
# count, bind list and MPI recipe without a word.  Nothing in the results would
# have said so, which is why this is tested rather than documented.
echo
echo "profile search"
( export XDG_CONFIG_HOME="${TMP}/xdg"
  mkdir -p "${XDG_CONFIG_HOME}/hpcrun"
  cp ../sites/ncar/derecho/cluster.sh "${XDG_CONFIG_HOME}/hpcrun/cluster.sh"
  unset HPCRUN_SITE_CONF HPCRUN_ROOT

  # Asking for derecho: the copy matches and is used.
  got="$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import cluster
print(cluster.find_conf("derecho"))' 2>&1)"
  case "${got}" in
      "${XDG_CONFIG_HOME}"/*) echo "  ok    a matching ~/.config copy is used" ;;
      *) echo "  FAIL  a matching ~/.config copy was skipped"; echo "        ${got}" ;;
  esac

  # Asking for casper: the copy names derecho, so it must be passed over for
  # the checkout's own casper profile.
  got="$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import cluster
print(cluster.find_conf("casper"))' 2>&1)"
  case "${got}" in
      *"/casper/cluster.sh") echo "  ok    a ~/.config copy for another cluster is skipped" ;;
      *) echo "  FAIL  a Derecho ~/.config copy answered a Casper request"; echo "        ${got}" ;;
  esac

  # Naming the wrong profile outright is explicit, and still refused: an
  # override may say WHERE a profile is, never which machine it describes.
  out="$(HPCRUN_SITE_CONF="${XDG_CONFIG_HOME}/hpcrun/cluster.sh" ./validate casper-hpcg 2>&1)"
  case "${out}" in
      *"describes cluster 'derecho'"*)
          echo "  ok    an explicitly named wrong-cluster profile is refused" ;;
      *) echo "  FAIL  HPCRUN_SITE_CONF pointing at another cluster was accepted" ;;
  esac

  # HPCRUN_ROOT names the clone, and the clone has a profile per cluster: from
  # outside any checkout, with a Derecho copy in ~/.config, each cluster still
  # gets its own profile.  This is what lets one home directory shared by
  # Derecho and Casper need no copy at all.
  for c in derecho casper; do
      got="$(cd "${TMP}" && HPCRUN_ROOT="${HERE}" python3 -c 'import sys
sys.path.insert(0, sys.argv[1])
from benchlib import cluster
print(cluster.find_conf(sys.argv[2], start="."))' "${HERE}" "${c}" 2>&1)"
      case "${got}" in
          "$(cd "${HERE}/.." && pwd)/sites/ncar/${c}/cluster.sh")
              echo "  ok    HPCRUN_ROOT finds the clone's ${c} profile from outside it" ;;
          *) echo "  FAIL  HPCRUN_ROOT did not find the clone's ${c} profile"; echo "        ${got}" ;;
      esac
  done

  # And the PBS scripts' own search, which must agree with the host's.
  for pbs in ../sites/ncar/derecho/App_benchmarker_derecho.pbs \
             ../sites/ncar/derecho/Placement_derecho.pbs; do
      fn="$(sed -n '/^_profile_cluster ()/p; /^_find_cluster_conf ()/,/^}/p' "${pbs}")"
      got="$(cd "${TMP}" && HPCRUN_ROOT="${HERE}" bash -c "${fn}"'
          _find_cluster_conf "$1" casper' _ "${TMP}" 2>&1)"
      case "${got}" in
          "$(cd "${HERE}/.." && pwd)/sites/ncar/casper/cluster.sh")
              echo "  ok    $(basename "${pbs}") finds a profile through HPCRUN_ROOT" ;;
          *) echo "  FAIL  $(basename "${pbs}") ignored HPCRUN_ROOT"; echo "        ${got:-<nothing>}" ;;
      esac
  done
) | tee "${TMP}/search.out"
pass=$((pass + $(grep -c '^  ok ' "${TMP}/search.out")))
fail=$((fail + $(grep -c '^  FAIL' "${TMP}/search.out")))

#-- the descriptions, and the profiles generated from them ---------------------
# sites/<site>.yaml and sites/<site>/<cluster>.yaml together are the single
# statement of what a machine is; the generated block of cluster.sh is what
# every job actually sources.  Nothing else compares them, so a stale profile
# would go on describing the machine as it was and no job would notice -- and
# it goes stale when EITHER file changes, which a hand-written profile could
# never have caught.
echo
echo "cluster descriptions"
./sitegen --check >/dev/null 2>&1 \
    && ok "every cluster.sh matches the two files it is generated from" \
    || bad "a cluster profile is stale -- run ./sitegen --write" "$(./sitegen --check 2>&1)"

# The generated block is spliced between markers, so regenerating must be a
# no-op and the hand-edited settings above it must survive untouched.  If they
# did not, a regeneration would silently discard an operator's paths.
before="$(sed '/BEGIN GENERATED/,$d' ../sites/ncar/derecho/cluster.sh)"
./sitegen derecho --write >/dev/null 2>&1
after="$(sed '/BEGIN GENERATED/,$d' ../sites/ncar/derecho/cluster.sh)"
want "regenerating leaves the hand-edited half alone" "${before}" "${after}"
./sitegen --check >/dev/null 2>&1
want "regenerating is idempotent" 0 "$?"

# images.mk is generated whole from the images: block, and a hand edit to it is
# exactly the drift it exists to prevent.
cp ../sites/ncar/casper/images.mk "${TMP}/images.mk.keep"
echo '# a hand edit' >> ../sites/ncar/casper/images.mk
./sitegen --check >/dev/null 2>&1
want "a hand-edited images.mk fails --check" 1 "$?"
cp "${TMP}/images.mk.keep" ../sites/ncar/casper/images.mk

# The six, in the order the Makefile listed them by hand before 4.7c, so the
# jobs of an existing sweep keep their order, each MPI family followed by the
# compilers under trial; gcc16 with openmpi is excluded, as the factory builds
# no such image.  Then the a100's two -cuda bases.
want "derecho's base set is the six and the trial's, less the excluded pair" \
    "leap-oneapi-mpich.sif leap-gcc14-mpich.sif leap-nvhpc-mpich.sif leap-aocc-mpich.sif leap-gcc16-mpich.sif leap-oneapi-openmpi.sif leap-gcc14-openmpi.sif leap-nvhpc-openmpi.sif leap-aocc-openmpi.sif leap-nvhpc-mpich-cuda.sif leap-nvhpc-openmpi-cuda.sif" \
    "$(cd ../sif && make --no-print-directory echo-derecho)"
# An exclude entry with an app drops only that app's images; without one, the
# base and everything on it.  A name the block does not list is a typo.
want "images.exclude drops by app, and by base with everything on it" \
    "hpcg 6 stream 9 gcc16-openmpi none | 2" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
sf = sitefile.load("derecho")
s = sitefile.image_sets(sf, "cpu")
print("hpcg", len(s["derecho-hpcg"]), "stream", len(s["derecho-stream"]),
      "gcc16-openmpi", "none" if not [i for v in s.values() for i in v
                                       if "gcc16-openmpi" in i] else "some", "|",
      end=" ")
sf.data["images"]["exclude"].append({"compiler": "gcc61", "app": "hpgc"})
print(len([p for p in sitefile.cross_checks(sf.data) if "exclude" in p]))')"
# A sub-cluster's images: replaces the cluster's key by key: the cpu nodes run
# the nine, the a100 nodes only nvhpc on -cuda bases, and no CPU app.
want "derecho's base set on each node type is its own" \
    "cpu 9 derecho-blas,derecho-heffte,derecho-hpcg,derecho-hpl,derecho-stream | a100 leap-nvhpc-mpich-cuda.sif leap-nvhpc-openmpi-cuda.sif derecho-nvhpl,derecho-nvstream" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
sf = sitefile.load("derecho")
c, g = sitefile.image_sets(sf, "cpu"), sitefile.image_sets(sf, "a100")
print("cpu", len(c["derecho"]), ",".join(sorted(k for k in c if k != "derecho")), "|",
      "a100", " ".join(g["derecho"]), ",".join(sorted(k for k in g if k != "derecho")) or "-")')"
# An app on a GPU node type: the -cuda base, then the app, the CPU target and
# the GPU target, so one tag is still one build; and the build gets both flags.
want "a GPU node type's app image names its base, its CPU target and its GPU target" \
    "leap-nvhpc-mpich-cuda-gpuapp-znver3-sm80 from leap-nvhpc-mpich-cuda -tp=zen3 -arch=sm_80 | cpu has none" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
sf = sitefile.load("derecho")
sf.data["subclusters"]["a100"]["images"]["apps"] = ["gpuapp"]
e = [e for e in sitefile.app_builds(sf) if e["app"] == "gpuapp"]
print(e[0]["tag"], "from", e[0]["base_tag"], e[0]["march"], e[0]["gpu_arch"], "|",
      "cpu has none" if "derecho-gpuapp" not in sitefile.image_sets(sf, "cpu") else "cpu has it")')"
# A contract-only app (apps/<app>/contract-only) compiles nothing: its tag
# names neither target, and its build is given no target flags (D3).
want "a contract-only app's image names no target and gets no flags" \
    "leap-nvhpc-mpich-cuda-nvstream from leap-nvhpc-mpich-cuda [] [] [] []" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
e = [e for e in sitefile.app_builds(sitefile.load("derecho")) if e["app"] == "nvstream"]
print(e[0]["tag"], "from", e[0]["base_tag"],
      *["[%s]" % e[0][k] for k in ("target", "march", "gpu_target", "gpu_arch")])')"
# Casper's node types each state their own target, so `make casper-hpcg` builds
# the openmpi half once for each -- and nothing for a cluster-wide target.
want "casper's hpcg set is the openmpi half, for each node type's target" \
    "leap-oneapi-openmpi-hpcg-znver4.sif leap-gcc14-openmpi-hpcg-znver4.sif leap-nvhpc-openmpi-hpcg-znver4.sif leap-oneapi-openmpi-hpcg-cascadelake.sif leap-gcc14-openmpi-hpcg-cascadelake.sif leap-nvhpc-openmpi-hpcg-cascadelake.sif" \
    "$(cd ../sif && make --no-print-directory echo-casper-hpcg)"
want "one casper dispatch builds both targets, each once" \
    "$(cd ../sif && make --no-print-directory echo-casper-hpcg | sed 's/\.sif//g')" \
    "$(python3 ../apps/matrix.py casper --apps hpcg | python3 -c 'import json, sys
print(" ".join(e["tag"] for e in json.load(sys.stdin)["include"]))')"
want "a node type's set is its own target's images, under the cluster's name" \
    "leap-oneapi-openmpi-hpcg-cascadelake.sif leap-gcc14-openmpi-hpcg-cascadelake.sif leap-nvhpc-openmpi-hpcg-cascadelake.sif" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
print(" ".join(sitefile.image_sets(sitefile.load("casper"), "htc-cascadelake")["casper-hpcg"]))')"
# The workflow builds from the same description, so what it publishes and what
# `make` pulls are one list: same tags, the target in each, and each compiler's
# own spelling of it.
want "the app workflow's matrix is the set the Makefile pulls" \
    "$(cd ../sif && make --no-print-directory echo-derecho-hpcg | sed 's/\.sif//g')" \
    "$(python3 ../apps/matrix.py derecho --apps hpcg | python3 -c 'import json, sys
print(" ".join(e["tag"] for e in json.load(sys.stdin)["include"]))')"
want "nvhpc is built with -tp=, the rest with -march=" "-march=znver3 -tp=zen3" \
    "$(python3 ../apps/matrix.py derecho --apps hpcg --mpis mpich --compilers 'gcc14 nvhpc' | python3 -c 'import json, sys
print(" ".join(e["march"] for e in json.load(sys.stdin)["include"]))')"
python3 ../apps/matrix.py casper --mpis mpich >/dev/null 2>&1
want "the matrix can narrow a cluster's set but never widen it" 2 "$?"
want "two clusters spelling one target differently is refused" 1 "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
a, b = sitefile.load("derecho"), sitefile.load("casper")
b.data["subclusters"]["htc-genoa"]["images"] = {"target": "znver3",
                                                "march": {"default": "-march=znver2"}}
print(len(sitefile.target_conflicts([a, b])))')"
want "two node types of one cluster spelling one target differently is refused" 1 "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
b = sitefile.load("casper")
b.data["subclusters"]["htc-cascadelake"]["images"] = {"target": "znver4",
                                                      "march": {"default": "-march=znver2"}}
print(len(sitefile.target_conflicts([b])))')"
want "two node types spelling one GPU target differently is refused" 1 "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
a, b = sitefile.load("derecho"), sitefile.load("casper")
b.data["subclusters"]["htc-genoa"]["images"]["gpu"] = {
    "runtime": "cuda", "target": "sm80", "arch": "-gencode=arch=compute_80,code=sm_80"}
print(len(sitefile.target_conflicts([a, b])))')"

want "the host reads the same set the Makefile builds" \
    "$(cd ../sif && make --no-print-directory echo-derecho-hpcg)" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
print(" ".join(sitefile.image_sets(sitefile.load("derecho"))["derecho-hpcg"]))')"

# A NEW cluster is one YAML file and `sitegen --write`: the profile it writes
# must work as it stands, with no hand-copied lines from another cluster.  In
# a throwaway clone -- hpcrun/ and sites/ side by side -- with a slurm cluster,
# so the scheduler-specific default is exercised too.
mkdir -p "${TMP}/clone"
cp -r "${HERE}" "${TMP}/clone/hpcrun"
mkdir -p "${TMP}/clone/sites/acme" "${TMP}/clone/sif"
printf 'schema: 1\nsite: acme\npaths: {scratch: "${ACME_SCRATCH}", scratch_fallback: /scratch/fallback}\n' \
    > "${TMP}/clone/sites/acme.yaml"
cat > "${TMP}/clone/sites/acme/newbox.yaml" <<'NEWBOX'
schema: 1
site: acme
cluster: newbox
verified: false
scheduler: {kind: slurm, submit: sbatch, queue: normal}
modules:
  bootstrap: [module load apptainer]
  mpi_map: {openmpi: openmpi}
node: {cores: 56, smt: 1}
container: {runtime: apptainer, binds: [/scratch]}
mpi:
  openmpi: {launcher: openmpi, overlay: host-openmpi, root: "${OMPI_ROOT}"}
NEWBOX
( cd "${TMP}/clone/hpcrun" && ./sitegen newbox --write >/dev/null 2>&1 && ./sitegen --check >/dev/null 2>&1 )
want "sitegen writes a new cluster's whole profile, and it checks clean" 0 "$?"
newprof="$(cd /tmp && env -i PATH="${PATH}" HOME="${HOME}" SLURM_SUBMIT_DIR=/submitted bash -c 'set -u
    . "$1" && echo "${HPCRUN_CLUSTER} ${HPCRUN_ROOT} ${HPCRUN_IMAGE_DIR} ${HPCRUN_RESULTS_ROOT} ${HPCRUN_SCRATCH}"' \
    _ "${TMP}/clone/sites/acme/newbox/cluster.sh" 2>&1)"
want "the new profile finds its clone, its images, slurm's submit dir and the fallback scratch" \
    "newbox ${TMP}/clone/hpcrun ${TMP}/clone/sif /submitted /scratch/fallback" "${newprof}"
grep -q '^HPCRUN_ROOT="${HPCRUN_ROOT:-}"$' "${TMP}/clone/sites/acme/newbox/cluster.sh" \
    && ok "the new profile has the operator's overrides at the top, blank" \
    || bad "the new profile has no operator section"

# A bootstrap that sources a site's own script, as Derecho's sources the 26.10
# test stack's use_modules.  Such scripts are not written for set -u, which
# every job runs under; one that read an unset variable killed all 37 jobs of
# 2026-12-21 inside bench_site_modules, with the message sent to /dev/null.
cat > "${TMP}/clone/use_stack" <<'STACK'
[[ -n $HPCRUN_TEST_SURELY_UNSET ]] && echo set
echo sourced > "${TMP_MARK}"
STACK
sed 's|^  bootstrap: \[module load apptainer\]|  bootstrap: ["source '"${TMP}"'/clone/use_stack"]|' \
    "${TMP}/clone/sites/acme/newbox.yaml" > "${TMP}/clone/sites/acme/newbox.yaml.new" \
    && mv "${TMP}/clone/sites/acme/newbox.yaml.new" "${TMP}/clone/sites/acme/newbox.yaml"
( cd "${TMP}/clone/hpcrun" && ./sitegen newbox --write >/dev/null 2>&1 )
want "a bootstrap may source a site script" 0 "$?"
srcout="$(cd /tmp && env -i PATH="${PATH}" HOME="${HOME}" TMP_MARK="${TMP}/mark" bash -c 'set -u
    . "$1" && bench_site_modules; echo "rc=$? nounset=$(case $- in *u*) echo on;; *) echo off;; esac)"' \
    _ "${TMP}/clone/sites/acme/newbox/cluster.sh" 2>&1)"
want "a sourced site script that reads an unset variable runs under a set -u job, and set -u is back after" \
    "rc=0 nounset=on sourced" "${srcout} $(cat "${TMP}/mark" 2>/dev/null)"

# clusterinit: the parts that read the machine, against canned answers, and a
# draft that a YAML reader accepts and sitegen refuses BY NAME until its TODOs
# are done -- a draft that loaded with placeholder values in it would be a
# description nobody had checked.
ci_out="$(python3 - <<'PY'
import importlib.machinery, importlib.util, json, os, tempfile, sys
loader = importlib.machinery.SourceFileLoader("ci", "clusterinit")
spec = importlib.util.spec_from_loader("ci", loader)
ci = importlib.util.module_from_spec(spec); loader.exec_module(ci)
nodes = {"nodes": {}}
for i in range(5):
    nodes["nodes"]["a%d" % i] = {"resources_available": {"cpu_type": "genoa", "ncpus": 62, "Qlist": "system,htc"}}
for i in range(2):
    nodes["nodes"]["g%d" % i] = {"resources_available": {"cpu_type": "milan", "ncpus": 128, "ngpus": 4, "Qlist": "nvgpu"}}
print(ci.pbs_node_types(None, json.dumps(nodes)))
print(ci.slurm_node_types("normal*|112|2:56:1\nnormal*|112|2:56:1\nskx|96|2:24:2\n"))
d = tempfile.mkdtemp()
for ident, ver, want in (("opensuse-leap", "15.6", "leap"), ("rocky", "9.4", "almalinux9"),
                         ("ubuntu", "24.04", "noble"), ("arch", "1", "")):
    open(os.path.join(d, "os"), "w").write('ID="%s"\nVERSION_ID="%s"\n' % (ident, ver))
    print(ci.os_name(os.path.join(d, "os"))[0] == want)
PY
)"
want "clusterinit groups PBS nodes by type, most numerous first" \
    "[('cpu_type=genoa', 62, 0, 5, ['htc']), ('cpu_type=milan', 128, 4, 2, ['nvgpu'])]" \
    "$(printf '%s\n' "${ci_out}" | sed -n 1p)"
want "clusterinit reads Slurm's partitions and sockets x cores x threads" \
    "[('normal', 112, 2, 56, 1, 2), ('skx', 96, 2, 24, 2, 1)]" \
    "$(printf '%s\n' "${ci_out}" | sed -n 2p)"
want "clusterinit maps a distro to a base-image OS, or to nothing" "True True True True" \
    "$(printf '%s\n' "${ci_out}" | sed -n '3,6p' | tr '\n' ' ' | sed 's/ $//')"
./clusterinit draft testsite/drafted --stdout > "${TMP}/drafted.yaml" 2>/dev/null
python3 -c 'import sys; sys.path.insert(0, ".")
from benchlib import yamlish; d = yamlish.load(sys.argv[1]); assert d["cluster"] == "drafted" and d["verified"] is False' \
    "${TMP}/drafted.yaml" 2>/dev/null \
    && ok "a draft parses, and says it is unverified" || bad "clusterinit's draft does not parse" "$(head -20 "${TMP}/drafted.yaml")"
mkdir -p "${TMP}/dsites/sites/testsite"
printf 'schema: 1\nsite: testsite\n' > "${TMP}/dsites/sites/testsite.yaml"
cp "${TMP}/drafted.yaml" "${TMP}/dsites/sites/testsite/drafted.yaml"
dout="$(python3 -c 'import sys; sys.path.insert(0, ".")
from benchlib import BenchError, sitefile
try:
    sitefile.load(sys.argv[1]); print("loaded")
except BenchError as e:
    print("refused: " + " | ".join(e.detail))' "${TMP}/dsites/sites/testsite/drafted.yaml" 2>&1)"
case "${dout}" in
    refused:*scheduler*) ok "sitegen refuses an unfinished draft, naming what is missing" ;;
    *) bad "an unfinished draft was not refused by name" "${dout}" ;;
esac

# Rules the schema cannot state, plus the generator's own refusal to quote a
# value it cannot safely write.  Each case is a file that is individually
# well-formed and still describes a machine no job could run on.
# Written into a throwaway sites/ tree, because a cluster file is only half a
# description now: load() must find the site file its `site:` key names.
cluster_case () { # cluster_case <description> <ok|reject> <yaml>
    mkdir -p "${TMP}/desc/sites/ncar"
    printf 'schema: 1\nsite: ncar\n' > "${TMP}/desc/sites/ncar.yaml"
    printf '%s\n' "$3" > "${TMP}/desc/sites/ncar/testville.yaml"
    out="$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import BenchError, sitefile
try:
    sitefile.render(sitefile.load(sys.argv[1]))
    print("ok")
except BenchError:
    print("reject")' "${TMP}/desc/sites/ncar/testville.yaml" 2>&1)"
    want "$1" "$2" "${out}"
}

cluster_base='schema: 1
site: ncar
cluster: testville
scheduler: {kind: pbspro, submit: qsub, queue: main}
modules:
  bootstrap: [module load apptainer]
  mpi_map: {openmpi: openmpi}
node: {cores: 64, smt: 1}
container: {runtime: apptainer, binds: [/glade]}
mpi:
  openmpi: {launcher: openmpi, overlay: host-openmpi, root: "${OMPI_ROOT}"}'

cluster_case "a good site description is accepted" ok "${cluster_base}"
cluster_case "host-openmpi with no root: is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/, root: "${OMPI_ROOT}"//')"

# The image set is axes, and each axis is checked against what the cluster can
# host: a compiler with no host module, or an MPI family mpi: does not list, is
# an image no job there could run.
cluster_images='images: {os: leap, compilers: [gcc14], mpi: [openmpi], apps: [hpcg]}'
cluster_case "an image set the cluster can host is accepted" ok \
    "$(printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/')
${cluster_images}"
cluster_case "an image set naming a compiler with no host module is refused" reject \
    "${cluster_base}
${cluster_images}"
cluster_case "an image set with a target and its march is accepted" ok \
    "$(printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/')
${cluster_images%\}}, target: znver3, march: {default: -march=znver3}}"
cluster_case "a target without its march is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/')
${cluster_images%\}}, target: znver3}"
cluster_case "a march without a target is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/')
${cluster_images%\}}, march: {default: -march=znver3}}"
cluster_case "a march for a compiler the set does not build is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/')
${cluster_images%\}}, target: znver3, march: {default: -march=znver3, nvhpc: -tp=zen3}}"
# A sub-cluster may state its own target, replacing the cluster's for its node
# type.  sub_images <a's images> <cluster images line>: two node types, a and b.
sub_images () {
    printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/;s/^node: .*$/default_subcluster: a\nsubclusters:\n  a: {node: {cores: 64, smt: 1}'"$1"'}\n  b: {node: {cores: 36, smt: 1}'"$2"'}/'
    echo "$3"
}
own4=', images: {target: znver4, march: {default: -march=znver4}}'
own_cl=', images: {target: cascadelake, march: {default: -march=cascadelake}}'
cluster_case "a node type's own target beside the cluster's is accepted" ok \
    "$(sub_images "${own4}" "" "${cluster_images%\}}, target: znver3, march: {default: -march=znver3}}")"
cluster_case "every node type its own target, and none for the cluster, is accepted" ok \
    "$(sub_images "${own4}" "${own_cl}" "${cluster_images}")"
cluster_case "a cluster target every node type replaces is refused" reject \
    "$(sub_images "${own4}" "${own_cl}" "${cluster_images%\}}, target: znver3, march: {default: -march=znver3}}")"
cluster_case "a node type's march for a compiler the set does not build is refused" reject \
    "$(sub_images ', images: {target: znver4, march: {default: -march=znver4, nvhpc: -tp=zen4}}' "${own_cl}" "${cluster_images}")"
cluster_case "a node type's target without its march is refused" reject \
    "$(sub_images ', images: {target: znver4}' "${own_cl}" "${cluster_images}")"
cluster_case "a node type's target with no images: block to build is refused" reject \
    "$(sub_images "${own4}" "${own_cl}" "")"
# A GPU node type: its node states the GPUs, its images: the runtime they need.
# gpu_sub <a's node keys> <a's images keys>: node type a beside a plain b.
gpu_sub () {
    printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/;s/^node: .*$/default_subcluster: b\nsubclusters:\n  a: {node: {cores: 64, smt: 1'"$1"'}, images: {'"$2"'}}\n  b: {node: {cores: 36, smt: 1}}/'
    echo "${cluster_images}"
}
nv=', gpus: {count: 4, vendor: nvidia, model: a100_40gb}'
cluster_case "a GPU node type with cuda images on nvidia GPUs is accepted" ok \
    "$(gpu_sub "${nv}" 'gpu: {runtime: cuda, target: sm80, arch: -arch=sm_80}, compilers: [gcc14], apps: []')"
cluster_case "cuda images on a node type that states no GPUs are refused" reject \
    "$(gpu_sub "" 'gpu: {runtime: cuda}')"
cluster_case "cuda images on another vendor's GPUs are refused" reject \
    "$(gpu_sub ', gpus: {count: 4, vendor: amd}' 'gpu: {runtime: cuda}')"
cluster_case "a GPU target without its arch is refused" reject \
    "$(gpu_sub "${nv}" 'gpu: {runtime: cuda, target: sm80}')"
cluster_case "a node type's compiler with no host module is refused" reject \
    "$(gpu_sub "${nv}" 'gpu: {runtime: cuda}, compilers: [nvhpc]')"
cluster_case "an image set naming an MPI family mpi: omits is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/^  mpi_map:/  compiler_map: {gcc14: gcc\/14.3.0}\n  mpi_map:/')
${cluster_images/openmpi/mpich}"
cluster_case "an unknown key is config-invalid" reject "${cluster_base}
bogus: 1"
cluster_case "a scheduler nobody implemented is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/kind: pbspro/kind: lsf/')"
cluster_case "an mpi family with no module mapping is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/mpi_map: {openmpi: openmpi}/mpi_map: {}/')"
cluster_case "a module mapping for a family mpi: omits is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/mpi_map: {openmpi: openmpi}/mpi_map: {openmpi: openmpi, mpich: ""}/')"
cluster_case "the Cray shim under the wrong launcher is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/overlay: host-openmpi/overlay: cray-mpich-abi/')"
cluster_case "cores_per_l3 larger than the node is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/{cores: 64, smt: 1}/{cores: 64, smt: 1, cores_per_l3: 128}/')"
cluster_case "an unknown MPI family is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed 's/  openmpi: {launcher/  intelmpi: {launcher/;s/mpi_map: {openmpi: openmpi}/mpi_map: {intelmpi: impi}/')"
cluster_case "a description with no cluster: is refused" reject \
    "$(printf '%s\n' "${cluster_base}" | sed '/^cluster: /d')"

# Sub-clusters: each entry states its node in full, a default is named, and no
# cluster-wide node: sits beside them to be half-inherited.
sc_base="$(printf '%s\n' "${cluster_base}" | sed '/^node: /d')
default_subcluster: a
subclusters:
  a: {node: {cores: 64, smt: 2, ncpus: 62}}
  b: {verified: false, node: {cores: 36, smt: 2}}"
cluster_case "sub-clusters with a default are accepted" ok "${sc_base}"
cluster_case "sub-clusters beside a cluster-wide node: are refused" reject "${sc_base}
node: {cores: 64, smt: 1}"
cluster_case "sub-clusters with no default are refused" reject \
    "$(printf '%s\n' "${sc_base}" | sed '/^default_subcluster/d')"
cluster_case "a default that is not a sub-cluster is refused" reject \
    "$(printf '%s\n' "${sc_base}" | sed 's/^default_subcluster: a/default_subcluster: c/')"
cluster_case "a default with no sub-clusters is refused" reject "${cluster_base}
default_subcluster: a"
cluster_case "ncpus beyond the hardware threads is refused" reject \
    "$(printf '%s\n' "${sc_base}" | sed 's/ncpus: 62/ncpus: 200/')"

# images: in a SITE file would be concatenated with each cluster's, not replaced.
mkdir -p "${TMP}/desc/sites/ncar"
printf 'schema: 1\nsite: ncar\nimages: {os: leap, compilers: [gcc14], mpi: [openmpi]}\n' \
    > "${TMP}/desc/sites/ncar.yaml"
printf '%s\n' "${cluster_base}" > "${TMP}/desc/sites/ncar/testville.yaml"
out="$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import BenchError, sitefile
try:
    sitefile.load(sys.argv[1]); print("ok")
except BenchError:
    print("reject")' "${TMP}/desc/sites/ncar/testville.yaml" 2>&1)"
want "an image set in a site file is refused" reject "${out}"

# The generator writes into a shell file every job sources, so a value it cannot
# spell safely is refused rather than quoted.  Quoting arbitrary text correctly
# is the kind of thing that works until the day it does not.
cluster_case "a host library with a preload is accepted" ok "${cluster_base}
host_libraries:
  mkl: {preload: [\"\${MKLROOT}/lib/libmkl_rt.so.2\"], env: {MKL_THREADING_LAYER: SEQUENTIAL}}"
cluster_case "a host library env value with a space is refused" reject "${cluster_base}
host_libraries:
  mkl: {preload: [/opt/mkl/libmkl_rt.so.2], env: {X: \"a b\"}}"
cluster_case "a host library with a relative preload is refused" reject "${cluster_base}
host_libraries:
  mkl: {preload: [lib/libmkl_rt.so.2]}"
# A preloaded file the container cannot see would be skipped with a warning.
with_preload () { printf '%s\n' "${cluster_base}" | sed "/^  openmpi:/s|}\$|, preload: [$1]}|"; }
cluster_case "an MPI preload under a bind is accepted" ok \
    "$(with_preload '/glade/lib/libxpmem.so.0, "${XPMEM}/libxpmem.so.0"')"
cluster_case "an MPI preload under no bind is refused" reject \
    "$(with_preload /opt/xpmem/lib64/libxpmem.so.0)"
cluster_case "an MPI preload under a bind-if-present is accepted" ok \
    "$(with_preload /opt/xpmem/lib64/libxpmem.so.0 \
       | sed 's|binds: \[/glade\]|binds: [/glade], binds_if_present: [/opt/xpmem]|')"
cluster_case "a value carrying a quote is refused, not quoted" reject \
    "${cluster_base%$'\n'*}
  openmpi: {launcher: openmpi, overlay: host-openmpi, env: {X: \"a'\\\"b\"}}"

# Host software: a directory, bound at a mount, with library directories under it.
cluster_case "host software with \${mpi}, a mount and lib_dirs is accepted" ok "${cluster_base}
host_software:
  bench: {version: \"1.0\", path: \"/glade/nv/bench_\${mpi}/cuda12\", mount: /opt/bench, lib_dirs: [lib]}
  comm: {path: \"\${NVROOT}/comm_libs\", lib_dirs: [nccl/lib, nvshmem/lib]}"
cluster_case "host software with a relative path is refused" reject "${cluster_base}
host_software:
  bench: {path: nv/bench}"
cluster_case "host software lib_dirs that climb out of it are refused" reject "${cluster_base}
host_software:
  bench: {path: /glade/nv, lib_dirs: [../lib]}"
cluster_case "host software mounted on the container's own tree is refused" reject "${cluster_base}
host_software:
  bench: {path: /glade/nv, mount: /usr}"
out="$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import sitefile
sf = sitefile.load("derecho")
sf.data["host_software"] = {
    "bench": {"version": "1.0", "path": "/glade/nv/bench_${mpi}", "mount": "/opt/bench",
              "lib_dirs": ["lib"]},
    "comm": {"path": "${NVROOT}/comm", "lib_dirs": ["nccl/lib", "nvshmem/lib"]}}
text = sitefile.render(sf)
for word in ("HPCRUN_HOST_SOFTWARE=", "bench   ) echo \x27/glade/nv/bench_${mpi}\x27",
             "comm    ) echo \x27${NVROOT}/comm\x27", "bench   ) echo \x27/opt/bench\x27",
             "comm    ) echo \x27nccl/lib nvshmem/lib\x27", "bench   ) echo \x271.0\x27",
             "export HPCRUN_HOST_SOFTWARE"):
    print("ok" if word in text else "missing: " + word)' 2>&1 | sort -u | tr '\n' ' ')"
want "sitegen writes host software into the profile, \${NAME} left literal" "ok " "${out}"

#-- exit codes are the interface -----------------------------------------------
echo
echo "exit codes"
base='schema: 2
cluster: derecho
defaults: {nodes: 1}
images: {list: [leap-oneapi-mpich-hpcg-znver3.sif]}
apps: [{name: hpcg}]
placements: [{name: pureMPI, ranks_per_node: 128, threads: 1}]
sweep: {matrix: [images, apps, placements], per_job: [placements]}'

case_exit () { # case_exit <description> <expected code> <yaml>
    printf '%s\n' "$3" > "${TMP}/case.yaml"
    ./validate "${TMP}/case.yaml" >/dev/null 2>&1
    want "$1" "$2" "$?"
}

case_exit "a good config exits 0"                 0 "${base}"
case_exit "an unknown key is config-invalid (3)"  3 "${base}
bogus: 1"
case_exit "a bad walltime is config-invalid (3)"  3 "${base}
defaults: {walltime: half an hour}"
case_exit "per_job outside matrix is invalid (3)" 3 "$(printf '%s\n' "${base}" | sed 's/per_job: \[placements\]/per_job: [omp_variants]/')"
case_exit "images in per_job is invalid (3)"      3 "$(printf '%s\n' "${base}" | sed 's/per_job: \[placements\]/per_job: [placements, images]/')"
case_exit "an uncrossed axis is invalid (3)"      3 "$(printf '%s\n' "${base}" | sed 's/matrix: \[images, apps, placements\]/matrix: [images, apps]/;s/threads: 1}\]/threads: 1}, {name: ccd, ranks_per_node: 16, threads: 8}]/')"
case_exit "a bad geometry is geometry-rejected (4)" 4 "$(printf '%s\n' "${base}" | sed 's/threads: 1}/threads: 3}/')"
case_exit "allow_undersubscribed permits it (0)"  0 "$(printf '%s\n' "${base}" | sed 's/threads: 1}/threads: 3}/;s/defaults: {nodes: 1}/defaults: {nodes: 1, allow_undersubscribed: true}/')"
# cores_per_rank: fewer threads spread over more cores.  The product held to
# the node is ranks x cores a rank, and only spread binding spreads them.
spread_case="$(printf '%s\n' "${base}" | sed 's/ranks_per_node: 128, threads: 1}/ranks_per_node: 1, threads: 64, cores_per_rank: 128}/')
omp_variants: [{name: spread, OMP_PROC_BIND: spread, OMP_PLACES: cores}]"
case_exit "64 threads spread over 128 cores is legal (0)" 0 "${spread_case}"
case_exit "...but not bound close (4)"           4 "$(printf '%s\n' "${spread_case}" | sed 's/OMP_PROC_BIND: spread/OMP_PROC_BIND: close/')"
case_exit "...nor over 64 cores of 128 (4)"      4 "$(printf '%s\n' "${spread_case}" | sed 's/cores_per_rank: 128/cores_per_rank: 64/;s/threads: 64/threads: 32/')"
case_exit "...nor narrower than its threads (4)" 4 "$(printf '%s\n' "${spread_case}" | sed 's/threads: 64, cores_per_rank: 128/threads: 128, cores_per_rank: 64/')"
printf '%s\n' "${spread_case}" > "${TMP}/case.yaml"
want "the job binds a rank to its span, and runs its threads" \
    "THREADS=64 CORES_PER_RANK=128 | ncpus=128" \
    "$(./submit "${TMP}/case.yaml" --dry-run --account X --results-dir "${TMP}/spread" >/dev/null 2>&1
       f="$(ls "${TMP}"/spread/*/job.env | head -1)"
       printf 'THREADS=%s CORES_PER_RANK=%s | ' \
           "$(sed -n "s/^HPCRUN_CELL_0_THREADS='*\([0-9]*\)'*/\1/p" "${f}")" \
           "$(sed -n "s/^HPCRUN_CELL_0_CORES_PER_RANK='*\([0-9]*\)'*/\1/p" "${f}")"
       grep -o 'ncpus=[0-9]*' "$(dirname "${f}")/job.pbs" | head -1)"
# placement.nodes: one experiment, several node counts, one job each.
nodes_case="$(printf '%s\n' "${base}" | sed 's/placements: \[.*\]/placements: [{name: one, nodes: 1, ranks_per_node: 128, threads: 1}, {name: two, nodes: 2, ranks_per_node: 128, threads: 1}]/;s/matrix: \[images, apps, placements\], per_job: \[placements\]/matrix: [images, apps, placements]/')"
case_exit "placements on 1 and 2 nodes, each its own job (0)" 0 "${nodes_case}"
case_exit "...but not in one job (4)" 4 "$(printf '%s\n' "${nodes_case}" | sed 's/matrix: \[images, apps, placements\]}/matrix: [images, apps, placements], per_job: [placements]}/')"
printf '%s\n' "${nodes_case}" > "${TMP}/case.yaml"
want "a placement's nodes is its job's, over defaults.nodes and --nodes" \
    "one 1 select=1 | two 2 select=2" \
    "$(./submit "${TMP}/case.yaml" --dry-run --nodes 3 --account X --results-dir "${TMP}/nodes" >/dev/null 2>&1
       for p in one two; do
           d="$(ls -d "${TMP}"/nodes/*-"${p}")"
           printf '%s %s %s' "${p}" "$(sed -n "s/^HPCRUN_NODES='*\([0-9]*\)'*/\1/p" "${d}/job.env")" \
               "$(grep -o 'select=[0-9]*' "${d}/job.pbs" | head -1)"
           [ "${p}" = one ] && printf ' | '
       done)"

# idle_cores_per_node: cores left idle on purpose, held to the busy cores and
# spread by the runner.  Derecho: 2 sockets of 64.
idle_case="$(printf '%s\n' "${base}" | sed 's/ranks_per_node: 128, threads: 1}/ranks_per_node: 112, threads: 1, idle_cores_per_node: 16}/')"
case_exit "112 ranks with 16 cores idle is legal (0)" 0 "${idle_case}"
case_exit "...but not 112 ranks with 8 idle (4)"  4 "$(printf '%s\n' "${idle_case}" | sed 's/idle_cores_per_node: 16/idle_cores_per_node: 8/')"
case_exit "...nor ranks that would cross sockets (4)" 4 "$(printf '%s\n' "${idle_case}" | sed 's/ranks_per_node: 112, threads: 1, idle_cores_per_node: 16/ranks_per_node: 15, threads: 8, idle_cores_per_node: 8/')"
case_exit "...nor on a shared node (4)"           4 "$(printf '%s\n' "${idle_case}" | sed 's/defaults: {nodes: 1}/defaults: {nodes: 1, exclusive: false}/')"
case_exit "56 ranks of 2 cores with 16 idle is legal (0)" 0 "$(printf '%s\n' "${idle_case}" | sed 's/ranks_per_node: 112, threads: 1/ranks_per_node: 56, threads: 2/')"
printf '%s\n' "${idle_case}" > "${TMP}/case.yaml"
want "the job tells the runner how many cores to leave idle" "IDLE_CORES=16" \
    "$(./submit "${TMP}/case.yaml" --dry-run --account X --results-dir "${TMP}/idle" >/dev/null 2>&1
       f="$(ls "${TMP}"/idle/*/job.env | head -1)"
       printf 'IDLE_CORES=%s' "$(sed -n "s/^HPCRUN_CELL_0_IDLE_CORES='*\([0-9]*\)'*/\1/p" "${f}")")"
case_exit "a missing .sif is image-missing (5)"   5 "$(printf '%s\n' "${base}" | sed 's/leap-oneapi-mpich-hpcg-znver3.sif/nosuch.sif/')"
./validate no-such-experiment >/dev/null 2>&1
want "an unknown experiment name is config-invalid (3)" 3 "$?"
case_exit "a version-1 experiment is refused with the fix (3)" 3 \
    "$(printf '%s\n' "${base}" | sed 's/^schema: 2/schema: 1/')"
# Derecho as it was before its GPU nodes were described: one node type, the
# cpu one, so the one-node-type paths are still exercised.
mkdir -p "${TMP}/one/derecho"
sed "s|^HPCRUN_ROOT=.*|HPCRUN_ROOT='${HERE}'|" \
    ../sites/ncar/derecho/cluster.sh > "${TMP}/one/derecho/site.sh"
python3 -c "
import sys; sys.path.insert(0, '${HERE}')
from benchlib import sitefile
sf = sitefile.load('derecho')
sf.data['node'] = sf.data['subclusters']['cpu']['node']
del sf.data['subclusters'], sf.data['default_subcluster']
text = open('${TMP}/one/derecho/site.sh').read()
open('${TMP}/one/derecho/site.sh', 'w').write(sitefile.splice(text, sitefile.render(sf)))"
one_conf="${TMP}/one/derecho/site.sh"
printf '%s\n' "${base}
subcluster: cpu" > "${TMP}/case.yaml"
HPCRUN_SITE_CONF="${one_conf}" ./validate "${TMP}/case.yaml" >/dev/null 2>&1
want "subcluster: on a cluster of one node type is refused" 1 "$?"

#-- sub-clusters ----------------------------------------------------------------
# A cluster of several node types describes the one HPCRUN_SUBCLUSTER names, and
# which one a job lands on is the experiment's choice -- or the description's
# default, never a value left over in somebody's shell.
echo
echo "sub-clusters"
casper_conf="$(echo ../sites/*/casper/cluster.sh)"
casper_case='schema: 2
cluster: casper
defaults: {nodes: 1, exclusive: false, allow_undersubscribed: true}
images: {list: [leap-gcc14-openmpi-hpcg-znver4.sif]}
apps: [{name: hpcg}]
placements: [{name: pureMPI, ranks_per_node: 8, threads: 1}]
sweep: {matrix: [images, apps, placements], per_job: [placements]}'
node_of () { # node_of <yaml> [validate args...] -- "subcluster cores ncpus"
    printf '%s\n' "$1" > "${TMP}/sc.yaml"; shift
    HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" --format json "$@" 2>/dev/null \
        | python3 -c 'import json, sys
d = json.load(sys.stdin)
print(d.get("subcluster"), d["node"]["cores_per_node"], d["node"]["ncpus"])'
}
want "no subcluster: takes the description's default" "htc-genoa 64 62" \
    "$(node_of "${casper_case}")"
want "subcluster: picks the other node type" "htc-cascadelake 36 34" \
    "$(node_of "${casper_case}
subcluster: htc-cascadelake")"
want "--subcluster overrides the file" "htc-cascadelake 36 34" \
    "$(node_of "${casper_case}
subcluster: htc-genoa" --subcluster htc-cascadelake)"
want "a leftover HPCRUN_SUBCLUSTER in the shell does not choose" "htc-genoa 64 62" \
    "$(HPCRUN_SUBCLUSTER=htc-cascadelake node_of "${casper_case}")"

printf '%s\n' "${casper_case}
subcluster: nosuch" > "${TMP}/sc.yaml"
HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" >/dev/null 2>&1
want "an unknown sub-cluster is refused" 1 "$?"

# Each node type runs the images built for it.  A set follows the node type;
# a listed image built for the other one is refused, by validate and submit
# alike, with the code for an image that is not there to run.
images_of () { # images_of <yaml> [validate args...] -- the jobs' images
    printf '%s\n' "$1" > "${TMP}/sc.yaml"; shift
    HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" --format json "$@" 2>/dev/null \
        | python3 -c 'import json, sys
print(" ".join(sorted({j["image"] for j in json.load(sys.stdin)["jobs"]})))'
}
casper_set="$(printf '%s\n' "${casper_case}" | sed 's/images: {list: \[[^]]*\]}/images: {set: casper-hpcg}/')"
want "casper-hpcg on Genoa is the znver4 builds" \
    "leap-gcc14-openmpi-hpcg-znver4.sif leap-nvhpc-openmpi-hpcg-znver4.sif leap-oneapi-openmpi-hpcg-znver4.sif" \
    "$(images_of "${casper_set}")"
want "casper-hpcg on Cascade Lake is the cascadelake builds" \
    "leap-gcc14-openmpi-hpcg-cascadelake.sif leap-nvhpc-openmpi-hpcg-cascadelake.sif leap-oneapi-openmpi-hpcg-cascadelake.sif" \
    "$(images_of "${casper_set}" --subcluster htc-cascadelake)"
printf '%s\n' "${casper_case}" > "${TMP}/sc.yaml"
HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" --subcluster htc-cascadelake >/dev/null 2>&1
want "validate refuses Genoa's build on Cascade Lake (5)" 5 "$?"
HPCRUN_SITE_CONF="${casper_conf}" ./submit "${TMP}/sc.yaml" --subcluster htc-cascadelake \
    --dry-run --results-dir "${TMP}/scwrong" >/dev/null 2>&1
want "submit refuses it too (5)" 5 "$?"
HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" --subcluster htc-cascadelake \
    --images "leap-gcc14-openmpi.sif" >/dev/null 2>&1
want "a portable image runs on either node type" 0 "$?"
want "an unlabelled image's target is read from its name" "znver4 cascadelake  " \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import checks
print(" ".join(checks._target_in_name(n) for n in ("leap-gcc14-openmpi-hpcg-znver4.sif",
      "leap-gcc14-mpich-heffte-cascadelake-pbase.sif", "leap-gcc14-openmpi.sif", "")))' 2>&1)"

# The label decides when there is one, an empty one included; the name only
# when there is none.  A node type of portable builds refuses a tuned image; a
# description with no images: block refuses nothing.  _label is stubbed, so
# no apptainer is needed: state <node type's target> <sif> [label].
want "the target check: label over name, portable node types, no images: block" \
    "ok wrong wrong ok ok ok" \
    "$(python3 -c 'import os, sys, tempfile
sys.path.insert(0, ".")
from benchlib import checks
d, labels = tempfile.mkdtemp(dir=sys.argv[1]), {}
checks._label = lambda path, key: (labels.get(os.path.basename(path))
                                   if key == "hpcdev.target" else None)
class Node(object):
    name, subcluster, gpu_vendor = "testville", "b", ""
    def __init__(self, want): self.want = want
    def image_target(self): return self.want
    def gpu_target(self): return "", ""
    def image_path(self, sif): return os.path.join(d, sif)
def state(want, sif, label=None):
    open(os.path.join(d, sif), "w").close()
    labels.clear()
    if label is not None:
        labels[sif] = label
    return checks.images(Node(want), [sif])[0].state
print(state("znver3", "leap-gcc14-openmpi-heffte-pbase.sif", ""),
      state("znver3", "leap-gcc14-openmpi-heffte-pbase.sif"),
      state("", "leap-gcc14-openmpi-hpcg-znver4.sif", "znver4"),
      state("", "leap-gcc14-openmpi-hpcg.sif", ""),
      state(None, "leap-gcc14-openmpi-hpcg-znver4.sif", "znver4"),
      state("znver4", "leap-gcc14-openmpi-hpcg-znver3.sif", "znver4"))' "${TMP}" 2>&1)"
# A GPU image needs the node type's GPUs, and its device code the node type's
# GPU target: the hpcdev.gpu label, else the cuda word of the name, and the
# hpcdev.gpu_target label.  A GPU node type may run a CPU image.
want "the GPU check: a cuda image on a CPU node type, a target of another GPU" \
    "wrong ok wrong ok ok" \
    "$(python3 -c 'import os, sys, tempfile
sys.path.insert(0, ".")
from benchlib import checks
d, labels = tempfile.mkdtemp(dir=sys.argv[1]), {}
checks._label = lambda path, key: labels.get(key)
class Node(object):
    name, subcluster = "testville", "g"
    def __init__(self, vendor, gpu): self.gpu_vendor, self.gpu = vendor, gpu
    def image_target(self): return "znver3"
    def gpu_target(self): return ("cuda", self.gpu) if self.gpu else ("", "")
    def image_path(self, sif): return os.path.join(d, sif)
def state(vendor, node_gpu, sif, **label):
    open(os.path.join(d, sif), "w").close()
    labels.clear()
    labels.update(("hpcdev." + k, v) for k, v in label.items())
    return checks.images(Node(vendor, node_gpu), [sif])[0].state
print(state("", "", "leap-nvhpc-mpich-cuda.sif"),
      state("nvidia", "sm80", "leap-nvhpc-mpich-cuda.sif"),
      state("nvidia", "sm80", "leap-nvhpc-mpich-cuda-nvstream-znver3-sm90.sif",
            gpu="cuda", gpu_target="sm90", target="znver3"),
      state("nvidia", "sm80", "leap-nvhpc-mpich-cuda-nvstream-znver3-sm80.sif",
            gpu="cuda", gpu_target="sm80", target="znver3"),
      state("nvidia", "sm80", "leap-gcc14-mpich-hpcg-znver3.sif", target="znver3"))' "${TMP}" 2>&1)"
want "the target in a name skips the GPU runtime word" "znver3 '' cuda ''" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import checks
print(checks._target_in_name("leap-nvhpc-mpich-cuda-nvstream-znver3-sm80.sif"),
      repr(checks._target_in_name("leap-nvhpc-mpich-cuda.sif")),
      checks._gpu_in_name("leap-nvhpc-mpich-cuda.sif"),
      repr(checks._gpu_in_name("leap-gcc14-mpich-hpcg-znver3.sif")))' 2>&1)"
# What an app's contract requires of the node type: a GPU, and the cluster's
# install of host software, at the path the image's MPI family selects.  A path
# a module's variable names is the launcher's to check.
want "requirements: a GPU app's node type; host software declared, present, per MPI" \
    "wrong ok | missing ok unchecked missing unchecked | cuda" \
    "$(python3 -c 'import os, sys, tempfile
sys.path.insert(0, ".")
from benchlib import checks
d = tempfile.mkdtemp(dir=sys.argv[1])
os.makedirs(os.path.join(d, "bench_mpich"))
reqs = {"gpuapp": {"gpu": "cuda"}, "swapp": {"host_software": ["bench", "comm"]},
        "nosw": {"host_software": ["absent"]}}
checks.app_requires = lambda cluster, sif, app: reqs[app]
checks._label = lambda path, key: None
class Desc(object):
    data = {"host_software": {"bench": {"path": d + "/bench_${mpi}"},
                              "comm": {"path": "${NVROOT}/comm"}}}
class Node(object):
    name, subcluster, gpus_per_node, gpu_model = "testville", "g", 4, "a100"
    host_software = ["bench", "comm"]
    def __init__(self, vendor): self.gpu_vendor = vendor
    def image_path(self, sif): return os.path.join(d, sif)
    def _description(self): return Desc()
def states(vendor, pairs):
    return " ".join(r.state for r in checks.requirements(Node(vendor), pairs)[0])
print(states("", [("leap-nvhpc-mpich-cuda.sif", "gpuapp")]),
      states("nvidia", [("leap-nvhpc-mpich-cuda.sif", "gpuapp")]), "|",
      states("nvidia", [("leap-nvhpc-openmpi-cuda.sif", "swapp"),
                        ("leap-nvhpc-mpich-cuda.sif", "nosw"),
                        ("leap-nvhpc-mpich-cuda.sif", "swapp")]), "|",
      checks.requirements(Node("nvidia"), [("x.sif", "gpuapp")])[1][("x.sif", "gpuapp")]["gpu"])' "${TMP}" 2>&1)"
# An image's contract that does not parse, or fails its schema, is refused:
# reading it as "requires nothing" would drop a GPU app's requirements.
want "an image contract that does not parse or fails its schema is wrong" \
    "wrong wrong ok" \
    "$(python3 -c 'import os, sys
sys.path.insert(0, ".")
from benchlib import checks
d = sys.argv[1]
texts = {"broken": "app: [unclosed\n", "badkey": "app: x\nbinary: /x\nrequires: cuda\n",
         "good": "app: x\nbinary: /x\nrequires: {gpu: cuda}\n"}
checks.have_apptainer = lambda: True
checks._image_contract = lambda path, app: texts[app]
class Node(object):
    name, subcluster, gpu_vendor, gpus_per_node, gpu_model = "t", "g", "nvidia", 4, "a100"
    host_software = []
    def image_path(self, sif):
        p = os.path.join(d, sif); open(p, "a").close(); return p
print(" ".join(r.state for r in checks.requirements(Node(),
      [("a.sif", "broken"), ("a.sif", "badkey"), ("a.sif", "good")])[0]))' "${TMP}" 2>&1)"
# An app's requires: reach the job, which reads no YAML, through job.env.
want "job.env carries the requires: block" \
    "HPCRUN_REQUIRES_GPU='cuda' HPCRUN_REQUIRES_GPU_AWARE_MPI='true' HPCRUN_REQUIRES_HOST_SOFTWARE='bench comm'" \
    "$(python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import jobfile
class C(object):
    bench_root, name = "/r", "t"
    def image_path(self, sif): return "/i/" + sif
class E(object):
    name, path, cluster, defaults = "e", "/e.yaml", C(), {"allow_undersubscribed": False}
class J(object):
    key, image, app, scale, target_seconds = "k", "x.sif", {"name": "a"}, "node", 60
    nodes, repeats, cells = 1, 1, []
    requires = {"gpu": "cuda", "gpu_aware_mpi": True, "host_software": ["bench", "comm"]}
print(" ".join(l for l in jobfile.job_env(E(), J(), "/res").splitlines()
               if l.startswith("HPCRUN_REQUIRES_")))' 2>&1)"
want "a node type without its own target is portable; no images: block is None" \
    "'' None" \
    "$(HPCRUN_SITE_CONF="${casper_conf}" python3 -c 'import sys
sys.path.insert(0, ".")
from benchlib import cluster, sitefile
node, sf = cluster.load("casper"), sitefile.load("casper")
node._description = lambda: sf
del sf.data["subclusters"]["htc-genoa"]["images"]
first = node.image_target()
del sf.data["images"]
print(repr(first), repr(node.image_target()))' 2>&1)"

# Hardware cores are not schedulable CPUs: 64 ranks on a node that offers 62
# would queue forever, so it is refused before it is submitted.
printf '%s\n' "${casper_case}" | sed 's/, exclusive: false, allow_undersubscribed: true//;s/ranks_per_node: 8/ranks_per_node: 64/' \
    > "${TMP}/sc.yaml"
HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" >/dev/null 2>&1
want "a whole Genoa node (64 of 62 schedulable) is geometry-rejected (4)" 4 "$?"
printf '%s\n' "${casper_case}" | sed 's/ranks_per_node: 8/ranks_per_node: 63/' > "${TMP}/sc.yaml"
HPCRUN_SITE_CONF="${casper_conf}" ./validate "${TMP}/sc.yaml" >/dev/null 2>&1
want "a shared request above ncpus is refused too (4)" 4 "$?"

# The job script names its node type BEFORE sourcing the profile, which reads it.
printf '%s\n' "${casper_case}
subcluster: htc-cascadelake" > "${TMP}/sc.yaml"
HPCRUN_SITE_CONF="${casper_conf}" ./submit "${TMP}/sc.yaml" --dry-run \
    --images leap-gcc14-openmpi-hpcg-cascadelake.sif \
    --results-dir "${TMP}/scjob" >/dev/null 2>&1
pbs="$(echo "${TMP}"/scjob/*/job.pbs)"
want "job.pbs asks for the sub-cluster's processor" 1 \
    "$(grep -c '^#PBS -l select=1:ncpus=8:mpiprocs=8:ompthreads=1:cpu_type=cascadelake$' "${pbs}")"
want "job.pbs exports HPCRUN_SUBCLUSTER before sourcing the profile" "export source" \
    "$(grep -E "^export HPCRUN_SUBCLUSTER='htc-cascadelake'|^\. " "${pbs}" | awk '{print ($1 == "export") ? "export" : "source"}' | tr '\n' ' ' | sed 's/ $//')"
HPCRUN_SITE_CONF="${one_conf}" ./submit derecho-hpcg --dry-run \
    --results-dir "${TMP}/dejob" >/dev/null 2>&1
# A GPU node type's job asks for its GPUs in the chunk, which is also what puts
# it on a node that has them; the base set there is the -cuda pair.
printf '%s\n' 'schema: 2
cluster: derecho
subcluster: a100
defaults: {nodes: 1}
images: {set: derecho}
apps: [{name: osu}]
placements: [{name: gpu, ranks_per_node: 4, threads: 16}]
sweep: {matrix: [images, apps, placements], per_job: [placements]}' > "${TMP}/gpu.yaml"
./submit "${TMP}/gpu.yaml" --dry-run --results-dir "${TMP}/gpujob" >/dev/null 2>&1
want "an a100 job asks for its GPUs, on each -cuda base" \
    "leap-nvhpc-mpich-cuda leap-nvhpc-openmpi-cuda | 2 x #PBS -l select=1:ncpus=64:mpiprocs=64:ompthreads=1:mem=480GB:ngpus=4" \
    "$(ls "${TMP}/gpujob" | tr '\n' ' ' | sed 's/ $//') | $(cat "${TMP}"/gpujob/*/job.pbs | grep '^#PBS -l select' | sort | uniq -c | sed 's/^ *\([0-9]*\) /\1 x /')"
want "a one-node-type cluster's job.pbs unsets it" 6 \
    "$(cat "${TMP}"/dejob/*/job.pbs | grep -c '^unset HPCRUN_SUBCLUSTER$')"

# What a job sources: the chosen arm's geometry, and none at all for a name the
# cluster does not have.
want "the profile describes the named node type" "36 34 cpu_type=cascadelake 1" \
    "$(HPCRUN_SUBCLUSTER=htc-cascadelake bash -c ". ${casper_conf}; echo \${HPCRUN_CORES_PER_NODE} \${HPCRUN_NCPUS} \${HPCRUN_NODE_SELECT} \${HPCRUN_SUBCLUSTER_VERIFIED}")"
want "switching node type re-states every key, inheriting none" "64 62 1" \
    "$(HPCRUN_SUBCLUSTER=htc-cascadelake bash -c ". ${casper_conf}; HPCRUN_SUBCLUSTER=htc-genoa; . ${casper_conf}; echo \${HPCRUN_CORES_PER_NODE} \${HPCRUN_NCPUS} \${HPCRUN_SOCKETS}")"
want "an unknown node type leaves no geometry" "[]" \
    "$(HPCRUN_SUBCLUSTER=nosuch bash -c ". ${casper_conf}; echo [\${HPCRUN_CORES_PER_NODE:-}]")"

#-- validate and submit apply one gate ------------------------------------------
# A green validate followed by a submit that refuses would make validate
# worthless, so the two must return the same code for the same file.
echo
echo "one gate"
# Both codes are compared against the expected one, not just against each
# other: two commands agreeing on 0 for a config that should be refused would
# pass a test that only asked whether they matched.
agree () { # agree <description> <expected code> <yaml>
    printf '%s\n' "$3" > "${TMP}/gate.yaml"
    ./validate "${TMP}/gate.yaml" >/dev/null 2>&1; v=$?
    rm -rf "${TMP}/gate.d"
    ./submit "${TMP}/gate.yaml" --dry-run --results-dir "${TMP}/gate.d" \
        >/dev/null 2>&1; s=$?
    want "$1" "$2 $2" "${v} ${s}"
}

agree "a good config: both accept (0)"       0 "${base}"
agree "a missing .sif: both refuse (5)"      5 "$(printf '%s\n' "${base}" | sed 's/leap-oneapi-mpich-hpcg-znver3.sif/nosuch.sif/')"
agree "a bad geometry: both refuse (4)"      4 "$(printf '%s\n' "${base}" | sed 's/threads: 1}/threads: 3}/')"
agree "an unknown key: both refuse (3)"      3 "${base}
bogus: 1"
agree "a bad walltime: both refuse (3)"      3 "${base}
defaults: {walltime: half an hour}"

for f in experiments/*.yaml; do
    c="$(conf_for "$f")"
    HPCRUN_SITE_CONF="${c}" ./validate "$f" >/dev/null 2>&1; v=$?
    rm -rf "${TMP}/gate.d"
    HPCRUN_SITE_CONF="${c}" ./submit "$f" --dry-run --results-dir "${TMP}/gate.d" \
        >/dev/null 2>&1; s=$?
    want "$(basename "$f"): validate and submit agree" "${v}" "${s}"
done
rm -rf "${TMP}/gate.d"

#-- the expansion ---------------------------------------------------------------
echo
echo "matrix expansion"
count () { # count <experiment> <what>
    ./validate "$1" --format json 2>/dev/null | python3 -c "
import json, sys
d = json.load(sys.stdin)
jobs = d.get('jobs', [])
print({'jobs': len(jobs),
       'cells': sum(len(j['cells']) for j in jobs),
       'runs': sum(len(j['cells']) * j['repeats'] for j in jobs)}['$2'])"
}
want "derecho-hpcg is 6 jobs"   6  "$(count derecho-hpcg jobs)"
want "derecho-hpcg is 18 cells" 18 "$(count derecho-hpcg cells)"
want "derecho-hpcg is 54 runs at repeats=3" 54 "$(count derecho-hpcg runs)"
want "derecho-osu crosses two apps into 12 jobs" 12 "$(count derecho-osu jobs)"

# per_job is the queue-wait-versus-job-length knob: emptying it must turn the
# same 18 cells into 18 one-cell jobs, with nothing else changing.
printf '%s\n' "$(sed 's/per_job: \[placements, omp_variants\]/per_job: []/' \
    experiments/derecho-hpcg.yaml)" > "${TMP}/percell.yaml"
want "per_job: [] gives one cell per job" 18 "$(count "${TMP}/percell.yaml" jobs)"
want "per_job: [] keeps the cell count"   18 "$(count "${TMP}/percell.yaml" cells)"

# A cell's name is every filename it writes -- placement_<name>.out, run_<name>/
# -- so two cells sharing a placement name would silently overwrite each other.
# Crossing a second OMP variant inside one job is exactly how that happens.
sed 's|^  # - {name: perthr,|  - {name: perthr,|' experiments/derecho-hpcg.yaml \
    > "${TMP}/twoomp.yaml"
names="$(./validate "${TMP}/twoomp.yaml" --format json 2>/dev/null | python3 -c "
import json, sys
cells = json.load(sys.stdin)['jobs'][0]['cells']
print(len({c['name'] for c in cells}), len(cells))")"
want "two OMP variants give six distinctly named cells" "6 6" "${names}"

#-- generated jobs --------------------------------------------------------------
# Derecho's own node.select, whatever it happens to be this week.  The
# assertions below are about the MECHANISM -- the selector is appended to the
# chunk, the place directive is not -- and must not encode an operator's current
# choice of queue, memory or processor.  Hardcoding `ompthreads=1` as the end of
# the line broke three tests the first time somebody added `mem=` to the site
# file, which is a test being wrong rather than a change being wrong.
sel_suffix="$( . "${HERE}/../sites/ncar/derecho/cluster.sh" >/dev/null 2>&1
               printf '%s' "${HPCRUN_NODE_SELECT:+:${HPCRUN_NODE_SELECT}}" )"

echo
echo "generated jobs"
./submit derecho-hpcg --dry-run --results-dir "${TMP}/out" >/dev/null 2>&1 \
    && ok "submit --dry-run generates without an account" \
    || bad "submit --dry-run failed" "$(./submit derecho-hpcg --dry-run --results-dir "${TMP}/out" 2>&1 | tail -5)"

d="${TMP}/out/leap-oneapi-mpich-hpcg-znver3"
for f in job.pbs job.env job.json; do
    [ -s "${d}/${f}" ] && ok "wrote ${f}" || bad "no ${f} in ${d}"
done
grep -q '@[A-Z_]*@' "${d}/job.pbs" \
    && bad "job.pbs still has unfilled placeholders" "$(grep -o '@[A-Z_]*@' "${d}/job.pbs" | sort -u)" \
    || ok "job.pbs has no unfilled placeholders"
grep -q '^#PBS -l select=2:ncpus=128' "${d}/job.pbs" \
    && ok "job.pbs carries the real select= directive, not a variable" \
    || bad "job.pbs select= directive is wrong" "$(grep '^#PBS -l select' "${d}/job.pbs")"

# A benchmark job claims the whole node by default, whether or not its cells use
# every core, because a co-tenant's work would land in the timings unseen.
# defaults.exclusive: false is the opt-out, for a machine whose nodes are shared
# by design -- and it must change what is REQUESTED, not just what is recorded.
grep -q '^#PBS -l select=2:ncpus=128:mpiprocs=128' "${d}/job.pbs" \
    && ok "an exclusive job asks for every core on the node" \
    || bad "the exclusive select= is wrong" "$(grep '^#PBS -l select' "${d}/job.pbs")"

# Built from ${base} rather than by editing a shipped file: a sed that has to
# insert a newline behaves differently under BSD and GNU sed, and a test that
# passes on one machine and not the other is worse than no test.
printf '%s\n' "${base}" \
    | sed 's/defaults: {nodes: 1}/defaults: {nodes: 2, exclusive: false, allow_undersubscribed: true}/' \
    | sed 's/ranks_per_node: 128/ranks_per_node: 8/' > "${TMP}/shared.yaml"
rm -rf "${TMP}/shared.d"
./submit "${TMP}/shared.yaml" --dry-run --results-dir "${TMP}/shared.d" >/dev/null 2>&1
want "exclusive: false asks only for the cores the cells use" \
     "#PBS -l select=2:ncpus=8:mpiprocs=8:ompthreads=1${sel_suffix}" \
     "$(grep -h '^#PBS -l select' "${TMP}/shared.d"/*/job.pbs 2>/dev/null)"

./validate "${TMP}/shared.yaml" 2>&1 | grep -q "share each node" \
    && ok "validate says out loud that the nodes will be shared" \
    || bad "a shared-node experiment validates with no warning"

# A description that says what the hardware is but not how to ask for it
# produces jobs that measure whatever the pool had free -- which is exactly what
# the first Casper run did.  So the selector has to reach the directive.
# A site with node.select REMOVED must get no suffix at all -- built here
# rather than assumed of derecho.yaml, which now has one.
sed '/^      select: /d' ../sites/ncar/derecho.yaml > "${TMP}/nosel.yaml"
mkdir -p "${TMP}/nosel/derecho"
cp "${TMP}/nosel.yaml" "${TMP}/nosel/derecho.yaml"
sed "s|^HPCRUN_ROOT=.*|HPCRUN_ROOT='${HERE}'|" \
    ../sites/ncar/derecho/cluster.sh > "${TMP}/nosel/derecho/site.sh"
python3 -c "
import sys; sys.path.insert(0, '${HERE}')
from benchlib import sitefile
sf = sitefile.load('${TMP}/nosel/derecho.yaml')
text = open('${TMP}/nosel/derecho/site.sh').read()
open('${TMP}/nosel/derecho/site.sh', 'w').write(sitefile.splice(text, sitefile.render(sf)))" 2>/dev/null
rm -rf "${TMP}/nosel.d"
HPCRUN_SITE_CONF="${TMP}/nosel/derecho/site.sh" ./submit derecho-hpcg --dry-run \
    --results-dir "${TMP}/nosel.d" >/dev/null 2>&1
want "no node.select appends nothing" \
     "#PBS -l select=2:ncpus=128:mpiprocs=128:ompthreads=1" \
     "$(grep -h '^#PBS -l select' "${TMP}/nosel.d"/*/job.pbs 2>/dev/null | head -1)"

rm -rf "${TMP}/sel.d"
# casper-hpcg names the openmpi third of the same image set, so the stand-in
# files created at the top of this script already cover it.
HPCRUN_SITE_CONF="${HERE}/../sites/ncar/casper/cluster.sh" ./submit \
    "${HERE}/experiments/casper-hpcg.yaml" --dry-run \
    --results-dir "${TMP}/sel.d" >/dev/null 2>&1
sel="$(grep -h '^#PBS -l select' "${TMP}/sel.d"/*/job.pbs 2>/dev/null | head -1)"
case "${sel}" in
    *":cpu_type=genoa") ok "node.select is appended to the select chunk" ;;
    *) bad "node.select did not reach the select directive" "${sel:-<no job.pbs>}" ;;
esac

# scheduler.place is job-wide, so it is its own directive rather than part of
# the select chunk -- and absent where the site does not state one, so a site
# that is happy with the queue's default generates exactly what it did before.
grep -q '^#PBS -l place=' "${d}/job.pbs" \
    && bad "a site with no scheduler.place emitted a place directive" \
           "$(grep '^#PBS -l place' "${d}/job.pbs")" \
    || ok "no scheduler.place emits no place directive"

sed 's|^  queue: main|  queue: main\
  place: scatter:excl|' ../sites/ncar/derecho.yaml > "${TMP}/placed.yaml"
mkdir -p "${TMP}/psite/derecho"
cp "${TMP}/placed.yaml" "${TMP}/psite/derecho.yaml"
sed "s|^HPCRUN_ROOT=.*|HPCRUN_ROOT='${HERE}'|" \
    ../sites/ncar/derecho/cluster.sh > "${TMP}/psite/derecho/site.sh"
( cd "${TMP}/psite" && python3 -c "
import sys
sys.path.insert(0, '${HERE}')
from benchlib import sitefile
sf = sitefile.load('derecho.yaml')
text = open('derecho/site.sh').read()
open('derecho/site.sh', 'w').write(sitefile.splice(text, sitefile.render(sf)))
" ) 2>/dev/null
rm -rf "${TMP}/pl.d"
HPCRUN_SITE_CONF="${TMP}/psite/derecho/site.sh" ./submit derecho-hpcg --dry-run \
    --results-dir "${TMP}/pl.d" >/dev/null 2>&1
want "scheduler.place becomes its own directive" "#PBS -l place=scatter:excl" \
     "$(grep -h '^#PBS -l place' "${TMP}/pl.d"/*/job.pbs 2>/dev/null | head -1)"
want "and does not leak into the select chunk" \
     "#PBS -l select=2:ncpus=128:mpiprocs=128:ompthreads=1${sel_suffix}" \
     "$(grep -h '^#PBS -l select' "${TMP}/pl.d"/*/job.pbs 2>/dev/null | head -1)"

# The order a job actually does it in: profile first, then job.env.  job.env is
# sourced AFTER the profile, so anything identity-shaped in it wins -- which is
# how `site: derecho` reached 54 rows from a profile that said `ncar`.  The
# profile asserting its identity did not help, because the override came later
# and from a file the operator never reads.  So job.env must not mention them.
grep -qE "^HPCRUN_(SITE|CLUSTER)=" "${d}/job.env" \
    && bad "job.env carries an identity variable" \
           "$(grep -E '^HPCRUN_(SITE|CLUSTER)=' "${d}/job.env")" \
    || ok "job.env states no identity, so it cannot override the profile"

idout="$(bash -c '
    . "$1" >/dev/null 2>&1
    . "$2"
    echo "site=${HPCRUN_SITE} cluster=${HPCRUN_CLUSTER}"
' _ "${HERE}/../sites/ncar/derecho/cluster.sh" "${d}/job.env" 2>&1)"
want "profile then job.env leaves the identity the profile set" \
     "site=ncar cluster=derecho" "${idout}"

# The job names its profile outright, and PBS runs it from its own spool
# directory -- so a relative path, which is how anyone would type
# $HPCRUN_SITE_CONF on a login node, would resolve to nothing once the job
# started rather than when it was submitted.
grep -q '^\. "/' "${d}/job.pbs" \
    && ok "job.pbs names the site profile by absolute path" \
    || bad "job.pbs names the site profile relatively" "$(grep '^\. ' "${d}/job.pbs")"

# The job.env <-> runner.sh contract: every name runner.sh reads is a name
# submit writes.  This is the seam the whole "the job never parses YAML" design
# rests on, and nothing else checks it.
( . "${d}/job.env" >/dev/null 2>&1
  [ "${HPCRUN_CELL_COUNT}" = 3 ] || exit 1
  [ "${HPCRUN_CELL_1_NAME}" = ccd ] || exit 1
  [ "${HPCRUN_CELL_1_RANKS_PER_NODE}" = 16 ] || exit 1
  [ "${HPCRUN_CELL_1_THREADS}" = 8 ] || exit 1
  [ "${HPCRUN_CELL_1_OMP_PLACES}" = cores ] || exit 1
  [ -n "${APP}" ] && [ -n "${RESULTS_DIR}" ] && [ -n "${container_img}" ]
) && ok "job.env sources in bash and defines every cell field" \
  || bad "job.env does not define what runner.sh reads"

#-- variants: environment settings as an axis, allowed inside one job ---------
# The point of the axis is to put every variant on the SAME node, which apps:
# cannot do -- so per_job must accept it, and each cell must carry its own env.
vbase='schema: 2
cluster: derecho
defaults: {nodes: 1}
images: {list: [leap-oneapi-mpich-hpcg-znver3.sif]}
apps: [{name: hpcg}]
placements: [{name: pureMPI, ranks_per_node: 128, threads: 1}]
variants:
  - {name: haswell,  env: {OPENBLAS_CORETYPE: Haswell}}
  - {name: skylakex, env: {OPENBLAS_CORETYPE: SkylakeX, NOTE: "two words"}}'
printf '%s\n' "${vbase}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements, variants]}" > "${TMP}/var.yaml"
./submit "${TMP}/var.yaml" --dry-run --results-dir "${TMP}/varjob" >/dev/null 2>&1
want "variants in per_job make one job" 1 "$(ls -d "${TMP}"/varjob/*/ 2>/dev/null | wc -l | tr -d ' ')"
( . "$(echo "${TMP}"/varjob/*/job.env)" >/dev/null 2>&1
  [ "${HPCRUN_CELL_COUNT}" = 2 ] || exit 1
  [ "${HPCRUN_CELL_0_NAME}" = pureMPI-haswell ] || exit 1
  [ "${HPCRUN_CELL_1_VARIANT}" = skylakex ] || exit 1
  [ "${HPCRUN_CELL_1_ENV_COUNT}" = 2 ] || exit 1
  [ "${HPCRUN_CELL_1_ENV_0}" = "NOTE=two words" ] || exit 1
  [ "${HPCRUN_CELL_1_ENV_1}" = "OPENBLAS_CORETYPE=SkylakeX" ]
) && ok "each cell carries its variant's name and env, values with spaces intact" \
  || bad "job.env does not carry the variants" "$(grep VARIANT\\\|_ENV "${TMP}"/varjob/*/job.env)"

printf '%s\n' "${vbase}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements]}" > "${TMP}/var2.yaml"
./submit "${TMP}/var2.yaml" --dry-run --results-dir "${TMP}/varjob2" >/dev/null 2>&1
want "variants outside per_job make one job each, named for them" \
     "leap-oneapi-mpich-hpcg-znver3-haswell leap-oneapi-mpich-hpcg-znver3-skylakex" \
     "$(ls "${TMP}/varjob2" | tr '\n' ' ' | sed 's/ $//')"
( . "${TMP}/varjob2/leap-oneapi-mpich-hpcg-znver3-skylakex/job.env" >/dev/null 2>&1
  [ "${HPCRUN_CELL_0_VARIANT}" = skylakex ] ) \
  && ok "a job fixed on one variant gives its cells that variant" \
  || bad "a job-level variant did not reach its cells"

case_exit "a variant setting a harness variable is refused (3)" 3 "${vbase/NOTE/HPCRUN_QUEUE}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements, variants]}"
case_exit "a variant setting OMP_PLACES is refused (3)" 3 "${vbase/NOTE/OMP_PLACES}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements, variants]}"
case_exit "two variants not crossed is refused (3)" 3 "${vbase}
sweep: {matrix: [images, apps, placements], per_job: [placements]}"

# Host libraries: a variant names one the cluster declares, never a path.
case_exit "a host library the cluster does not declare is refused (3)" 3 "${vbase}
  - {name: other, host_library: nosuch}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements, variants]}"
case_exit "host_library and a preload in env together are refused (3)" 3 "${vbase}
  - {name: other, host_library: mkl, env: {APPTAINERENV_LD_PRELOAD: /x.so}}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements, variants]}"
case_exit "a declared host library is accepted (0)" 0 "${vbase}
  - {name: other, host_library: mkl}
sweep: {matrix: [images, apps, placements, variants], per_job: [placements, variants]}"

# runner.sh's variant_apply: exports a cell's settings and UNSETS the previous
# cell's, so no row runs under a value it does not record.
( . "$(echo "${TMP}"/varjob/*/job.env)" >/dev/null 2>&1
  cell_variant=(haswell skylakex)
  eval "$(sed -n '/^variant_name="" variant_env=()/,/^}/p' runner.sh)"
  variant_apply 1
  [ "${OPENBLAS_CORETYPE}" = SkylakeX ] && [ "${NOTE}" = "two words" ] || exit 1
  variant_apply 0
  [ "${OPENBLAS_CORETYPE}" = Haswell ] && [ -z "${NOTE+set}" ] && [ "${variant_name}" = haswell ]
) && ok "variant_apply exports one cell's env and clears the last one's" \
  || bad "variant_apply leaks or misses a setting"

# ...and for a host library: the preload as an env var meant for INSIDE the
# container only, the library's own env, the variant's after it -- and a
# missing file stops the job rather than run the cell on the image's library.
: > "${TMP}/libfake.so"
( HPCRUN_CONTAINER_RUNTIME=apptainer
  bench_site_host_library_preload () { case "$1" in fake) echo "\${FAKEROOT}/libfake.so" ;; gone) echo /nonexistent/lib.so ;; esac; }
  bench_site_host_library_env () { case "$1" in fake) echo "FAKE_LAYER=SEQ FAKE_CAP=AVX512" ;; esac; }
  export FAKEROOT="${TMP}"
  eval "$(sed -n '/^host_library_resolve () {/,/^}/p' runner.sh)"
  eval "$(sed -n '/^variant_name="" variant_env=()/,/^}/p' runner.sh)"
  cell_variant=(mkl plain gone) cell_hostlib=(fake "" gone)
  HPCRUN_CELL_0_ENV_COUNT=1 HPCRUN_CELL_0_ENV_0="FAKE_CAP=AVX2" HPCRUN_CELL_1_ENV_COUNT=0
  variant_apply 0 || exit 1
  [ "${APPTAINERENV_LD_PRELOAD}" = "${TMP}/libfake.so" ] && [ "${FAKE_LAYER}" = SEQ ] \
      && [ "${FAKE_CAP}" = AVX2 ] && [ "${variant_preload}" = "${TMP}/libfake.so" ] || exit 2
  variant_apply 1 || exit 3
  [ -z "${APPTAINERENV_LD_PRELOAD+set}" ] && [ -z "${FAKE_LAYER+set}" ] || exit 4
  variant_apply 2 2>/dev/null && exit 5
  exit 0
) && ok "a host library is preloaded in the container, its env set, the variant's on top, and gone next cell" \
  || bad "a host library variant is applied wrongly (code $?)"

# Two entries of one app must not collide, or one silently overwrites the other.
./submit derecho-osu --dry-run --results-dir "${TMP}/osu" >/dev/null 2>&1
n="$(ls -d "${TMP}/osu"/* 2>/dev/null | wc -l | tr -d '[:space:]')"
want "two osu benchmarks get 12 distinct directories" 12 "${n}"
grep -q "OSU_BENCHMARK='osu_allreduce'" \
    "${TMP}/osu/leap-oneapi-mpich-hpcg-znver3-allreduce/job.env" \
    && ok "an app's env reaches its job.env, exported for the container" \
    || bad "OSU_BENCHMARK missing from the allreduce job.env"

# A results directory that already holds a run must not be appended to by
# accident: two runs in one results.jsonl is a comparison nobody can undo.
: > "${d}/results.jsonl"
./submit derecho-hpcg --dry-run --results-dir "${TMP}/out" >/dev/null 2>&1
want "an occupied results directory is refused without --force" 2 "$?"
./submit derecho-hpcg --dry-run --force --results-dir "${TMP}/out" >/dev/null 2>&1
want "--force accepts it" 0 "$?"
rm -f "${d}/results.jsonl"

# A per-site job.tmpl wins over the shared one and can carry directives no site
# file mentions, so removing a key from the YAML would appear to do nothing.
# That override is announced rather than left to be discovered.
cp templates/job.pbspro.tmpl ../sites/ncar/derecho/job.tmpl
rm -rf "${TMP}/fork.d"
out="$(./submit derecho-hpcg --dry-run --results-dir "${TMP}/fork.d" 2>&1)"
rm -f ../sites/ncar/derecho/job.tmpl
case "${out}" in
    *"a per-cluster template, overriding"*) ok "a forked job.tmpl announces itself" ;;
    *) bad "a per-cluster template overrode the shared one silently" ;;
esac
rm -rf "${TMP}/nofork.d"
./submit derecho-hpcg --dry-run --results-dir "${TMP}/nofork.d" 2>&1 | grep -q "per-site template" \
    && bad "the shared template was reported as an override" \
    || ok "the shared template is not reported as an override"

#-- run it from anywhere ---------------------------------------------------------
# The tools are invoked by path from a scratch directory as often as from inside
# the checkout, so neither the profile search nor the results path may depend on
# where somebody happens to be standing.
echo
echo "cwd independence"
mkdir -p "${TMP}/elsewhere"
( cd "${TMP}/elsewhere"
  unset HPCRUN_SITE_CONF
  # No HPCRUN_SITE_CONF, no ~/.config copy, and nothing named derecho above this
  # directory: the only way to find the profile is from where the CODE lives.
  XDG_CONFIG_HOME="${TMP}/no-such-config" python3 -c "
import sys
sys.path.insert(0, '${HERE}')
from benchlib import cluster
print(cluster.find_conf('derecho'))" 2>&1 ) > "${TMP}/anywhere.out" 2>&1
case "$(cat "${TMP}/anywhere.out")" in
    *"/derecho/cluster.sh") ok "the profile is found from outside the checkout" ;;
    *) bad "running from another directory cannot find the cluster profile" \
           "$(cat "${TMP}/anywhere.out")" ;;
esac

# A relative --results-dir reaches `#PBS -o` and job.env's RESULTS_DIR, and the
# job resolves neither from where you were standing.  It has to be absolute
# before it is written into anything.
( cd "${TMP}" && rm -rf rel.d && \
  "${HERE}/submit" derecho-hpcg --dry-run --results-dir rel.d >/dev/null 2>&1 )
out="$(grep -h '^#PBS -o' "${TMP}/rel.d"/*/job.pbs 2>/dev/null | head -1)"
case "${out}" in
    "#PBS -o /"*) ok "a relative --results-dir is made absolute" ;;
    *) bad "a relative --results-dir reached the job script" "${out:-<no job.pbs>}" ;;
esac

#-- env.sh -----------------------------------------------------------------------
# One line in ~/.bashrc, then `submit derecho-hpcg` from any directory.  What it
# must NOT do matters as much as what it does: exporting HPCRUN_ROOT or
# HPCRUN_IMAGE_DIR would be honoured by every clone's cluster.sh, so one line
# naming one checkout would drive every other checkout's jobs at the first
# one's runner and images.
echo
echo "env.sh"
bash -n env.sh && ok "env.sh parses" || bad "env.sh has a syntax error"

# This suite exports HPCRUN_SITE_CONF and HPCRUN_IMAGE_DIR for its own reasons;
# unset them here or the check below would be testing the harness rather than
# env.sh.
envout="$(bash -c '
    unset HPCRUN_SITE_CONF HPCRUN_IMAGE_DIR
    cd "$1" || exit 1
    . "$2/env.sh" || exit 1
    . "$2/env.sh" || exit 1
    echo "submit=$(command -v submit)"
    echo "onpath=$(tr : "\n" <<< "${PATH}" | grep -c "/hpcrun$")"
    echo "imagedir=[${HPCRUN_IMAGE_DIR:-}] benchroot=[${HPCRUN_ROOT:-}] siteconf=[${HPCRUN_SITE_CONF:-}]"
' _ "${TMP}" "${HERE}" 2>&1)"

case "${envout}" in
    *"submit=${HERE}/submit"*) ok "sourcing env.sh puts this checkout's submit on PATH" ;;
    *) bad "env.sh did not put submit on PATH" "${envout}" ;;
esac
case "${envout}" in
    *"onpath=1"*) ok "sourcing it twice does not grow PATH" ;;
    *) bad "env.sh added itself to PATH more than once" "${envout}" ;;
esac
case "${envout}" in
    *"imagedir=[] benchroot=[] siteconf=[]"*)
        ok "env.sh exports nothing that could cross two checkouts" ;;
    *) bad "env.sh exported a path that site.sh would honour" "${envout}" ;;
esac

#-- the runner ------------------------------------------------------------------
echo
echo "runner"
bash -n runner.sh && ok "runner.sh parses" || bad "runner.sh has a syntax error"
( unset HPCRUN_ROOT HPCRUN_CLUSTER HPCRUN_SITE_CONF; ./runner.sh >/dev/null 2>&1 )
want "runner.sh refuses to run without a site profile" 1 "$?"

# The exec boundary.  Both entry points source the site profile and then `exec`
# runner.sh: exported VARIABLES cross an exec, shell FUNCTIONS do not.  So the
# runner arrives with HPCRUN_ROOT set and bench_site_mpi_overlay undefined,
# and dies sourcing the launcher -- after the queue wait, in a job that had
# already printed its node list.  That is what the first Casper submission hit,
# and nothing here would have caught it.
#
# Reproduced exactly: source, exec, and assert the runner gets PAST loading its
# libraries.  It still fails afterwards for want of an image and a `module`
# command, which is fine -- the assertion is about which failure comes first.
out="$(bash -c '. "$1" >/dev/null 2>&1; exec ./runner.sh' _ \
       "${HERE}/../sites/ncar/derecho/cluster.sh" 2>&1)"
case "${out}" in
    *"no site profile has been sourced"*)
        bad "the site profile's functions did not survive the exec into runner.sh" \
            "$(printf '%s' "${out}" | tail -4)" ;;
    *)  ok "runner.sh recovers the site profile across an exec" ;;
esac

# And the generator's half of it: the job names the profile so the runner
# recovers the one this job was submitted with, not one it searched for.
grep -q '^export HPCRUN_SITE_CONF=' "${d}/job.pbs" \
    && ok "job.pbs exports the profile path across the exec" \
    || bad "job.pbs does not export HPCRUN_SITE_CONF"

#-- results ---------------------------------------------------------------------
echo
echo "collect"
mkdir -p "${TMP}/res/j1"
cp ../apps/hpcg/app.d/app.yaml "${TMP}/res/j1/app.yaml"
python3 - "${TMP}/res/j1/results.jsonl" <<'PY'
import json, sys
rows = []
for place, ppn, thr, base in (("pureMPI", 128, 1, 85.0), ("ccd", 16, 8, 77.0)):
    for rep, delta in enumerate((0.0, 0.9, -0.4), start=1):
        rows.append({"schema": 1, "site": "derecho", "nodes": 2,
                     "image": {"sif": "leap-oneapi-mpich-hpcg-znver3.sif"},
                     "app": {"name": "hpcg"},
                     "placement": {"name": place, "ranks_per_node": ppn,
                                   "threads": thr, "omp_variant": "percore",
                                   "verdict": "ok", "rules": []},
                     "repeat": rep, "repeats": 3, "warm": True,
                     "wall_s": 200.0 - base + delta, "exit": 0,
                     "metrics": {"gflops": base + delta}})
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
want "repeats collapse to one line per cell" 2 \
    "$(./collect "${TMP}/res" 2>/dev/null | sed -n '3,/^$/p' | grep -c hpcg)"
want "--per-run keeps every run" 6 \
    "$(./collect "${TMP}/res" --per-run 2>/dev/null | grep -c 'leap-oneapi')"
# 85.0, 85.9, 84.6 -> median 85.0, and the mean would be 85.166...
./collect "${TMP}/res" --best 2>/dev/null | grep -q 'gflops median=85 min=84.6 (n=3)' \
    && ok "--best ranks on the median, not the mean or a single sample" \
    || bad "--best median is wrong" "$(./collect "${TMP}/res" --best 2>/dev/null | grep gflops)"

# Directions declared block-style belong to their metric, as inline ones do.
printf 'primary_fom: a\nfigures_of_merit:\n  a:\n    units: s\n    better: lower\n\n  b: {units: GB/s, better: higher}\n  c:\n    # a comment\n    better: higher\nsuccess_criteria:\n  better: lower\nbuilt_with_flags: "-DN=\\"x\\""\n' \
    > "${TMP}/block.yaml"
want "collect reads block-style and inline better:, and quoted flags" \
     "a {'a': 'lower', 'b': 'higher', 'c': 'higher'} -DN=\"x\"" \
     "$(python3 -c '
import importlib.machinery, sys
m = importlib.machinery.SourceFileLoader("collect", "./collect").load_module()
fom, better, built = m.load_app_yaml(sys.argv[1])
print(fom, better, built["built_with_flags"])' "${TMP}/block.yaml" 2>&1)"

# How each image was built, from the app.yaml beside its rows.
./collect "${TMP}/res" 2>/dev/null | head -1 | grep -q BUILD \
    && bad "collect shows a BUILD column with no built_with_* to show" \
    || ok "collect shows no BUILD column when no app.yaml has built_with_*"
printf 'built_with_march: "-march=znver3"\nbuilt_with_flags: "-O3"\nbuilt_with_openmp: "-qopenmp"\n' \
    >> "${TMP}/res/j1/app.yaml"
./collect "${TMP}/res" 2>/dev/null | sed -n 3p | grep -q -- '-O3 -qopenmp -march=znver3' \
    && ok "collect shows each row's flags, OpenMP flag and target as BUILD" \
    || bad "collect does not show BUILD" "$(./collect "${TMP}/res" 2>/dev/null)"
./collect "${TMP}/res" --per-run 2>/dev/null | head -1 | grep -q BUILD \
    && ok "--per-run shows BUILD too" || bad "--per-run has no BUILD column"
./collect "${TMP}/res" --format csv 2>/dev/null \
    | python3 -c 'import csv,sys; r=list(csv.DictReader(sys.stdin)); sys.exit(r[0]["built_with_openmp"] != "-qopenmp")' \
    && ok "--format csv has a built_with_* column each" \
    || bad "--format csv lacks built_with_openmp"

# --summary: one CSV row a cell, with the mean over its comparable runs
# (85.0, 85.9, 84.6 -> mean 85.1667, median 85).
./collect "${TMP}/res" --format csv --summary 2>/dev/null | python3 -c '
import csv, sys
r = {x["placement.name"]: x for x in csv.DictReader(sys.stdin)}
p = r["pureMPI"]
sys.exit(not (len(r) == 2 and p["n"] == "3" and p["gflops_mean"] == "85.1667"
              and p["gflops_median"] == "85.0" and p["gflops_min"] == "84.6"))' \
    && ok "--summary gives one CSV row a cell, with mean, median and min" \
    || bad "--summary is wrong" "$(./collect "${TMP}/res" --format csv --summary 2>&1 | head -3)"
# --excel: a text cell starting with - is a formula giving the text.
./collect "${TMP}/res" --format csv --excel 2>/dev/null | python3 -c '
import csv, sys
r = list(csv.DictReader(sys.stdin))[0]
sys.exit(not (r["built_with_flags"] == "=\"-O3\"" and float(r["metrics.gflops"]) > 0))' \
    && ok "--excel writes -O3 as =\"-O3\" and leaves numbers alone" \
    || bad "--excel did not guard the flags" "$(./collect "${TMP}/res" --format csv --excel 2>&1 | head -2)"
./collect "${TMP}/res" --summary >/dev/null 2>&1
want "--summary without --format csv is a usage error" 2 "$?"

# Two variants of one placement are two cells, and the table names them.
mkdir -p "${TMP}/vres/j1"
python3 - "${TMP}/vres/j1/results.jsonl" <<'PY'
import json, sys
rows = [{"schema": 2, "app": {"name": "blas"}, "image": {"sif": "x.sif"},
         "placement": {"name": "pureMPI", "ranks_per_node": 16, "threads": 1,
                       "omp_variant": "percore", "verdict": "ok", "rules": []},
         "variant": {"name": v, "env": {"OPENBLAS_CORETYPE": c}},
         "repeat": r, "repeats": 2, "warm": True, "wall_s": 5.0, "exit": 0,
         "metrics": {"dgemm_gflops_rank": g + r}}
        for v, c, g in (("haswell", "Haswell", 50), ("skylakex", "SkylakeX", 55))
        for r in (1, 2)]
open(sys.argv[1], "w").write("".join(json.dumps(x) + "\n" for x in rows))
PY
vtable="$(./collect "${TMP}/vres" 2>/dev/null)"
want "collect keeps two variants of one placement as two cells" 2 \
    "$(printf '%s\n' "${vtable}" | grep -cE ' (haswell|skylakex) ')"
printf '%s\n' "${vtable}" | head -1 | grep -q VARIANT \
    && ok "collect shows a VARIANT column when rows have one" \
    || bad "collect shows no VARIANT column" "${vtable}"

# The whole point of the sweep: its output is a runnable configuration.
./collect "${TMP}/res" --emit-profile > "${TMP}/profile.yaml" 2>/dev/null
sed '/^profiles:/,$d' experiments/derecho-hpcg.yaml > "${TMP}/round.yaml"
cat "${TMP}/profile.yaml" >> "${TMP}/round.yaml"
./validate "${TMP}/round.yaml" --profile production >/dev/null 2>&1 \
    && ok "--emit-profile output validates and selects one cell" \
    || bad "--emit-profile output does not round-trip" "$(cat "${TMP}/profile.yaml")"

echo
echo "  ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
