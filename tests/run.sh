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
	# Root-owned files created through Docker.
	docker run --rm -v "$tmp":/tmp/t "$image" rm -rf /tmp/t/home/etc >/dev/null 2>&1 || true
	rm -rf "$tmp"
}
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

echo "all tests passed"
