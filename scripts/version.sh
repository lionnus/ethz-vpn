#!/bin/bash
# Single source of truth for the app version: git tags of the form vMAJOR.MINOR.PATCH
# (optionally with a pre-release suffix, e.g. v2.1.0-beta.1).
#
#   scripts/version.sh                 print "<version> <build>" for the current checkout
#   scripts/version.sh check <tag>     fail unless <tag> is valid semver and newer than every
#                                      other release tag; print "<version> <build>"
#
# <version> is MAJOR.MINOR.PATCH (CFBundleShortVersionString allows nothing else),
# <build> is the commit count, which only ever grows (CFBundleVersion).

set -euo pipefail

readonly SEMVER_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$'

build_number() { git rev-list --count HEAD; }

release_tags() { git tag --list 'v*' | grep -E "$SEMVER_RE" || true; }

core() { local t=${1#v}; printf '%s\n' "${t%%-*}"; }

# Succeeds when tag $1 is a strictly higher semver than tag $2.
# Equal cores: a final release beats a pre-release; pre-releases compare by suffix.
newer() {
	local a b i
	IFS=. read -r -a a <<<"$(core "$1")"
	IFS=. read -r -a b <<<"$(core "$2")"
	for i in 0 1 2; do
		((a[i] > b[i])) && return 0
		((a[i] < b[i])) && return 1
	done
	local pa='' pb=''
	[[ $1 == *-* ]] && pa=${1#*-}
	[[ $2 == *-* ]] && pb=${2#*-}
	[[ -z $pa && -n $pb ]] && return 0
	[[ -z $pa || -z $pb || $pa == "$pb" ]] && return 1
	[[ $(printf '%s\n%s\n' "$pa" "$pb" | sort -V | tail -n1) == "$pa" ]]
}

latest_tag() {
	local t best=''
	for t in $(release_tags); do
		[[ $t == "${1:-}" ]] && continue
		if [[ -z $best ]] || newer "$t" "$best"; then best=$t; fi
	done
	printf '%s\n' "$best"
}

case ${1:-} in
	"")
		latest=$(latest_tag)
		printf '%s %s\n' "$(core "${latest:-v0.0.0}")" "$(build_number)"
		;;
	check)
		tag=${2:?usage: $0 check <tag>}
		if [[ ! $tag =~ $SEMVER_RE ]]; then
			echo "error: tag '$tag' is not semver; use vMAJOR.MINOR.PATCH, e.g. v2.1.0" >&2
			exit 1
		fi
		newest_other=$(latest_tag "$tag")
		if [[ -n $newest_other ]] && ! newer "$tag" "$newest_other"; then
			echo "error: tag '$tag' is not newer than existing release $newest_other" >&2
			exit 1
		fi
		printf '%s %s\n' "$(core "$tag")" "$(build_number)"
		;;
	*)
		echo "usage: $0 [check <tag>]" >&2
		exit 64
		;;
esac
