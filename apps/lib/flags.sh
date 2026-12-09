#!/bin/bash
#-------------------------------------------------------------------------------
# apps/lib/flags.sh -- an app's optimization flags for the image's compiler.
#
#     source "${SCRIPTDIR}/../lib/flags.sh"
#     OPT_FLAGS="$(app_opt_flags "${SCRIPTDIR}/flags")"
#
# Two kinds of compile flag, kept in two places:
#   - the TARGET (-march=znver3, -tp=zen3) is a fact about a machine.  It is
#     the cluster's images.march, reaches build.sh as APP_MARCH_FLAGS, and is
#     never written here.
#   - the OPTIMIZATION flags (-O3, a vectorizer or streaming-store option) are
#     a fact about an app and a compiler.  They live in apps/<app>/flags:
#
#         # family: flags      -- COMPILER_FAMILY, from the base's contract
#         default: -O3
#         oneapi:  -O3 -qopt-streaming-stores=always
#
#     The line for the image's COMPILER_FAMILY wins, else `default:`.  An
#     empty value is a decision ("no flags"), not a gap.
#
# APP_OPT_FLAGS, when set, replaces the file's choice for one build: the way
# to try a flag without editing the file.  Set and empty means no flags, as
# an empty line in the file does; unset means the file decides.  Whatever is used, a build.sh
# records it in the installed app.yaml as built_with_flags, beside the
# target (built_with_march), the OpenMP flag it probed (built_with_openmp)
# and, for an app that compiles with -D defines, those (built_with_defines).
#-------------------------------------------------------------------------------

# app_opt_flags <flags-file> -- print the flags for ${COMPILER_FAMILY}.
app_opt_flags () {
    local file="$1"
    if [ -n "${APP_OPT_FLAGS+set}" ]; then
        printf '%s\n' "${APP_OPT_FLAGS}"
        return 0
    fi
    [ -f "${file}" ] || { echo "app_opt_flags: no flags file ${file}" >&2; return 1; }
    awk -v fam="${COMPILER_FAMILY:-}" '
        { sub(/#.*/, "") }
        /^[[:space:]]*$/ { next }
        {
            key = $0; sub(/:.*/, "", key); gsub(/[[:space:]]/, "", key)
            val = $0; sub(/^[^:]*:[[:space:]]*/, "", val); sub(/[[:space:]]+$/, "", val)
            if (key == fam)       { mine = val; have = 1 }
            if (key == "default") { dflt = val; hasd = 1 }
        }
        END {
            if (have)      print mine
            else if (hasd) print dflt
            else { printf "app_opt_flags: no line for %s and no default\n", fam > "/dev/stderr"; exit 1 }
        }' "${file}"
}

# app_record_flags <app.yaml> <march> <opt> [<openmp>] -- the provenance
# lines every app's installed contract ends with.  built_with_openmp only for
# an app that compiles with OpenMP: under icx, -qopenmp and -fopenmp compile
# the same directives differently, so the flag is part of what was built.
app_record_flags () {
    printf 'built_with_march: %s\n' "$(_yaml_dq "${2:-compiler default}")" >> "$1"
    printf 'built_with_flags: %s\n' "$(_yaml_dq "$3")" >> "$1"
    [ -z "${4:-}" ] || printf 'built_with_openmp: %s\n' "$(_yaml_dq "$4")" >> "$1"
}

# _yaml_dq <text> -- <text> as a YAML double-quoted scalar: a flag such as
# -DNAME=\"x\" or a backslash in a path must reach app.yaml as written, and
# leave it valid YAML.  Backslash first, then the quote.
_yaml_dq () {
    local s="${1//\\/\\\\}"
    printf '"%s"' "${s//\"/\\\"}"
}

# app_record_defines <app.yaml> <binary>=<defines> ... -- the -D defines each
# binary was compiled with, as built_with_defines, one key a binary (its file
# name).  For an app whose binaries differ by them -- STREAM's array size, its
# TUNED kernels -- they are what tells two binaries of one image apart.
app_record_defines () {
    local yaml="$1" pair; shift
    [ $# -gt 0 ] || return 0
    printf 'built_with_defines:\n' >> "${yaml}"
    for pair in "$@"; do
        printf '  %s: %s\n' "${pair%%=*}" "$(_yaml_dq "${pair#*=}")" >> "${yaml}"
    done
}
