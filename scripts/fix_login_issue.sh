#!/bin/bash
# Script to diagnose and fix login issues.
# Connects to PostgreSQL (classic host install first, then docker container / compose)
# using the same credentials as scripts/db_connect.sh, and sets/modifies the password of
# admin@opcp-psmc.com in the "users" table.
# It can also reset the PostgreSQL password of the PG_USER role, create PG_DB when it is
# missing, and realign the password used by the backend (DATABASE_URL / POSTGRES_PASSWORD).

# Run from the project root so .env and docker-compose.yml are found
cd "$(dirname "$0")/.." || exit 1

ADMIN_EMAIL="admin@opcp-psmc.com"

# ---------------------------------------------------------------------------
# Database connection (same logic as scripts/db_connect.sh)
# ---------------------------------------------------------------------------
load_env_var() {
    local name="$1" line value
    if [ -n "${!name}" ]; then
        return
    fi
    [ -f .env ] || return 0
    line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${name}=" .env | tail -n 1) || true
    [ -n "$line" ] || return 0
    value="${line#*=}"
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
    export "$name=$value"
}

for v in PG_USER PG_PASSWORD PG_HOST PG_PORT PG_DB DATABASE_URL \
         POSTGRES_USER POSTGRES_PASSWORD POSTGRES_DB; do
    load_env_var "$v"
 done

DB_USER="${PG_USER:-$POSTGRES_USER}"
DB_PASS="${PG_PASSWORD:-$POSTGRES_PASSWORD}"
DB_HOST="$PG_HOST"
DB_PORT="$PG_PORT"
DB_NAME="${PG_DB:-$POSTGRES_DB}"

if [ -n "$DATABASE_URL" ]; then
    DB_USER=${DB_USER:-$(echo "$DATABASE_URL" | sed -n 's/.*:\/\/\([^:]*\):.*/\1/p')}
    DB_PASS=${DB_PASS:-$(echo "$DATABASE_URL" | sed -n 's/.*:\/\/[^:]*:\([^@]*\)@.*/\1/p')}
    DB_HOST=${DB_HOST:-$(echo "$DATABASE_URL" | sed -n 's/.*@\([^:\/]*\)[:\/].*/\1/p')}
    DB_PORT=${DB_PORT:-$(echo "$DATABASE_URL" | sed -n 's/.*:\([0-9]*\)\/.*/\1/p')}
    DB_NAME=${DB_NAME:-$(echo "$DATABASE_URL" | sed -n 's/.*\/\([^?]*\).*/\1/p')}
fi

if [ -z "$DB_USER" ] || [ -z "$DB_NAME" ]; then
    echo "❌ Error: set PG_USER and PG_DB (or DATABASE_URL) in the environment or .env"
    exit 1
fi

PROJECT_DIR="$(pwd)"
DB_HOST="${DB_HOST:-localhost}"
DB_PORT="${DB_PORT:-5432}"

HAS_DOCKER=0
command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1 && HAS_DOCKER=1

# docker compose v2 plugin, or legacy docker-compose binary
COMPOSE=""
if [ "$HAS_DOCKER" -eq 1 ] && docker compose version >/dev/null 2>&1; then
    COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE="docker-compose"
fi

# Locate the running postgres container (compose labels, then container name from docker-compose.yml)
CONTAINER=""
if [ "$HAS_DOCKER" -eq 1 ]; then
    CONTAINER=$(docker ps -q \
        --filter "label=com.docker.compose.project.working_dir=$PROJECT_DIR" \
        --filter "label=com.docker.compose.service=postgres" | head -n 1)
    if [ -z "$CONTAINER" ]; then
        CONTAINER=$(docker ps -q --filter "name=^opcp-workspace-postgres-${USER_ID:-1}-5432$" | head -n 1)
    fi
fi

# The deployment is started with a custom compose project name and its own env file
# (e.g. -p opcp-workspace-1-6124 --env-file .env.prod). A bare `docker compose` from this
# directory targets a different, empty project, so scope every compose call to the project
# that actually owns the running containers.
COMPOSE_ARGS=""
COMPOSE_ENVFILE=""
if [ -n "$CONTAINER" ]; then
    COMPOSE_PROJECT=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$CONTAINER" 2>/dev/null)
    COMPOSE_ENVFILE=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.environment_file"}}' "$CONTAINER" 2>/dev/null)
    [ -n "$COMPOSE_PROJECT" ] && COMPOSE_ARGS="$COMPOSE_ARGS -p $COMPOSE_PROJECT"
    [ -n "$COMPOSE_ENVFILE" ] && [ -f "$COMPOSE_ENVFILE" ] && COMPOSE_ARGS="$COMPOSE_ARGS --env-file $COMPOSE_ENVFILE"
    COMPOSE_ARGS="${COMPOSE_ARGS# }"
fi
compose() { $COMPOSE $COMPOSE_ARGS "$@"; }

# Published host port for a container port. `docker port` fails while a container is
# restarting, so read the binding from the container config instead.
published_port() {
    local cid="$1" cport="$2" port
    port=$(docker inspect -f "{{with index .HostConfig.PortBindings \"$cport\"}}{{(index . 0).HostPort}}{{end}}" "$cid" 2>/dev/null)
    [ -n "$port" ] || port=$(docker port "$cid" "$cport" 2>/dev/null | head -n 1 | sed 's/.*://')
    echo "$port"
}

# The deployment's port variables (USER_ID, HTTP_PORT2, HTTPS_PORT2, HTTP_PORT, HTTPS_PORT)
# are not stored in the env file: they were passed on the command line. Recover them from
# the running containers so a compose recreate keeps the same names and published ports.
if [ -n "$COMPOSE_PROJECT" ]; then
    svc_cid() {
        docker ps -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT" \
            --filter "label=com.docker.compose.service=$1" | head -n 1
    }
    APP_CID=$(svc_cid backend-component)
    PG_CID=$(svc_cid postgres)
    FE_CID=$(svc_cid frontend)
    FEC_CID=$(svc_cid frontend-component)
    APP_NAME=$(docker inspect -f '{{.Name}}' "$APP_CID" 2>/dev/null | sed 's|^/||')
    DERIVED_USER_ID=$(echo "$APP_NAME" | sed -n 's/^opcp-workspace-app-\([0-9]*\)-.*/\1/p')
    DERIVED_HTTP_PORT2=$(published_port "$APP_CID" 8000/tcp)
    DERIVED_HTTPS_PORT2=$(published_port "$PG_CID" 5432/tcp)
    DERIVED_HTTP_PORT=$(published_port "$FE_CID" 8001/tcp)
    DERIVED_HTTPS_PORT=$(published_port "$FEC_CID" 443/tcp)
    [ -n "$DERIVED_USER_ID" ] && export USER_ID="$DERIVED_USER_ID"
    [ -n "$DERIVED_HTTP_PORT2" ] && export HTTP_PORT2="$DERIVED_HTTP_PORT2"
    [ -n "$DERIVED_HTTPS_PORT2" ] && export HTTPS_PORT2="$DERIVED_HTTPS_PORT2"
    [ -n "$DERIVED_HTTP_PORT" ] && export HTTP_PORT="$DERIVED_HTTP_PORT"
    [ -n "$DERIVED_HTTPS_PORT" ] && export HTTPS_PORT="$DERIVED_HTTPS_PORT"
fi

# Detect how to reach postgres, in order:
#   1. classic install: psql on the host connecting to $DB_HOST:$DB_PORT
#   2. host psql against the published port of the postgres container
#   3. docker container (compose labels, then container name from docker-compose.yml)
#   4. docker compose service "postgres"
PSQL_MODE=""
if command -v psql >/dev/null 2>&1; then
    if PGPASSWORD="$DB_PASS" PGCONNECT_TIMEOUT=5 psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" \
        -X -t -A -c "SELECT 1" </dev/null >/dev/null 2>&1; then
        PSQL_MODE="host"
    elif [ "$HAS_DOCKER" -eq 1 ] && [ -n "$CONTAINER" ]; then
        PUB_PORT=$(published_port "$CONTAINER" 5432/tcp)
        if [ -n "$PUB_PORT" ] && PGPASSWORD="$DB_PASS" PGCONNECT_TIMEOUT=5 psql -h 127.0.0.1 -p "$PUB_PORT" \
            -U "$DB_USER" -d "$DB_NAME" -X -t -A -c "SELECT 1" </dev/null >/dev/null 2>&1; then
            PSQL_MODE="host"; DB_HOST="127.0.0.1"; DB_PORT="$PUB_PORT"
        fi
    fi
fi
if [ -z "$PSQL_MODE" ] && [ "$HAS_DOCKER" -eq 1 ]; then
    if [ -n "$CONTAINER" ]; then
        PSQL_MODE="container"
    elif [ -n "$COMPOSE" ] && [ -n "$(compose ps -q postgres 2>/dev/null)" ]; then
        PSQL_MODE="compose"
    fi
fi

# Run psql against the detected backend. SQL is read from stdin; extra args are passed to psql.
run_psql() {
    case "$PSQL_MODE" in
        host)
            PGPASSWORD="$DB_PASS" psql -X -v ON_ERROR_STOP=1 -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" "$@" ;;
        container)
            docker exec -i -e PGPASSWORD="$DB_PASS" "$CONTAINER" psql -X -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" "$@" ;;
        compose)
            compose exec -T -e PGPASSWORD="$DB_PASS" postgres psql -X -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" "$@" ;;
        *)
            echo "❌ PostgreSQL not reachable (no host psql connection to $DB_HOST:$DB_PORT, no postgres container)" >&2
            return 1 ;;
    esac
}

# Check that $1 is the current password of $DB_USER, forcing password auth (TCP).
verify_db_password() {
    local pw="$1" ip
    if [ "$PSQL_MODE" = "host" ]; then
        PGPASSWORD="$pw" PGCONNECT_TIMEOUT=5 psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" \
            -X -t -A -c "SELECT 1" </dev/null >/dev/null 2>&1
        return $?
    fi
    [ -n "$CONTAINER" ] || return 1
    ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$CONTAINER" 2>/dev/null)
    [ -n "$ip" ] || return 1
    docker exec -e PGPASSWORD="$pw" "$CONTAINER" psql -h "$ip" -U "$DB_USER" -d "$DB_NAME" \
        -X -t -A -c "SELECT 1" </dev/null >/dev/null 2>&1
}

# Replace (or append) NAME=value in an env file without touching the other lines.
update_env_var() {
    local file="$1" name="$2" value="$3"
    [ -f "$file" ] || return 0
    python3 - "$file" "$name" "$value" <<'PY'
import re, sys, pathlib
path, name, value = sys.argv[1], sys.argv[2], sys.argv[3]
p = pathlib.Path(path)
lines = p.read_text().splitlines()
pat = re.compile(r'^\s*(export\s+)?' + re.escape(name) + r'=')
out, done = [], False
for line in lines:
    if pat.match(line):
        out.append(f"{name}={value}")
        done = True
    else:
        out.append(line)
if not done:
    out.append(f"{name}={value}")
p.write_text("\n".join(out) + "\n")
PY
}

# Replace the password inside a postgresql:// URL stored in an env file.
update_env_url_password() {
    local file="$1" name="$2" value="$3"
    [ -f "$file" ] || return 0
    python3 - "$file" "$name" "$value" <<'PY'
import re, sys, pathlib
path, name, value = sys.argv[1], sys.argv[2], sys.argv[3]
p = pathlib.Path(path)
pat = re.compile(r'^(\s*(?:export\s+)?' + re.escape(name) + r'=)(.*)$')
out = []
for line in p.read_text().splitlines():
    m = pat.match(line)
    if m and '://' in m.group(2):
        url = re.sub(r'(://[^:/@]*:)[^@]*(@)', lambda mm: mm.group(1) + value + mm.group(2), m.group(2), count=1)
        out.append(m.group(1) + url)
    else:
        out.append(line)
p.write_text("\n".join(out) + "\n")
PY
}

# bcrypt-hash the password read from stdin (same algorithm as app/auth/password.py).
# Tries the host python first, then the running backend container.
# Returns 1 if neither has bcrypt (the caller then falls back to pgcrypto in postgres).
hash_password() {
    local code='import sys,bcrypt; pw=sys.stdin.buffer.read().rstrip(b"\n"); print(bcrypt.hashpw(pw, bcrypt.gensalt()).decode())'
    local pw="$1" out backend
    if out=$(printf '%s' "$pw" | python3 -c "$code" 2>/dev/null) && [ -n "$out" ]; then
        echo "$out"; return 0
    fi
    [ "$HAS_DOCKER" -eq 1 ] || return 1
    backend=$(docker ps -q --filter status=running --filter status=restarting \
        --filter "label=com.docker.compose.project.working_dir=$PROJECT_DIR" \
        --filter "label=com.docker.compose.service=backend-component" | head -n 1)
    if [ -n "$backend" ] && out=$(printf '%s' "$pw" | docker exec -i "$backend" python3 -c "$code" 2>/dev/null) && [ -n "$out" ]; then
        echo "$out"; return 0
    fi
    return 1
}

# Locate the backend container and the host URL it is published on.
BACKEND_CONTAINER=""
BACKEND_URL=""
if [ "$HAS_DOCKER" -eq 1 ]; then
    # Include restarting containers: a backend that cannot reach postgres is exactly the
    # case this script is meant to diagnose, and it is usually in "Restarting" state.
    BACKEND_CONTAINER=$(docker ps -q --filter status=running --filter status=restarting \
        --filter "label=com.docker.compose.project.working_dir=$PROJECT_DIR" \
        --filter "label=com.docker.compose.service=backend-component" | head -n 1)
    if [ -n "$BACKEND_CONTAINER" ]; then
        BACKEND_PORT=$(published_port "$BACKEND_CONTAINER" 8000/tcp)
        [ -n "$BACKEND_PORT" ] && BACKEND_URL="http://127.0.0.1:$BACKEND_PORT"
    fi
fi

echo "=== OPCP Login Issue Troubleshooting ==="
echo ""
echo "🔌 PostgreSQL: $DB_HOST:$DB_PORT / $DB_NAME (user: $DB_USER)"
case "$PSQL_MODE" in
    host)      echo "   Access: classic install (host psql)" ;;
    container) echo "   Access: docker container $CONTAINER" ;;
    compose)   echo "   Access: $COMPOSE service postgres" ;;
    *)         echo "   Access: ❌ not found" ;;
esac
echo ""

echo "1. Checking Docker containers..."
if [ -n "$COMPOSE" ]; then
    compose ps
else
    echo "Skipped (docker compose not available)."
fi

echo ""
echo "2. Checking backend health..."
if [ -n "$BACKEND_URL" ]; then
    HEALTH=$(curl -s -m 5 "$BACKEND_URL/health")
    if [ -n "$HEALTH" ]; then
        echo "$HEALTH" | jq . 2>/dev/null || echo "$HEALTH"
    else
        echo "❌ Backend not responding on $BACKEND_URL"
        echo "   Container state: $(docker inspect -f '{{.State.Status}}' "$BACKEND_CONTAINER" 2>/dev/null)"
    fi
else
    echo "Skipped (backend container not found)."
fi

echo ""
echo "3. Checking $ADMIN_EMAIL in the users table..."
if ! run_psql -c "SELECT id, email, role, is_email_verified FROM users WHERE email = '$ADMIN_EMAIL';" </dev/null; then
    echo "❌ Could not query the postgres database"
    exit 1
fi

echo ""
echo "4. Set/modify the password for $ADMIN_EMAIL"
ADMIN_PASSWORD=""
read -r -p "Change the password now? (y/n): " CHANGE_PW
if [[ "$CHANGE_PW" =~ ^[Yy]$ ]]; then
    while true; do
        read -r -s -p "New password for $ADMIN_EMAIL: " PW1; echo ""
        read -r -s -p "Confirm password: " PW2; echo ""
        if [ -z "$PW1" ]; then
            echo "❌ Password cannot be empty"
        elif [ "$PW1" != "$PW2" ]; then
            echo "❌ Passwords do not match"
        elif [ "$(printf '%s' "$PW1" | wc -c)" -gt 72 ]; then
            echo "❌ Password cannot be longer than 72 bytes (bcrypt limit)"
        else
            break
        fi
    done

    if PW_HASH=$(hash_password "$PW1"); then
        RESULT=$(printf '%s\n' "UPDATE users SET password_hash = :'pwhash', updated_at = NOW() WHERE email = :'email' RETURNING id;" \
            | run_psql -t -A -v "pwhash=$PW_HASH" -v "email=$ADMIN_EMAIL") || { echo "❌ Password update failed"; exit 1; }
    else
        # No bcrypt available on the host or in the backend container: hash inside postgres
        # with pgcrypto (bcrypt $2a$, accepted by the app's bcrypt.checkpw). The password is
        # sent hex-encoded on stdin so it never appears in a process list or needs SQL escaping.
        echo "ℹ️  python bcrypt not available, hashing with postgres pgcrypto"
        PW_HEX=$(printf '%s' "$PW1" | od -An -v -tx1 | tr -d ' \n')
        RESULT=$(printf '%s\n' \
            "CREATE EXTENSION IF NOT EXISTS pgcrypto;" \
            "UPDATE users SET password_hash = crypt(convert_from(decode('$PW_HEX', 'hex'), 'UTF8'), gen_salt('bf', 12)), updated_at = NOW() WHERE email = '$ADMIN_EMAIL' RETURNING id;" \
            | run_psql -t -A -q) || { echo "❌ Password update failed (pgcrypto unavailable?)"; exit 1; }
    fi
    if echo "$RESULT" | grep -q .; then
        echo "✅ Password updated for $ADMIN_EMAIL"
        ADMIN_PASSWORD="$PW1"
    else
        echo "❌ User $ADMIN_EMAIL not found in users table; nothing updated."
        echo "   Create it with: $COMPOSE $COMPOSE_ARGS exec -T backend-component python3 scripts/verify_admin_user.py"
    fi
    unset PW1 PW2 PW_HASH PW_HEX
fi

echo ""
echo "5. Checking PostgreSQL role '$DB_USER' and database '$DB_NAME'..."
ROLE_EXISTS=$(printf '%s\n' "SELECT 1 FROM pg_roles WHERE rolname = :'role';" \
    | run_psql -t -A -v "role=$DB_USER" 2>/dev/null)
if [ -n "$ROLE_EXISTS" ]; then
    echo "✅ Role $DB_USER exists"
    # Verify the password the app will use, not just that the role exists.
    if [ -n "$DB_PASS" ] && verify_db_password "$DB_PASS"; then
        echo "✅ Password from .env authenticates as $DB_USER"
    elif [ -n "$DB_PASS" ]; then
        echo "❌ Password from .env does NOT authenticate as $DB_USER"
    fi
else
    echo "❌ Role $DB_USER does not exist"
fi

DB_EXISTS=$(printf '%s\n' "SELECT 1 FROM pg_database WHERE datname = :'db';" \
    | run_psql -t -A -v "db=$DB_NAME" 2>/dev/null)
if [ -n "$DB_EXISTS" ]; then
    echo "✅ Database $DB_NAME exists"
else
    echo "❌ Database $DB_NAME does not exist"
    read -r -p "Create database $DB_NAME owned by $DB_USER? (y/n): " CREATE_DB
    if [[ "$CREATE_DB" =~ ^[Yy]$ ]]; then
        if printf '%s\n' "CREATE DATABASE :\"db\" OWNER :\"role\";" \
            | run_psql -q -v "db=$DB_NAME" -v "role=$DB_USER"; then
            echo "✅ Database $DB_NAME created"
        else
            echo "❌ Could not create database $DB_NAME (needs CREATEDB privilege)"
        fi
    fi
fi

# Offer to (re)set the PostgreSQL password of PG_USER. This is the fix when the role
# password and the password used by the app (.env / DATABASE_URL) have drifted apart.
if [ -n "$ROLE_EXISTS" ]; then
    echo ""
    echo "   Current password source: PG_PASSWORD/POSTGRES_PASSWORD from .env"
    read -r -p "Reset the PostgreSQL password of role '$DB_USER'? (y/n): " RESET_PG
    if [[ "$RESET_PG" =~ ^[Yy]$ ]]; then
        # Keep the working password for the ALTER ROLE connection; the new one goes in NEW_PASS.
        NEW_PASS=""
        if [ -z "$DB_PASS" ]; then
            read -r -s -p "New PostgreSQL password for $DB_USER: " NEW_PASS; echo ""
        else
            read -r -p "Use the password from .env (hidden)? (y/n): " USE_ENV_PW
            if [[ ! "$USE_ENV_PW" =~ ^[Yy]$ ]]; then
                read -r -s -p "New PostgreSQL password for $DB_USER: " NEW_PASS; echo ""
            else
                NEW_PASS="$DB_PASS"
            fi
        fi
        if [ -z "$NEW_PASS" ]; then
            echo "❌ Password cannot be empty; nothing changed."
        elif printf '%s\n' "ALTER ROLE :\"role\" WITH LOGIN PASSWORD :'pw';" \
            | run_psql -q -v "role=$DB_USER" -v "pw=$NEW_PASS"; then
            if verify_db_password "$NEW_PASS"; then
                echo "✅ PostgreSQL password updated and verified for $DB_USER"
            else
                echo "⚠️  Password changed, but the verification connection failed."
                echo "   Check pg_hba.conf (host auth method) and that the role can log in."
            fi
            DB_PASS="$NEW_PASS"
        else
            echo "❌ Could not update the password of $DB_USER"
        fi
        unset NEW_PASS
    fi
fi

# The backend reads DATABASE_URL (built from POSTGRES_PASSWORD). If it still carries an
# old password, the app cannot connect even though the role password is correct.
BACKEND_DATABASE_URL=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$BACKEND_CONTAINER" 2>/dev/null \
    | sed -n 's/^DATABASE_URL=//p')
[ -n "$BACKEND_DATABASE_URL" ] || BACKEND_DATABASE_URL="$DATABASE_URL"
URL_PASS=$(echo "$BACKEND_DATABASE_URL" | sed -n 's|.*://[^:]*:\([^@]*\)@.*|\1|p')

# Decide which password actually works: the one from .env, or the one baked into the
# backend's DATABASE_URL (which may be the only correct one if the env file is stale).
WORKING_PASS=""
if [ -n "$DB_PASS" ] && verify_db_password "$DB_PASS"; then
    WORKING_PASS="$DB_PASS"
elif [ -n "$URL_PASS" ] && verify_db_password "$URL_PASS"; then
    WORKING_PASS="$URL_PASS"
fi

if [ -n "$WORKING_PASS" ] && [ "$URL_PASS" != "$WORKING_PASS" ]; then
    echo ""
    echo "⚠️  The backend DATABASE_URL uses a password that differs from the working one."
    ENV_FILE="$COMPOSE_ENVFILE"
    [ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ] || ENV_FILE=".env"
    read -r -p "Update $ENV_FILE (POSTGRES_PASSWORD/PG_PASSWORD) and recreate the backend? (y/n): " SYNC
    if [[ "$SYNC" =~ ^[Yy]$ ]]; then
        # POSTGRES_PASSWORD is what docker-compose interpolates into DATABASE_URL.
        update_env_var "$ENV_FILE" POSTGRES_PASSWORD "$WORKING_PASS"
        # Keep the scripts' PG_PASSWORD in sync as well.
        update_env_var ".env" PG_PASSWORD "$WORKING_PASS"
        # Rewrite the password embedded in any literal DATABASE_URL.
        update_env_url_password "$ENV_FILE" DATABASE_URL "$WORKING_PASS"
        update_env_url_password ".env" DATABASE_URL "$WORKING_PASS"
        echo "✅ Updated $ENV_FILE"
        if [ -n "$COMPOSE" ]; then
            compose up -d --no-deps --force-recreate backend-component \
                && echo "✅ Backend recreated with the new password" \
                || echo "❌ Could not recreate the backend"
        else
            echo "ℹ️  Restart the backend manually to apply the new password."
        fi
    fi
fi

echo ""
echo "6. Testing API endpoint directly..."
if [ -n "$ADMIN_PASSWORD" ] && [ -n "$BACKEND_URL" ]; then
    echo "Attempting login with $ADMIN_EMAIL..."
    printf '{"email":"%s","password":"%s"}' "$ADMIN_EMAIL" "$ADMIN_PASSWORD" \
      | curl -s -X POST "$BACKEND_URL/api/auth/login" \
          -H "Content-Type: application/json" -d @- \
          -w '\nHTTP %{http_code}\n'
elif [ -z "$BACKEND_URL" ]; then
    echo "Skipped (backend container not found)."
else
    echo "Skipped (no new password entered)."
fi
unset ADMIN_PASSWORD

echo ""
if [ -n "$COMPOSE" ]; then
    echo "7. Checking nginx logs for errors..."
    compose logs --tail=50 frontend-component 2>/dev/null | grep -i error || echo "No errors in nginx logs"

    echo ""
    echo "8. Checking backend logs for errors..."
    compose logs --tail=50 backend-component 2>/dev/null | grep -i error || echo "No errors in backend logs"
else
    echo "7-8. Skipped container log checks (docker compose not available)."
fi

echo ""
echo "=== Troubleshooting Complete ==="
echo ""
echo "Common issues and solutions:"
echo "1. Email not verified: Run '$COMPOSE $COMPOSE_ARGS exec -T backend-component python3 scripts/verify_admin_user.py'"
echo "2. Wrong password: re-run this script and set a new password"
echo "3. API not accessible: Check if the backend container is running and healthy"
echo "4. CORS issues: Check browser console for CORS errors"