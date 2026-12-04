#!/usr/bin/env bash
# Runs on the source host: heracles-backup sends this script over SSH and reads
# one archive or dump from its standard output. Nothing is written to the host's
# disk. Needs bash, git and a user in the docker group (no sudo).
set -euo pipefail

# Containers to unpause on exit. Global: the EXIT trap runs after functions return.
PAUSED=()
unpause_all() {
	local container
	for container in "${PAUSED[@]}"; do
		docker unpause "$container" >/dev/null || true
	done
}
trap unpause_all EXIT

die() {
	echo "remote: $*" >&2
	exit 1
}

# Plain SQL dump of a container running the official postgres image.
dump_postgres() {
	local container=$1
	# shellcheck disable=SC2016 # expanded inside the container
	docker exec "$container" sh -c \
		'exec pg_dump --username="$POSTGRES_USER" --dbname="${POSTGRES_DB:-$POSTGRES_USER}" --clean --if-exists'
}

# tar of a whole named volume.
archive_volume() {
	local volume=$1 image=$2
	# Checked first: `docker run -v` would silently create a missing volume.
	docker volume inspect "$volume" >/dev/null 2>&1 || die "no such volume: $volume"
	docker run --rm --network none -v "$volume":/src:ro "$image" \
		tar --create --file=- --directory=/src --numeric-owner .
}

# tar of a host path, read by a helper container so root-owned files work.
archive_path() {
	local path=$1 image=$2
	# Checked first: `docker run -v` would create a missing path as an empty directory.
	[[ -e $path ]] || die "no such path: $path"
	docker run --rm --network none -v "$path":/src:ro "$image" \
		tar --create --file=- --directory=/src --numeric-owner .
}

# Prints, NUL-separated and relative to the deploy root, what git cannot give
# back: untracked and ignored files of a repository, or every file of a
# directory that is not a repository.
list_project_files() {
	local root=$1 project=$2 dir top
	dir=$root/$project
	[[ -d $dir ]] || die "no such project directory: $project"
	top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)
	if [[ $top == "$(cd "$dir" && pwd -P)" ]]; then
		# --others without --exclude-standard also lists ignored files.
		git -C "$dir" ls-files -z --others | while IFS= read -r -d '' file; do
			printf '%s\0' "$project/$file"
		done
	else
		(cd "$root" && find "$project" \( -type f -o -type l \) -print0)
	fi
}

# tar of the deployment files that git cannot give back.
# Usage: files ROOT IMAGE [--pause CONTAINER]... [--exclude PATH]... PROJECT...
archive_files() {
	local root image pause=() excludes=() projects=()
	root=$(cd "$1" && pwd -P) || die "no such deploy root: $1"
	image=$2
	shift 2
	while (($#)); do
		case $1 in
		--pause) pause+=("$2") && shift 2 ;;
		--exclude) excludes+=("${2%/}") && shift 2 ;;
		*) projects+=("$1") && shift ;;
		esac
	done
	((${#projects[@]})) || die "no project to archive"

	local list
	list=$(
		for project in "${projects[@]}"; do
			list_project_files "$root" "$project"
		done | while IFS= read -r -d '' file; do
			for exclude in "${excludes[@]}"; do
				[[ $file == "$exclude" || $file == "$exclude"/* ]] && continue 2
			done
			printf '%s\n' "$file"
		done
	)
	[[ -n $list ]] || die "no file to archive under $root"

	# Paused so that SQLite databases and the like are copied in a consistent state.
	for container in "${pause[@]}"; do
		docker pause "$container" >/dev/null || die "cannot pause $container"
		PAUSED+=("$container")
	done

	tr '\n' '\0' <<<"$list" |
		docker run --rm -i --network none -v "$root":/src:ro "$image" \
			tar --create --file=- --directory=/src --numeric-owner --null --files-from=-
}

# True for an official postgres image, with or without a registry, tag or digest.
is_postgres_image() {
	local image=${1##*/}
	image=${image%%@*}
	[[ ${image%%:*} == postgres ]]
}

# Lists what can be backed up, read-only, one tab-separated item per line:
#   project  DIR                  compose project, relative to ROOT (depth 1 or 2)
#   postgres CONTAINER            running container of the official postgres image
#   pgdata   CONTAINER  VOLUME    named volume holding the data directory of a container
#   volume   VOLUME               named volume
# Usage: discover ROOT
discover() {
	local root=$1
	[[ -d $root ]] || die "no such deploy root: $root"
	# Permission errors on unreadable data directories are shown, not fatal.
	(cd "$root" && find . -mindepth 2 -maxdepth 3 \( -type f -o -type l \) \( \
		-name 'compose*.yml' -o -name 'compose*.yaml' -o \
		-name 'docker-compose*.yml' -o -name 'docker-compose*.yaml' \) -print || true) |
		sed -e 's|^\./||' -e 's|/[^/]*$||' | LC_ALL=C sort -u | sed 's/^/project\t/'

	local containers kind name a b dir
	local -A pgdata=()
	mapfile -t containers < <(docker ps --quiet)
	if ((${#containers[@]})); then
		# One inspect for every running container: its image, then PGDATA, then its volume mounts.
		docker inspect --format \
			'{{$n := .Name}}image	{{$n}}	{{.Config.Image}}
{{range .Config.Env}}env	{{$n}}	{{.}}
{{end}}{{range .Mounts}}{{if eq .Type "volume"}}mount	{{$n}}	{{.Name}}	{{.Destination}}
{{end}}{{end}}' "${containers[@]}" |
			while IFS=$'\t' read -r kind name a b; do
				name=${name#/}
				case $kind in
				image)
					if is_postgres_image "$a"; then
						printf 'postgres\t%s\n' "$name"
					fi
					;;
				env)
					if [[ $a == PGDATA=* ]]; then
						pgdata[$name]=${a#PGDATA=}
					fi
					;;
				mount)
					# The volume holds the data directory, or a parent of it
					# (postgres 18 images expect their volume at /var/lib/postgresql).
					dir=${pgdata[$name]:-/var/lib/postgresql/data}
					if [[ $b == /var/lib/postgresql/data || $b == "$dir" || $dir == "${b%/}"/* ]]; then
						printf 'pgdata\t%s\t%s\n' "$name" "$a"
					fi
					;;
				esac
			done
	fi

	docker volume ls --quiet | LC_ALL=C sort | sed 's/^/volume\t/'
}

main() {
	local command=${1:-}
	shift || true
	case $command in
	discover) discover "$@" ;;
	postgres) dump_postgres "$@" ;;
	volume) archive_volume "$@" ;;
	path) archive_path "$@" ;;
	files) archive_files "$@" ;;
	*) die "unknown command: $command" ;;
	esac
}

# Last line: bash has read the whole script from stdin before anything runs.
main "$@"
