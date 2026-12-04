#!/usr/bin/env bash
# Integration test on the local Docker: a fake host (ssh replaced by
# tests/fake-ssh) and a real restic repository in a temporary directory.
set -euo pipefail
cd "$(dirname "$0")/.."

image=debian:bookworm-slim
id=heracles-backup-test-$$
tmp=$(mktemp -d)
home=$tmp/home

ok() { echo "ok - $*"; }
fail() {
	echo "FAIL - $*" >&2
	exit 1
}

cleanup() {
	# -v: also the anonymous data volumes of the postgres containers.
	docker rm -fv "$id-db" "$id-app" "$id-newdb" "$id-skipdb" >/dev/null 2>&1 || true
	docker volume rm "$id-vol" "$id-newvol" "${id}_redis" "$id-pgdata" >/dev/null 2>&1 || true
	docker rm -fv "$id-pg-skipdb" "$id-hiddendb" "$id-anonapp" "$id-anonstopped" "$id-vanish" >/dev/null 2>&1 || true
	docker volume rm "$id-skippgdata" ${orphan:+"$orphan"} >/dev/null 2>&1 || true
	docker rm -fv "$id-nouser" "$id-brokendb" "$id-sidecar" "$id-pglike" >/dev/null 2>&1 || true
	docker volume rm "$id-libvol" >/dev/null 2>&1 || true
	docker rmi "$id-pg" >/dev/null 2>&1 || true
	# Root-owned files created through Docker.
	docker run --rm -v "$tmp":/tmp/t "$image" rm -rf /tmp/t/home/etc >/dev/null 2>&1 || true
	rm -rf "$tmp"
}
orphan=
trap cleanup EXIT

# Glob patterns matching every name that does not start with PREFIX, quoted for
# a bash array in a config file: excluding them keeps the real containers and volumes of
# the Docker host out of the test, whatever their names. For each position i,
# the names sharing the first i characters and differing at i, plus the names
# that are a strict prefix of PREFIX.
not_prefixed_patterns() {
	local prefix=$1 i
	for ((i = 0; i < ${#prefix}; i++)); do
		printf '%q ' "${prefix:0:i}[!${prefix:i:1}]*"
		((i)) && printf '%q ' "${prefix:0:i}"
	done
}

# Like not_prefixed_patterns, for several allowed names at once: glob patterns
# matching every name except the ALLOWED ones, where an entry ending in * allows
# every name it prefixes. Lets the test reach its own anonymous volumes (hash
# names) while every other volume of the Docker host stays excluded.
# Usage: allowed_only_patterns ALLOWED...
allowed_only_patterns() {
	allowed_only_from "" "$@"
}
allowed_only_from() {
	local stem=$1 entry rest exact='' chars='' c
	shift
	local -A next=()
	for entry; do
		rest=${entry:${#stem}}
		if [[ $rest == '*' ]]; then
			return 0
		elif [[ -z $rest ]]; then
			exact=1
		else
			next[${rest:0:1}]=1
		fi
	done
	[[ -n $stem && -z $exact ]] && printf '%q ' "$stem"
	if ((${#next[@]} == 0)); then
		printf '%q ' "$stem?*"
		return 0
	fi
	# '-' first so that it is not read as a range.
	for c in "${!next[@]}"; do
		[[ $c == - ]] && chars=-$chars || chars+=$c
	done
	printf '%q ' "${stem}[!${chars}]*"
	for c in "${!next[@]}"; do
		local sub=()
		for entry; do
			[[ $entry == "$stem$c"* ]] && sub+=("$entry")
		done
		allowed_only_from "$stem$c" "${sub[@]}"
	done
}

# Starts a postgres container; extra docker run options follow the name.
start_postgres() {
	local name=$1
	shift
	docker run -d --name "$name" "$@" -e POSTGRES_PASSWORD=test -e POSTGRES_USER=app -e POSTGRES_DB=appdb postgres:16-alpine >/dev/null
}
# Waits for a postgres container, then stores MARKER in its table t.
wait_postgres() {
	local name=$1 marker=$2
	for _ in $(seq 60); do
		docker exec "$name" pg_isready -U app -d appdb >/dev/null 2>&1 && break
		sleep 1
	done
	sleep 2 # the official image restarts once after its first initialisation
	for _ in $(seq 30); do
		docker exec "$name" psql -U app -d appdb -qc "create table t (v text); insert into t values ('$marker')" 2>/dev/null && break
		sleep 1
	done
}

# Checks that do not stop the run, so that every missing behaviour shows at once.
failures=0
check() {
	local what=$1
	shift
	if "$@"; then
		ok "$what"
	else
		echo "FAIL - $what" >&2
		failures=$((failures + 1))
	fi
}

snapshot_count() {
	./heracles-backup restic snapshots --json | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))'
}

echo "# setting up the fake host"
mkdir -p "$home/deploy/app" "$home/deploy/static" "$home/etc/vpn"
(
	cd "$home/deploy/app"
	git init -q
	printf '.env\nbuild/\n' >.gitignore
	echo tracked >compose.yml
	git add .
	git -c user.name=test -c user.email=test@example.com commit -qm init
	echo SECRET=1 >.env
	echo new >untracked.txt
	mkdir build && echo rebuilt >build/out
)
echo KEY=2 >"$home/deploy/static/.env"
echo static >"$home/deploy/static/compose.yml"
docker run --rm -v "$home/etc/vpn":/d "$image" sh -c 'echo ca >/d/ca.key && chmod 600 /d/ca.key'

start_postgres "$id-db"
# Never listed in a config: found by discovery. Its data directory is a named volume.
start_postgres "$id-newdb" -v "$id-pgdata":/var/lib/postgresql/data
# Never listed, and excluded by EXCLUDE_POSTGRES in the discovery run.
start_postgres "$id-skipdb"
wait_postgres "$id-db" hello-from-db
wait_postgres "$id-newdb" hello-from-newdb
wait_postgres "$id-skipdb" hello-from-skipdb
docker volume create "$id-vol" >/dev/null
docker run --rm -v "$id-vol":/v "$image" sh -c 'echo token >/v/token'
docker run -d --name "$id-app" "$image" sleep infinity >/dev/null

cat >"$tmp/backup.conf" <<EOF
SSH_COMMAND=("$PWD/tests/fake-ssh")
SSH_HOST=test-host
SOURCE_NAME=test
RESTIC_REPOSITORY=$tmp/repo
RESTIC_PASSWORD_FILE=$tmp/secret/password
POSTGRES=($id-db)
EXCLUDE_POSTGRES=($(not_prefixed_patterns "$id"))
VOLUMES=($id-vol)
EXCLUDE_VOLUMES=($(not_prefixed_patterns "$id"))
HOST_PATHS=($home/etc/vpn)
DEPLOY_ROOT=deploy
PROJECTS=(app static)
EXCLUDES=(app/build)
PAUSE=($id-app)
HELPER_IMAGE=$image
KEEP_LAST=2
EOF
mkdir -m 700 "$tmp/run"
export HERACLES_BACKUP_CONFIG=$tmp/backup.conf FAKE_HOME=$home XDG_RUNTIME_DIR=$tmp/run

echo "# init"
./heracles-backup init >/dev/null 2>&1
[[ -s $tmp/secret/password && $(stat -c %a "$tmp/secret/password") == 600 ]] || fail "password file missing or readable by others"
ok "init creates the repository and a private password file"

echo "# run"
./heracles-backup run >"$tmp/run.log" 2>&1 || {
	cat "$tmp/run.log"
	fail "run failed"
}
ok "run succeeds"
[[ $(snapshot_count) == 1 ]] || fail "expected one snapshot"
[[ ! -e $tmp/run/heracles-backup ]] || fail "staging directory left behind"
ok "staging directory removed"
[[ $(docker inspect -f '{{.State.Paused}}' "$id-app") == false ]] || fail "container left paused"
ok "paused container resumed"

echo "# restore"
./heracles-backup restore "$tmp/out" >/dev/null 2>&1
data=$tmp/out$tmp/run/heracles-backup/data
grep -q hello-from-db "$data/postgres/$id-db.sql" || fail "postgres dump"
ok "postgres dump restored"
[[ $(tar -xOf "$data/volumes/$id-vol.tar" ./token) == token ]] || fail "volume archive"
ok "volume archive restored"
path_archive=${home#/}
[[ $(tar -xOf "$data/paths/${path_archive//\//_}_etc_vpn.tar" ./ca.key) == ca ]] || fail "root-owned host path"
ok "root-owned host path restored"
expected=$'app/.env\napp/untracked.txt\nstatic/.env\nstatic/compose.yml'
actual=$(tar -tf "$data/deployment.tar" | LC_ALL=C sort)
[[ $actual == "$expected" ]] || fail "deployment files: got [$actual]"
ok "deployment archive holds only what git lacks, without excluded paths"

echo "# retention"
./heracles-backup run >/dev/null 2>&1
./heracles-backup run >/dev/null 2>&1
[[ $(snapshot_count) == 2 ]] || fail "KEEP_LAST not applied"
ok "old snapshots forgotten"

echo "# failure"
echo "VOLUMES=($id-vol $id-missing)" >>"$tmp/backup.conf"
if ./heracles-backup run >"$tmp/fail.log" 2>&1; then
	fail "run should fail on a missing volume"
fi
grep -q "no such volume: $id-missing" "$tmp/fail.log" || fail "unclear error: $(cat "$tmp/fail.log")"
[[ $(snapshot_count) == 2 ]] || fail "a failed run saved a snapshot"
[[ ! -e $tmp/run/heracles-backup ]] || fail "staging directory left after a failure"
docker volume inspect "$id-missing" >/dev/null 2>&1 && fail "missing volume was created"
ok "a failed run saves nothing and creates nothing on the host"

echo "# discovery"
# New deployments, none listed: two found (one nested a level down), two
# excluded by EXCLUDE_PROJECTS, one without a compose file, one too deep.
for dir in newproj heracles/nested skipme heracles/old-site notcompose deep/er/proj; do
	mkdir -p "$home/deploy/$dir"
	echo "SECRET=$dir" >"$home/deploy/$dir/.env"
done
for dir in newproj skipme heracles/old-site deep/er/proj; do
	echo services: >"$home/deploy/$dir/compose.yml"
done
echo services: >"$home/deploy/heracles/nested/docker-compose.yml"
# New named volumes, none listed: one found, one excluded by EXCLUDE_VOLUMES.
for volume in "$id-newvol" "${id}_redis"; do
	docker volume create "$volume" >/dev/null
	docker run --rm -v "$volume":/v "$image" sh -c "echo $volume >/v/token"
done

# No PROJECTS, POSTGRES or VOLUMES: everything comes from discovery.
cat >"$tmp/discovery.conf" <<EOF
SSH_COMMAND=("$PWD/tests/fake-ssh")
SSH_HOST=test-host
SOURCE_NAME=test
RESTIC_REPOSITORY=$tmp/repo
RESTIC_PASSWORD_FILE=$tmp/secret/password
DEPLOY_ROOT=deploy
EXCLUDES=(app/build)
EXCLUDE_PROJECTS=('skip*' 'heracles/old-*')
EXCLUDE_POSTGRES=('*-skipdb' $(not_prefixed_patterns "$id"))
EXCLUDE_VOLUMES=('*_redis' $(not_prefixed_patterns "$id"))
HELPER_IMAGE=$image
KEEP_LAST=2
EOF
HERACLES_BACKUP_CONFIG=$tmp/discovery.conf ./heracles-backup run >"$tmp/discovery.log" 2>&1 || {
	cat "$tmp/discovery.log"
	fail "discovery run failed"
}
ok "discovery run succeeds"
HERACLES_BACKUP_CONFIG=$tmp/discovery.conf ./heracles-backup restore "$tmp/out2" >/dev/null 2>&1
data=$tmp/out2$tmp/run/heracles-backup/data
deployment=$(tar -tf "$data/deployment.tar" 2>/dev/null | LC_ALL=C sort || true)

in_deployment() { grep -qxF "$1" <<<"$deployment"; }
no_deployment_under() { ! grep -q "^$1/" <<<"$deployment"; }
dump_holds() { grep -qF "$2" "$data/postgres/$1.sql" 2>/dev/null; }
volume_holds() { [[ $(tar -xOf "$data/volumes/$1.tar" ./token 2>/dev/null) == "$1" ]]; }
# A line of the run log naming every argument.
logged() {
	local lines
	lines=$(cat "$tmp/discovery.log")
	for word; do
		lines=$(grep -F -- "$word" <<<"$lines") || return 1
	done
}

check "unlisted compose project is archived" in_deployment newproj/.env
check "unlisted nested compose project is archived" in_deployment heracles/nested/.env
check "listed-before projects are still found" in_deployment app/.env
check "EXCLUDES still applies to found projects" no_deployment_under app/build
check "project excluded by name glob is left out" no_deployment_under skipme
check "nested project excluded by glob is left out" no_deployment_under heracles/old-site
check "directory without compose file is left out" no_deployment_under notcompose
check "compose project deeper than two levels is left out" no_deployment_under deep
check "unlisted running postgres is dumped" dump_holds "$id-newdb" hello-from-newdb
check "postgres excluded by EXCLUDE_POSTGRES is not dumped" test ! -e "$data/postgres/$id-skipdb.sql"
check "non-postgres container is not dumped" test ! -e "$data/postgres/$id-app.sql"
check "unlisted named volume is archived" volume_holds "$id-newvol"
check "volume excluded by EXCLUDE_VOLUMES is not archived" test ! -e "$data/volumes/${id}_redis.tar"
check "postgres data volume is not archived as a volume" test ! -e "$data/volumes/$id-pgdata.tar"
check "log names the found project" logged newproj
check "log names the found nested project" logged heracles/nested
check "log names the found postgres" logged "$id-newdb"
check "log names the found volume" logged "$id-newvol"
check "log names the excluded project and its pattern" logged skipme 'skip*'
check "log names the excluded nested project and its pattern" logged heracles/old-site 'heracles/old-*'
check "log names the excluded postgres and its pattern" logged "$id-skipdb" '*-skipdb'
check "log names the excluded volume and its pattern" logged "${id}_redis" '*_redis'
check "old list variables are reported as no longer needed" grep -qi 'no longer needed' "$tmp/run.log"
((failures == 0)) || fail "$failures discovery check(s) failed"

echo "# discovery edge cases"
# A running postgres excluded by EXCLUDE_POSTGRES, its data in a named volume.
start_postgres "$id-pg-skipdb" -v "$id-skippgdata":/var/lib/postgresql/data
# A postgres that discovery cannot recognise (image not named postgres), listed in POSTGRES.
docker tag postgres:16-alpine "$id-pg"
docker run -d --name "$id-hiddendb" -e POSTGRES_PASSWORD=test -e POSTGRES_USER=app -e POSTGRES_DB=appdb "$id-pg" >/dev/null
wait_postgres "$id-pg-skipdb" hello-from-pg-skipdb
wait_postgres "$id-hiddendb" hello-from-hiddendb
# Anonymous volumes: one used by a running container, one by a stopped one, one
# used by none (created like Docker creates them: hash name and anonymous label).
docker run -d --name "$id-anonapp" -v /data "$image" sleep infinity >/dev/null
docker create --name "$id-anonstopped" -v /data "$image" true >/dev/null
orphan=$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')
docker volume create --label com.docker.volume.anonymous= "$orphan" >/dev/null
anon_running=$(docker inspect -f '{{range .Mounts}}{{.Name}}{{end}}' "$id-anonapp")
anon_stopped=$(docker inspect -f '{{range .Mounts}}{{.Name}}{{end}}' "$id-anonstopped")
for volume in "$anon_running" "$anon_stopped" "$orphan"; do
	docker run --rm -v "$volume":/v "$image" sh -c "echo $volume >/v/token"
done
# A compose project holding a nested compose project excluded by EXCLUDE_PROJECTS.
mkdir -p "$home/deploy/parent/skipchild"
echo SECRET=parent >"$home/deploy/parent/.env"
echo services: >"$home/deploy/parent/compose.yml"
echo SECRET=skipchild >"$home/deploy/parent/skipchild/.env"
echo services: >"$home/deploy/parent/skipchild/compose.yml"

# EXCLUDE_VOLUMES lets only the test's own volumes through: those with its
# prefix and its anonymous volumes, named after their creation.
cat >"$tmp/edge.conf" <<EOF
SSH_COMMAND=("$PWD/tests/fake-ssh")
SSH_HOST=test-host
SOURCE_NAME=test-edge
RESTIC_REPOSITORY=$tmp/repo
RESTIC_PASSWORD_FILE=$tmp/secret/password
DEPLOY_ROOT=deploy
EXCLUDES=(app/build)
PROJECTS=(notcompose)
POSTGRES=($id-hiddendb)
EXCLUDE_PROJECTS=('skip*' 'heracles/old-*' 'parent/skip*')
EXCLUDE_POSTGRES=('*-skipdb' $(not_prefixed_patterns "$id"))
EXCLUDE_VOLUMES=('*_redis' $(allowed_only_patterns "$id*" "$anon_running" "$anon_stopped" "$orphan"))
HELPER_IMAGE=$image
KEEP_LAST=2
EOF
# A deploy root that does not exist.
sed -e 's/^SOURCE_NAME=.*/SOURCE_NAME=test-noroot/' -e 's/^DEPLOY_ROOT=.*/DEPLOY_ROOT=no-such-root/' \
	-e '/^PROJECTS=/d' -e '/^POSTGRES=/d' -e '/^EXCLUDE_VOLUMES=/d' "$tmp/edge.conf" >"$tmp/noroot.conf"
echo "EXCLUDE_VOLUMES=($(not_prefixed_patterns "$id"))" >>"$tmp/noroot.conf"
# A container that stops between `docker ps` and what discovery does next:
# a docker wrapper on the fake host removes it right after the first `docker ps`.
sed -e 's/^SOURCE_NAME=.*/SOURCE_NAME=test-vanish/' -e 's/^DEPLOY_ROOT=.*/DEPLOY_ROOT=deploy/' \
	-e "s/^EXCLUDE_PROJECTS=.*/EXCLUDE_PROJECTS=('*')/" "$tmp/noroot.conf" >"$tmp/vanish.conf"
docker run -d --name "$id-vanish" "$image" sleep infinity >/dev/null
mkdir "$tmp/shim"
real_docker=$(command -v docker)
cat >"$tmp/shim/docker" <<EOF
#!/usr/bin/env bash
status=0
$(printf '%q' "$real_docker") "\$@" || status=\$?
if [[ \$1 == ps || "\$1 \${2:-}" == "container ls" ]] && mkdir $(printf '%q' "$tmp/shim/fired") 2>/dev/null; then
	$(printf '%q' "$real_docker") rm -f $(printf '%q' "$id-vanish") >/dev/null 2>&1
fi
exit \$status
EOF
chmod +x "$tmp/shim/docker"

# Runs heracles-backup run with CONFIG into LOG, then restores the snapshot of
# that run, if it succeeded, into OUT; extra arguments are environment settings.
run_and_restore() {
	local config=$1 log=$2 out=$3
	shift 3
	if env HERACLES_BACKUP_CONFIG="$config" "$@" ./heracles-backup run >"$log" 2>&1; then
		HERACLES_BACKUP_CONFIG=$config ./heracles-backup restore "$out" >/dev/null 2>&1
	else
		echo "# run with ${config##*/} failed:" && sed 's/^/#   /' "$log"
		return 1
	fi
}
edge_ok=true noroot_ok=true vanish_ok=true
run_and_restore "$tmp/edge.conf" "$tmp/edge.log" "$tmp/out3" || edge_ok=false
run_and_restore "$tmp/noroot.conf" "$tmp/noroot.log" "$tmp/out4" || noroot_ok=false
run_and_restore "$tmp/vanish.conf" "$tmp/vanish.log" "$tmp/out5" PATH="$tmp/shim:$PATH" || vanish_ok=false

# A line of LOG naming every argument.
logged_in() {
	local lines
	lines=$(cat "$1")
	shift
	for word; do
		lines=$(grep -F -- "$word" <<<"$lines") || return 1
	done
}
warned_about_root() { grep -qi warn <<<"$(grep -F no-such-root "$tmp/noroot.log")"; }
vanished() { [[ -d $tmp/shim/fired ]] && ! docker inspect "$id-vanish" >/dev/null 2>&1; }

check "edge-case discovery run succeeds" "$edge_ok"
data=$tmp/out3$tmp/run/heracles-backup/data
deployment=$(tar -tf "$data/deployment.tar" 2>/dev/null | LC_ALL=C sort || true)
check "data volume of a running excluded postgres is not archived" test ! -e "$data/volumes/$id-skippgdata.tar"
check "log says why the excluded postgres data volume is skipped" \
	logged_in "$tmp/edge.log" "skipped volume: $id-skippgdata" "$id-pg-skipdb"
check "orphan anonymous volume is not archived" test ! -e "$data/volumes/$orphan.tar"
check "log names the skipped orphan anonymous volume" \
	logged_in "$tmp/edge.log" "skipped volume: $orphan (anonymous, unused)"
check "anonymous volume of a running container is archived" volume_holds "$anon_running"
check "anonymous volume of a stopped container is archived" volume_holds "$anon_stopped"
check "listed project without compose file is archived" in_deployment notcompose/.env
check "log says the project is kept because listed" logged_in "$tmp/edge.log" notcompose "kept because listed in"
check "listed postgres with an unrecognised image is dumped" dump_holds "$id-hiddendb" hello-from-hiddendb
check "log says the postgres is kept because listed" logged_in "$tmp/edge.log" "$id-hiddendb" "kept because listed in"
check "parent compose project is archived" in_deployment parent/.env
check "excluded nested project is left out of its parent's archive" no_deployment_under parent/skipchild

check "run without the deploy root succeeds" "$noroot_ok"
data=$tmp/out4$tmp/run/heracles-backup/data
check "log warns about the missing deploy root" warned_about_root
check "databases are dumped without the deploy root" dump_holds "$id-newdb" hello-from-newdb
check "volumes are archived without the deploy root" volume_holds "$id-newvol"
check "no deployment archive without the deploy root" test ! -e "$data/deployment.tar"

check "a container vanished during discovery" vanished
check "run succeeds when a container vanishes during discovery" "$vanish_ok"
data=$tmp/out5$tmp/run/heracles-backup/data
check "databases are dumped when a container vanishes" dump_holds "$id-newdb" hello-from-newdb
((failures == 0)) || fail "$failures edge-case check(s) failed"

echo "# discovery follow-ups"
# A postgres started without POSTGRES_USER: its user and database are postgres.
docker run -d --name "$id-nouser" -e POSTGRES_PASSWORD=test postgres:16-alpine >/dev/null
# A postgres whose dump fails, deterministically: its POSTGRES_DB is dropped, so
# pg_dump --dbname=appdb gets 'database "appdb" does not exist' while the
# container keeps running.
start_postgres "$id-brokendb"
for _ in $(seq 60); do
	docker exec "$id-nouser" pg_isready -U postgres -d postgres >/dev/null 2>&1 && break
	sleep 1
done
sleep 2 # the official image restarts once after its first initialisation
for _ in $(seq 30); do
	docker exec "$id-nouser" psql -U postgres -d postgres -qc "create table t (v text); insert into t values ('hello-from-nouser')" 2>/dev/null && break
	sleep 1
done
wait_postgres "$id-brokendb" hello-from-brokendb
docker exec "$id-brokendb" dropdb -U app appdb
# A sidecar that is not a postgres, its named volume mounted at /var/lib.
docker volume create "$id-libvol" >/dev/null
docker run --rm -v "$id-libvol":/v "$image" sh -c "echo $id-libvol >/v/token"
docker run -d --name "$id-sidecar" -v "$id-libvol":/var/lib "$image" sleep infinity >/dev/null
# A postgres-like container discovery cannot recognise (retagged image, PGDATA
# set by the image), not listed in POSTGRES.
docker run -d --name "$id-pglike" -e POSTGRES_PASSWORD=test "$id-pg" >/dev/null
pglike_volume=$(docker inspect -f '{{range .Mounts}}{{.Name}}{{end}}' "$id-pglike")
# A git project holding a nested compose project that is its own git repository.
mkdir -p "$home/nest/gitparent"
(
	cd "$home/nest/gitparent"
	git init -q
	echo services: >compose.yml
	git add .
	git -c user.name=test -c user.email=test@example.com commit -qm init
	echo SECRET=gitparent >.env
	mkdir child && cd child
	git init -q
	echo services: >compose.yml
	echo tracked >tracked.txt
	git add .
	git -c user.name=test -c user.email=test@example.com commit -qm init
	echo SECRET=child >.env
)

# Each run lets through only the items of its case.
cat >"$tmp/followups.conf" <<EOF
SSH_COMMAND=("$PWD/tests/fake-ssh")
SSH_HOST=test-host
SOURCE_NAME=test-followups
RESTIC_REPOSITORY=$tmp/repo
RESTIC_PASSWORD_FILE=$tmp/secret/password
DEPLOY_ROOT=nest
EXCLUDE_POSTGRES=('*')
EXCLUDE_VOLUMES=($(allowed_only_patterns "$id-libvol" "$pglike_volume"))
HELPER_IMAGE=$image
KEEP_LAST=2
EOF
sed -e 's/^SOURCE_NAME=.*/SOURCE_NAME=test-nouser/' -e '/^EXCLUDE_/d' "$tmp/followups.conf" >"$tmp/nouser.conf"
cat >>"$tmp/nouser.conf" <<EOF
EXCLUDE_PROJECTS=('*')
EXCLUDE_POSTGRES=($(allowed_only_patterns "$id-nouser"))
EXCLUDE_VOLUMES=('*')
EOF
sed -e 's/^SOURCE_NAME=.*/SOURCE_NAME=test-broken/' -e '/^EXCLUDE_POSTGRES=/d' "$tmp/nouser.conf" >"$tmp/broken.conf"
echo "EXCLUDE_POSTGRES=($(allowed_only_patterns "$id-db" "$id-brokendb"))" >>"$tmp/broken.conf"

followups_ok=true nouser_ok=true broken_failed=false
run_and_restore "$tmp/followups.conf" "$tmp/followups.log" "$tmp/out6" || followups_ok=false
run_and_restore "$tmp/nouser.conf" "$tmp/nouser.log" "$tmp/out7" || nouser_ok=false
# The run with a failing dump must fail, yet save the snapshot of the rest.
if HERACLES_BACKUP_CONFIG=$tmp/broken.conf ./heracles-backup run >"$tmp/broken.log" 2>&1; then
	echo "# run with broken.conf succeeded:" && sed 's/^/#   /' "$tmp/broken.log"
else
	broken_failed=true
fi
HERACLES_BACKUP_CONFIG=$tmp/broken.conf ./heracles-backup restore "$tmp/out8" >/dev/null 2>&1 || true

# A line of LOG naming CONTAINER and calling it an error or a failure.
failure_logged() { grep -qiE 'error|fail' <<<"$(grep -F -- "$2" "$1")"; }
# A line of LOG naming CONTAINER and calling it a warning.
warning_logged() { grep -qi warn <<<"$(grep -F -- "$2" "$1")"; }
not_in_deployment() { ! in_deployment "$1"; }

check "follow-up discovery run succeeds" "$followups_ok"
data=$tmp/out6$tmp/run/heracles-backup/data
deployment=$(tar -tf "$data/deployment.tar" 2>/dev/null | LC_ALL=C sort || true)
check "git parent project keeps its untracked file" in_deployment gitparent/.env
check "nested git repository keeps its untracked file" in_deployment gitparent/child/.env
check "tracked file of a nested git repository is not archived" not_in_deployment gitparent/child/tracked.txt
check "git directory of a nested git repository is not archived" no_deployment_under gitparent/child/.git
check "volume of a non-postgres container mounted at /var/lib is archived" volume_holds "$id-libvol"
check "log warns about the unrecognised postgres-like container" warning_logged "$tmp/followups.log" "$id-pglike"
check "data volume of the unrecognised postgres-like container is not archived" \
	test ! -e "$data/volumes/$pglike_volume.tar"

check "run with a postgres started without POSTGRES_USER succeeds" "$nouser_ok"
data=$tmp/out7$tmp/run/heracles-backup/data
check "postgres started without POSTGRES_USER is dumped" dump_holds "$id-nouser" hello-from-nouser

check "run with a failing dump exits non-zero" "$broken_failed"
data=$tmp/out8$tmp/run/heracles-backup/data
check "snapshot is saved with the other dumps when one dump fails" dump_holds "$id-db" hello-from-db
check "log names the failed dump" failure_logged "$tmp/broken.log" "$id-brokendb"
((failures == 0)) || fail "$failures follow-up check(s) failed"

echo "all tests passed"
