#!/usr/bin/env bash
#
# Fails once a base-image workaround is no longer needed, so it gets deleted.
#
# When the pinned base image carries a vulnerable OS package whose fix the
# distribution already ships, the runtime stage upgrades that package by name
# until the base image catches up. The last such workaround (CVE-2026-14456,
# 2026-08-26) said "drop this once the base image ships the fix" in a comment,
# and stayed two months after nobody was looking any more. A comment is not a
# mechanism; this is. Each workaround carries a marker:
#
#   # base-image-workaround: CVE-2026-124709 libcrypto3>=3.5.9-r2 libssl3>=3.5.9-r2
#   RUN apk add --no-cache --upgrade libcrypto3 libssl3
#
# and this script runs the stage's own pinned base image and asks its package
# manager for the installed version of each package. Once every package of a
# marker is at least the version named, the base image ships the fix and the
# marker and its RUN line have to go: that fails here, in the pull request that
# moved the digest — the Dependabot bump that brought the fixed image — so the
# workaround leaves in the same change that made it obsolete.
#
# Also fails when a marker is malformed, when the next non-comment line is not
# a RUN that names every package of the marker, or when the base image does not
# contain a named package at all: a workaround upgrades what the base image
# has, it does not add to it.
#
# Pulls the base images it needs and nothing else; a Dockerfile without
# markers costs nothing. A pull that fails is reported as SKIP, not as a
# finding, the same distinction check-base-image-pin.sh draws for Docker Hub
# rate limits.
#
# Usage: check-base-image-workarounds.sh Dockerfile [Dockerfile.other ...]

set -euo pipefail

[ $# -gt 0 ] || {
    printf 'usage: %s Dockerfile [Dockerfile.other ...]\n' "${0##*/}" >&2
    exit 2
}

fail=0
skipped=0
markers=0
note() { printf '%s\n' "$*"; }
bad() {
    printf 'FAIL  %s\n' "$*"
    fail=1
}

marker_re='^#[[:space:]]*base-image-workaround:[[:space:]]*(.*)$'
requirement_re='^([a-z0-9][a-z0-9.+_-]*)>=([^[:space:]]+)$'

# Prints "<package> <installed version> <comparison>" for each package, where
# the comparison is "lt", "ge" or "missing". Runs inside the image, so it is
# the image's own apk or dpkg that orders the versions.
probe() {
    local image=$1
    shift
    docker run --rm --pull missing --entrypoint sh "$image" -c '
        for req do
            pkg=${req%%>=*}; want=${req#*>=}
            if command -v apk >/dev/null 2>&1; then
                # `apk list`, not `apk info -v`: apk-tools 3 (Alpine 3.22 on)
                # answers the latter with the description, not name-version.
                have=$(apk list --installed "$pkg" 2>/dev/null | head -n 1 | cut -d " " -f 1)
                have=${have#"$pkg"-}
                if [ -z "$have" ]; then echo "$pkg - missing"; continue; fi
                case $(apk version -t "$have" "$want") in
                    "<") echo "$pkg $have lt" ;;
                    *) echo "$pkg $have ge" ;;
                esac
            else
                have=$(dpkg-query -W -f="\${Version}" "$pkg" 2>/dev/null || true)
                if [ -z "$have" ]; then echo "$pkg - missing"; continue; fi
                if dpkg --compare-versions "$have" lt "$want"; then
                    echo "$pkg $have lt"
                else
                    echo "$pkg $have ge"
                fi
            fi
        done' sh "$@"
}

for dockerfile in "$@"; do
    [ -f "$dockerfile" ] || {
        bad "$dockerfile does not exist."
        continue
    }
    mapfile -t lines <"$dockerfile"
    image=''
    for i in "${!lines[@]}"; do
        line=${lines[$i]}
        if [[ $line =~ ^FROM[[:space:]]+([^[:space:]]+) ]]; then
            image=${BASH_REMATCH[1]}
            continue
        fi
        [[ $line =~ $marker_re ]] || continue
        markers=$((markers + 1))
        where="$dockerfile:$((i + 1))"
        read -r -a words <<<"${BASH_REMATCH[1]}"
        id=${words[0]:-}
        reqs=("${words[@]:1}")
        if [ -z "$id" ] || [ "${#reqs[@]}" -eq 0 ]; then
            bad "$where: a marker names an advisory and at least one package>=version."
            continue
        fi
        malformed=0
        for req in "${reqs[@]}"; do
            [[ $req =~ $requirement_re ]] || {
                bad "$where: '$req' is not package>=version."
                malformed=1
            }
        done
        [ "$malformed" = 0 ] || continue
        if [ -z "$image" ]; then
            bad "$where: the marker sits above the first FROM line."
            continue
        fi
        # The next line that is neither a comment nor blank is the workaround.
        run=''
        for ((j = i + 1; j < ${#lines[@]}; j++)); do
            [[ ${lines[$j]} =~ ^[[:space:]]*(#|$) ]] && continue
            run=${lines[$j]}
            break
        done
        if [[ ! $run =~ ^RUN[[:space:]] ]]; then
            bad "$where: the line after the marker is not the RUN that applies it."
            continue
        fi
        for req in "${reqs[@]}"; do
            pkg=${req%%>=*}
            [[ " $run " == *" $pkg "* ]] || bad "$where: the RUN line does not name $pkg."
        done

        if ! answer=$(probe "$image" "${reqs[@]}" 2>/dev/null); then
            note "SKIP  $where: could not run $image to read its packages."
            skipped=1
            continue
        fi
        # An answer with a row missing is no answer: counted as "all fixed" it
        # would order a workaround removed on the strength of nothing.
        if [ "$(grep -c . <<<"$answer")" -ne "${#reqs[@]}" ]; then
            note "SKIP  $where: $image answered for fewer packages than asked."
            skipped=1
            continue
        fi
        obsolete=1
        while read -r pkg have cmp; do
            case $cmp in
            missing)
                bad "$where: $image does not contain $pkg; a workaround upgrades, it does not add."
                obsolete=0
                ;;
            lt)
                note "  ok  $where: $id still needed, $image has $pkg $have"
                obsolete=0
                ;;
            ge) note "      $where: $image has $pkg $have" ;;
            esac
        done <<<"$answer"
        if [ "$obsolete" = 1 ]; then
            bad "$where: $id is fixed in the pinned base image itself."
            note "        Delete the marker and the RUN line below it: the workaround"
            note "        now only hides that the base image moved on."
        fi
    done
done

[ "$markers" -gt 0 ] || note "  ok  no base-image workarounds"
if [ "$skipped" = 1 ]; then
    note "SKIP  Part of the check could not run (registry or Docker unavailable)."
    note "      What is reported above was checked; the rest was not. Re-run this job."
fi

exit $fail
