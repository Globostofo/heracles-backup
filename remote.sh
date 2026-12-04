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

# Plain SQL dump of a container running the official postgres image. Without
# POSTGRES_USER, the image creates the user postgres and a database of that name.
dump_postgres() {
	local container=$1
	# shellcheck disable=SC2016 # expanded inside the container
	docker exec "$container" sh -c \
		'user=${POSTGRES_USER:-postgres}
		exec pg_dump --username="$user" --dbname="${POSTGRES_DB:-$user}" --clean --if-exists'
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

	# Each project is archived with its own rule: a project nested in another
	# one is left out of the outer project's files and listed on its own.
	local list project other nested=()
	list=$(
		for project in "${projects[@]}"; do
			nested=()
			for other in "${projects[@]}"; do
				[[ $other == "$project"/* ]] && nested+=("$other")
			done
			list_project_files "$root" "$project" | while IFS= read -r -d '' file; do
				for exclude in "${excludes[@]}" "${nested[@]}"; do
					[[ $file == "$exclude" || $file == "$exclude"/* ]] && continue 2
				done
				printf '%s\n' "$file"
			done || exit 1
		done | awk '!seen[$0]++'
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

# Prints, for the running CONTAINERS, their image, then PGDATA, then their
# volume mounts, one tab-separated line each. A container that stopped since it
# was listed makes `docker inspect` fail: the running containers are then listed
# again and inspected once more.
inspect_running() {
	# shellcheck disable=SC2016 # a Go template, not a shell expression
	local format='{{$n := .Name}}image	{{$n}}	{{.Config.Image}}
{{range .Config.Env}}env	{{$n}}	{{.}}
{{end}}{{range .Mounts}}{{if eq .Type "volume"}}mount	{{$n}}	{{.Name}}	{{.Destination}}
{{end}}{{end}}'
	local output containers
	if output=$(docker inspect --format "$format" "$@" 2>/dev/null); then
		printf '%s\n' "$output"
		return 0
	fi
	mapfile -t containers < <(docker ps --quiet)
	((${#containers[@]})) || return 0
	docker inspect --format "$format" "${containers[@]}"
}

# Lists what can be backed up, read-only, one tab-separated item per line:
#   noroot   ROOT                 ROOT does not exist: no project is listed
#   project  DIR                  compose project, relative to ROOT (depth 1 or 2)
#   postgres CONTAINER            running container of the official postgres image
#   pglike   CONTAINER            running container of another image that sets PGDATA
#   pgdata   CONTAINER  VOLUME    volume holding the data directory of a container
#                                 of either kind
#   volume   VOLUME               volume
#   orphan   VOLUME               anonymous volume used by no container, running or stopped
# Usage: discover ROOT
discover() {
	local root=$1
	if [[ -d $root ]]; then
		# Permission errors on unreadable data directories are shown, not fatal.
		(cd "$root" && find . -mindepth 2 -maxdepth 3 \( -type f -o -type l \) \( \
			-name 'compose*.yml' -o -name 'compose*.yaml' -o \
			-name 'docker-compose*.yml' -o -name 'docker-compose*.yaml' \) -print || true) |
			sed -e 's|^\./||' -e 's|/[^/]*$||' | LC_ALL=C sort -u | sed 's/^/project\t/'
	else
		printf 'noroot\t%s\n' "$root"
	fi

	local containers kind name a b dir inspected
	local -A pgdata=() recognised=()
	mapfile -t containers < <(docker ps --quiet)
	if ((${#containers[@]})); then
		inspected=$(inspect_running "${containers[@]}")
		while IFS=$'\t' read -r kind name a b; do
			name=${name#/}
			case $kind in
			image)
				if is_postgres_image "$a"; then
					recognised[$name]=1
					printf 'postgres\t%s\n' "$name"
				fi
				;;
			env)
				if [[ $a == PGDATA=* ]]; then
					pgdata[$name]=${a#PGDATA=}
					[[ -n ${recognised[$name]:-} ]] || printf 'pglike\t%s\n' "$name"
				fi
				;;
			mount)
				# Only for a postgres container, recognised or setting PGDATA:
				# the volume holds the data directory, or a parent of it
				# (postgres 18 images expect their volume at /var/lib/postgresql).
				if [[ -n ${recognised[$name]:-} ]]; then
					dir=${pgdata[$name]:-/var/lib/postgresql/data}
					[[ $b == /var/lib/postgresql/data ]] && dir=$b
				elif [[ -n ${pgdata[$name]:-} ]]; then
					dir=${pgdata[$name]}
				else
					continue
				fi
				if [[ $b == "$dir" || $dir == "${b%/}"/* ]]; then
					printf 'pgdata\t%s\t%s\n' "$name" "$a"
				fi
				;;
			esac
		done <<<"$inspected"
	fi

	docker volume ls --quiet | LC_ALL=C sort | sed 's/^/volume\t/'

	# Anonymous: a hash name, or the label Docker sets on the volumes it creates
	# for a `VOLUME` of an image or a `-v /path`. Dangling: used by no container.
	local volume
	local -A labelled=()
	while IFS= read -r volume; do
		labelled[$volume]=1
	done < <(docker volume ls --quiet --filter label=com.docker.volume.anonymous)
	docker volume ls --quiet --filter dangling=true | LC_ALL=C sort |
		while IFS= read -r volume; do
			if [[ -n ${labelled[$volume]:-} || $volume =~ ^[0-9a-f]{64}$ ]]; then
				printf 'orphan\t%s\n' "$volume"
			fi
		done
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
